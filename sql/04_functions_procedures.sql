/* =============================================================================
   File 04 : STORED FUNCTIONS & PROCEDURES  (the "API" of the database)
   -----------------------------------------------------------------------------
   FUNCTION  -> returns a value, can be used in SELECT, runs inside the caller's
                transaction (all-or-nothing automatically).
   PROCEDURE -> called with CALL, returns via INOUT params, and (when not called
                inside an outer transaction block) may COMMIT/ROLLBACK itself.

   Workflow functions call set_config('app.status_reason', ..., true) so that the
   case_history trigger records WHY a status changed. The "true" makes the
   setting local to the current transaction.

   Full explanation: docs/04_procedures.md
   ============================================================================= */
SET search_path TO lcms, public;

/* -----------------------------------------------------------------------------
   Utility: n-th court working day after a date (skips Sundays).
   Used by seed data and tests so they never try to book a Sunday.
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE FUNCTION next_court_day(p_from DATE, p_n INT DEFAULT 1) RETURNS DATE
LANGUAGE sql STABLE AS $$
    SELECT d::DATE
    FROM generate_series(p_from + 1, p_from + p_n * 2 + 7, INTERVAL '1 day') AS d
    WHERE EXTRACT(ISODOW FROM d) <> 7
    ORDER BY d
    OFFSET p_n - 1 LIMIT 1;
$$;

-- Build a local (IST) timestamp from a date and a time.
CREATE OR REPLACE FUNCTION court_time(p_day DATE, p_time TIME) RETURNS TIMESTAMPTZ
LANGUAGE sql STABLE AS $$
    SELECT (p_day + p_time) AT TIME ZONE court_tz();
$$;

/* =============================================================================
   1. register_case()
   Files a new case in ONE atomic step:
     validate -> pick least-busy judge -> create case with case number ->
     link petitioner's lawyer -> raise court-fee invoice
   ============================================================================= */
CREATE OR REPLACE FUNCTION register_case(
    p_title           TEXT,
    p_case_type       TEXT,
    p_petitioner_id   INT,
    p_respondent_name TEXT,
    p_court_id        INT,
    p_lawyer_id       INT,
    p_priority        TEXT    DEFAULT 'NORMAL',
    p_judge_id        INT     DEFAULT NULL,
    p_filing_date     DATE    DEFAULT CURRENT_DATE,
    p_court_fee       NUMERIC DEFAULT 500
)
RETURNS TABLE (case_id INT, case_number VARCHAR, judge_id INT)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v_case_id  INT;
    v_number   VARCHAR(30);
    v_judge_id INT := p_judge_id;
    v_prefix   TEXT;
BEGIN
    -- 1. Friendly validation (FKs would also catch these, but with cryptic messages)
    IF NOT EXISTS (SELECT 1 FROM petitioner WHERE petitioner_id = p_petitioner_id) THEN
        RAISE EXCEPTION 'Petitioner % not found', p_petitioner_id USING ERRCODE = 'no_data_found';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM court WHERE court_id = p_court_id) THEN
        RAISE EXCEPTION 'Court % not found', p_court_id USING ERRCODE = 'no_data_found';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM lawyer WHERE lawyer_id = p_lawyer_id) THEN
        RAISE EXCEPTION 'Lawyer % not found', p_lawyer_id USING ERRCODE = 'no_data_found';
    END IF;

    -- 2. Auto-assign the judge with the fewest OPEN cases in this court.
    --    The advisory lock makes two simultaneous registrations in the same court
    --    take turns, so they don't both pick the same "least busy" judge.
    IF v_judge_id IS NULL THEN
        PERFORM pg_advisory_xact_lock(hashtext('assign_judge'), p_court_id);

        SELECT j.judge_id INTO v_judge_id
        FROM judge j
        LEFT JOIN legal_case c
               ON c.judge_id = j.judge_id
              AND c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
        WHERE j.court_id = p_court_id
        GROUP BY j.judge_id
        ORDER BY COUNT(c.case_id), j.judge_id
        LIMIT 1;

        IF v_judge_id IS NULL THEN
            RAISE EXCEPTION 'Court % has no judges to assign', p_court_id USING ERRCODE = 'no_data_found';
        END IF;
    END IF;

    -- 3. Reserve the id first so the case number can contain it: CRL/2026/000123
    v_case_id := nextval(pg_get_serial_sequence('lcms.legal_case', 'case_id'));
    v_prefix  := CASE p_case_type
                    WHEN 'Criminal' THEN 'CRL'  WHEN 'Civil'     THEN 'CIV'
                    WHEN 'Family'   THEN 'FAM'  WHEN 'Property'  THEN 'PRP'
                    WHEN 'Contract' THEN 'CON'  WHEN 'Corporate' THEN 'CORP'
                    WHEN 'Consumer' THEN 'CC'   WHEN 'Labour'    THEN 'LAB'
                    WHEN 'Tax'      THEN 'TAX'  WHEN 'Constitutional' THEN 'WP'
                    ELSE 'GEN' END;
    v_number  := v_prefix || '/' || EXTRACT(YEAR FROM p_filing_date) || '/' || lpad(v_case_id::TEXT, 6, '0');

    PERFORM set_config('app.status_reason', 'Case registered', true);

    INSERT INTO legal_case (case_id, case_number, title, case_type, priority, filing_date,
                            petitioner_id, respondent_name, court_id, judge_id)
    VALUES (v_case_id, v_number, p_title, p_case_type, p_priority, p_filing_date,
            p_petitioner_id, p_respondent_name, p_court_id, v_judge_id);

    -- 4. Petitioner's lawyer
    INSERT INTO represents (case_id, lawyer_id, side, engaged_on)
    VALUES (v_case_id, p_lawyer_id, 'PETITIONER', p_filing_date);

    -- 5. Court fee invoice, due in 14 days
    IF p_court_fee > 0 THEN
        INSERT INTO payment (case_id, payer_id, payment_type, amount, due_date, created_at)
        VALUES (v_case_id, p_petitioner_id, 'COURT_FEE', p_court_fee, p_filing_date + 14, p_filing_date);
    END IF;

    PERFORM set_config('app.status_reason', '', true);

    RETURN QUERY SELECT v_case_id, v_number, v_judge_id;
END;
$$;

/* =============================================================================
   2. find_available_slots()
   Suggests free slots where the judge, EVERY lawyer on the case, and at least
   one courtroom are all free. Read-only helper used before scheduling.
   ============================================================================= */
CREATE OR REPLACE FUNCTION find_available_slots(
    p_case_id  INT,
    p_from     DATE     DEFAULT CURRENT_DATE,
    p_days     INT      DEFAULT 14,
    p_duration INTERVAL DEFAULT INTERVAL '1 hour',
    p_limit    INT      DEFAULT 5
)
RETURNS TABLE (slot_start TIMESTAMPTZ, slot_end TIMESTAMPTZ, courtroom_id INT, room_no VARCHAR)
LANGUAGE sql STABLE
-- generate_series() is estimated at 1000 rows by default, so the planner thinks
-- this is a huge query and spends ~400 ms JIT-compiling a query that runs in ~5 ms.
-- Measured with EXPLAIN ANALYZE; see docs/09_indexing_and_performance.md.
SET jit = off
AS $$
    WITH c AS (
        SELECT lc.case_id, lc.court_id, lc.judge_id
        FROM legal_case lc WHERE lc.case_id = p_case_id
    ),
    -- MATERIALIZED: compute each candidate slot (and its range) ONCE.
    -- Without it the planner inlines the CTE and re-evaluates the time-zone
    -- conversion inside every join comparison (~36k times -> ~400 ms per call).
    candidate AS MATERIALIZED (          -- every working day x every hour 10:00..16:00
        SELECT s, s + p_duration AS e, tstzrange(s, s + p_duration, '[)') AS slot
        FROM (
            SELECT court_time(d::DATE, h::TIME) AS s
            FROM generate_series(p_from, p_from + p_days - 1, INTERVAL '1 day') AS d
            CROSS JOIN generate_series(TIMESTAMP '2000-01-01 10:00',
                                       TIMESTAMP '2000-01-01 16:00', INTERVAL '1 hour') AS h
            WHERE EXTRACT(ISODOW FROM d) <> 7
        ) x
    )
    SELECT cand.s, cand.e, room.courtroom_id, room.room_no
    FROM c
    CROSS JOIN candidate cand
    -- LATERAL: for EACH candidate slot, find the first courtroom in this court that is free
    CROSS JOIN LATERAL (
        SELECT cr.courtroom_id, cr.room_no
        FROM courtroom cr
        WHERE cr.court_id = c.court_id
          AND NOT EXISTS (SELECT 1 FROM hearing h
                          WHERE h.courtroom_id = cr.courtroom_id
                            AND h.status IN ('SCHEDULED','COMPLETED')
                            AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && cand.slot)
        ORDER BY cr.room_no
        LIMIT 1
    ) AS room
    WHERE NOT EXISTS (           -- judge is free
            SELECT 1 FROM hearing h
            WHERE h.judge_id = c.judge_id
              AND h.status IN ('SCHEDULED','COMPLETED')
              AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && cand.slot)
      AND NOT EXISTS (           -- no lawyer on this case is busy in ANOTHER case at that time
            SELECT 1
            FROM represents r                                    -- lawyers of this case
            JOIN represents other ON other.lawyer_id = r.lawyer_id
                                 AND other.case_id  <> r.case_id -- their other cases
            JOIN hearing h        ON h.case_id = other.case_id
            WHERE r.case_id = c.case_id
              AND h.status IN ('SCHEDULED','COMPLETED')
              AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && cand.slot)
      -- when searching from today onwards, skip hours that have already passed
      AND (p_from < CURRENT_DATE OR cand.s > now())
    ORDER BY cand.s
    LIMIT p_limit;
$$;

/* =============================================================================
   3. schedule_hearing()
   Books a hearing. Gives clear business errors BEFORE inserting, and still
   catches the exclusion-constraint error in case another user grabbed the same
   slot between our check and our insert (race condition).
   ============================================================================= */
CREATE OR REPLACE FUNCTION schedule_hearing(
    p_case_id      INT,
    p_start        TIMESTAMPTZ,
    p_duration     INTERVAL DEFAULT INTERVAL '1 hour',
    p_courtroom_id INT      DEFAULT NULL,
    p_purpose      TEXT     DEFAULT NULL
)
RETURNS INT
LANGUAGE plpgsql AS $$
DECLARE
    v_case       legal_case%ROWTYPE;
    v_end        TIMESTAMPTZ := p_start + p_duration;
    v_room       INT := p_courtroom_id;
    v_conflict   TEXT;
    v_hearing_id INT;
BEGIN
    SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Case % not found', p_case_id USING ERRCODE = 'no_data_found';
    END IF;

    -- Live scheduling never books the past (historical imports insert directly).
    IF p_start < now() THEN
        RAISE EXCEPTION 'Cannot schedule a hearing in the past (%)', p_start USING ERRCODE = 'check_violation';
    END IF;
    IF v_case.judge_id IS NULL THEN
        RAISE EXCEPTION 'Case % has no judge assigned', v_case.case_number USING ERRCODE = 'check_violation';
    END IF;

    -- Judge busy?  Report WHICH case is in the way.
    SELECT lc.case_number INTO v_conflict
    FROM hearing h JOIN legal_case lc ON lc.case_id = h.case_id
    WHERE h.judge_id = v_case.judge_id AND h.status IN ('SCHEDULED','COMPLETED')
      AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && tstzrange(p_start, v_end, '[)')
    LIMIT 1;
    IF v_conflict IS NOT NULL THEN
        RAISE EXCEPTION 'Judge % is already hearing case % at that time', v_case.judge_id, v_conflict
            USING ERRCODE = 'exclusion_violation';
    END IF;

    -- No room given? pick the first free courtroom in the case's court.
    IF v_room IS NULL THEN
        SELECT cr.courtroom_id INTO v_room
        FROM courtroom cr
        WHERE cr.court_id = v_case.court_id
          AND NOT EXISTS (SELECT 1 FROM hearing h
                          WHERE h.courtroom_id = cr.courtroom_id AND h.status IN ('SCHEDULED','COMPLETED')
                            AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && tstzrange(p_start, v_end, '[)'))
        ORDER BY cr.room_no LIMIT 1;

        IF v_room IS NULL THEN
            RAISE EXCEPTION 'No courtroom is free in court % at %', v_case.court_id, p_start
                USING ERRCODE = 'exclusion_violation';
        END IF;
    END IF;

    BEGIN
        INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end, purpose)
        VALUES (p_case_id, NULL, v_room, v_case.judge_id, p_start, v_end, p_purpose)
        RETURNING hearing_id INTO v_hearing_id;
    EXCEPTION
        WHEN exclusion_violation THEN
            -- Safety net for concurrent bookings. SQLERRM carries the constraint name / lawyer message.
            RAISE EXCEPTION 'Slot % is no longer available: %', p_start, SQLERRM
                USING ERRCODE = 'exclusion_violation';
    END;

    RETURN v_hearing_id;
END;
$$;

/* =============================================================================
   4. adjourn_hearing()  [PROCEDURE]
   Marks a hearing ADJOURNED and books the next date. Both succeed or neither:
   if the new slot is taken, the hearing is NOT left adjourned with no date.
   ============================================================================= */
CREATE OR REPLACE PROCEDURE adjourn_hearing(
    p_hearing_id     INT,
    p_new_start      TIMESTAMPTZ,
    p_reason         TEXT,
    INOUT p_new_hearing_id INT DEFAULT NULL
)
LANGUAGE plpgsql AS $$
DECLARE
    v_h hearing%ROWTYPE;
BEGIN
    SELECT * INTO v_h FROM hearing WHERE hearing_id = p_hearing_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Hearing % not found', p_hearing_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_h.status <> 'SCHEDULED' THEN
        RAISE EXCEPTION 'Only a SCHEDULED hearing can be adjourned (hearing % is %)', p_hearing_id, v_h.status
            USING ERRCODE = 'check_violation';
    END IF;

    UPDATE hearing
    SET    status = 'ADJOURNED', outcome_notes = 'Adjourned: ' || p_reason
    WHERE  hearing_id = p_hearing_id;

    -- Freed slot no longer blocks anything; book the next date (same duration).
    p_new_hearing_id := schedule_hearing(v_h.case_id, p_new_start,
                                         v_h.scheduled_end - v_h.scheduled_start,
                                         NULL, 'Adjourned from hearing #' || v_h.hearing_no);
END;
$$;

/* =============================================================================
   5. record_verdict()
   Thin wrapper: the triggers do the heavy lifting (validate, complete hearing,
   cancel remaining hearings, close case, write history + audit).
   ============================================================================= */
CREATE OR REPLACE FUNCTION record_verdict(
    p_hearing_id   INT,
    p_verdict_type TEXT,
    p_summary      TEXT DEFAULT NULL
)
RETURNS INT
LANGUAGE plpgsql AS $$
DECLARE
    v_case_id    INT;
    v_verdict_id INT;
BEGIN
    SELECT case_id INTO v_case_id FROM hearing WHERE hearing_id = p_hearing_id;
    IF v_case_id IS NULL THEN
        RAISE EXCEPTION 'Hearing % not found', p_hearing_id USING ERRCODE = 'no_data_found';
    END IF;

    INSERT INTO verdict (case_id, hearing_id, verdict_type, verdict_date, summary)
    VALUES (v_case_id, p_hearing_id, p_verdict_type, NULL, p_summary)   -- date filled by trigger
    RETURNING verdict_id INTO v_verdict_id;

    RETURN v_verdict_id;
END;
$$;

/* =============================================================================
   6. close_case()  [PROCEDURE]
   Closes a case WITHOUT a verdict: withdrawal, settlement, or dismissal in default.
   ============================================================================= */
CREATE OR REPLACE PROCEDURE close_case(
    p_case_id INT,
    p_reason  TEXT,                  -- WITHDRAWN | SETTLED | DISMISSED_IN_DEFAULT
    p_note    TEXT DEFAULT NULL,
    p_date    DATE DEFAULT CURRENT_DATE
)
LANGUAGE plpgsql AS $$
DECLARE
    v_case legal_case%ROWTYPE;
    v_cancelled INT;
BEGIN
    IF p_reason NOT IN ('WITHDRAWN','SETTLED','DISMISSED_IN_DEFAULT') THEN
        RAISE EXCEPTION 'Invalid closure reason %. A judgment must be recorded with record_verdict().', p_reason
            USING ERRCODE = 'check_violation';
    END IF;

    -- Row lock: nobody can schedule a hearing on this case while we close it.
    SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Case % not found', p_case_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_case.case_status NOT IN ('FILED','IN_PROGRESS','ON_HOLD') THEN
        RAISE EXCEPTION 'Case % is already %', v_case.case_number, v_case.case_status
            USING ERRCODE = 'check_violation';
    END IF;

    UPDATE hearing
    SET    status = 'CANCELLED', outcome_notes = 'Case ' || lower(p_reason)
    WHERE  case_id = p_case_id AND status = 'SCHEDULED';
    GET DIAGNOSTICS v_cancelled = ROW_COUNT;

    PERFORM set_config('app.status_reason',
                       p_reason || COALESCE(': ' || p_note, '') || ' (' || v_cancelled || ' hearings cancelled)', true);

    UPDATE legal_case
    SET    case_status = 'CLOSED', closed_date = p_date, closure_reason = p_reason
    WHERE  case_id = p_case_id;

    PERFORM set_config('app.status_reason', '', true);
END;
$$;

/* =============================================================================
   7. file_appeal() / decide_appeal()
   ============================================================================= */
CREATE OR REPLACE FUNCTION file_appeal(
    p_case_id   INT,
    p_to_court  INT,
    p_lawyer_id INT  DEFAULT NULL,
    p_grounds   TEXT DEFAULT NULL,
    p_filed_on  DATE DEFAULT CURRENT_DATE
)
RETURNS INT
LANGUAGE plpgsql AS $$
DECLARE
    v_appeal_id INT;
BEGIN
    -- from_court_id is left NULL on purpose: the validation trigger derives the
    -- correct "court being appealed from", limitation period and hierarchy.
    INSERT INTO appeal (case_id, from_court_id, to_court_id, filed_by_lawyer_id, filed_on, grounds)
    VALUES (p_case_id, NULL, p_to_court, p_lawyer_id, p_filed_on, p_grounds)
    RETURNING appeal_id INTO v_appeal_id;
    RETURN v_appeal_id;
END;
$$;

CREATE OR REPLACE PROCEDURE decide_appeal(
    p_appeal_id  INT,
    p_new_status TEXT,                 -- ADMITTED | ALLOWED | DISMISSED | WITHDRAWN
    p_date       DATE DEFAULT CURRENT_DATE
)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE appeal
    SET    appeal_status = p_new_status,
           decided_on    = CASE WHEN p_new_status IN ('ALLOWED','DISMISSED','WITHDRAWN') THEN p_date END
    WHERE  appeal_id = p_appeal_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Appeal % not found', p_appeal_id USING ERRCODE = 'no_data_found';
    END IF;
END;
$$;

/* =============================================================================
   8. transfer_case()  [PROCEDURE]  - the best TRANSACTION demo in the project
   Reassigns a case to another judge of the same court AND moves all future
   hearings to that judge. If even one future hearing clashes with the new
   judge's diary, EVERYTHING is rolled back.
   ============================================================================= */
CREATE OR REPLACE PROCEDURE transfer_case(
    p_case_id      INT,
    p_new_judge_id INT,
    p_reason       TEXT
)
LANGUAGE plpgsql AS $$
DECLARE
    v_case  legal_case%ROWTYPE;
    v_moved INT;
BEGIN
    SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Case % not found', p_case_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_case.case_status NOT IN ('FILED','IN_PROGRESS','ON_HOLD') THEN
        RAISE EXCEPTION 'Closed case % cannot be transferred', v_case.case_number USING ERRCODE = 'check_violation';
    END IF;
    IF v_case.judge_id = p_new_judge_id THEN
        RAISE EXCEPTION 'Case % is already with judge %', v_case.case_number, p_new_judge_id
            USING ERRCODE = 'check_violation';
    END IF;

    -- step 1: case -> new judge (trigger checks the judge is in the same court)
    UPDATE legal_case SET judge_id = p_new_judge_id WHERE case_id = p_case_id;

    -- step 2: future hearings -> new judge (exclusion constraint checks the diary)
    BEGIN
        UPDATE hearing SET judge_id = p_new_judge_id
        WHERE  case_id = p_case_id AND status = 'SCHEDULED' AND scheduled_start > now();
        GET DIAGNOSTICS v_moved = ROW_COUNT;
    EXCEPTION WHEN exclusion_violation THEN
        -- Re-raising aborts the whole CALL, which also undoes step 1.
        RAISE EXCEPTION 'Transfer of % aborted: judge % is busy at one of its hearing times',
                        v_case.case_number, p_new_judge_id USING ERRCODE = 'exclusion_violation';
    END;

    RAISE NOTICE 'Case % transferred to judge % (% future hearings moved). Reason: %',
                 v_case.case_number, p_new_judge_id, v_moved, p_reason;
END;
$$;

/* =============================================================================
   9. record_payment()  [PROCEDURE]
   ============================================================================= */
CREATE OR REPLACE PROCEDURE record_payment(
    p_payment_id INT,
    p_method     TEXT,
    p_txn_ref    TEXT,
    p_paid_at    TIMESTAMPTZ DEFAULT now()
)
LANGUAGE plpgsql AS $$
DECLARE
    v_status TEXT;
BEGIN
    -- FOR UPDATE: if two cashiers try to settle the same invoice, the second waits,
    -- then sees status = PAID and gets a clear error instead of double-charging.
    SELECT status INTO v_status FROM payment WHERE payment_id = p_payment_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id USING ERRCODE = 'no_data_found';
    END IF;
    IF v_status <> 'PENDING' THEN
        RAISE EXCEPTION 'Payment % is %, not PENDING', p_payment_id, v_status USING ERRCODE = 'check_violation';
    END IF;

    UPDATE payment
    SET    status = 'PAID', payment_method = p_method, transaction_ref = p_txn_ref, paid_at = p_paid_at
    WHERE  payment_id = p_payment_id;
END;
$$;

/* =============================================================================
   10. get_case_timeline()
   Everything that ever happened to a case, in order - one call instead of six queries.
   ============================================================================= */
CREATE OR REPLACE FUNCTION get_case_timeline(p_case_id INT)
RETURNS TABLE (event_time TIMESTAMPTZ, event_type TEXT, details TEXT)
LANGUAGE sql STABLE AS $$
    SELECT changed_at, 'STATUS',
           COALESCE(old_status, '-') || ' -> ' || new_status || COALESCE(' | ' || reason, '')
    FROM case_history WHERE case_id = p_case_id
  UNION ALL
    SELECT scheduled_start, 'HEARING',
           '#' || hearing_no || ' ' || status || COALESCE(' | ' || purpose, '') || COALESCE(' | ' || outcome_notes, '')
    FROM hearing WHERE case_id = p_case_id
  UNION ALL
    SELECT uploaded_at, 'DOCUMENT', doc_type || ' ' || file_path
    FROM document WHERE case_id = p_case_id AND NOT is_deleted
  UNION ALL
    SELECT court_time(verdict_date, TIME '17:00'), 'VERDICT', verdict_type || COALESCE(' | ' || summary, '')
    FROM verdict WHERE case_id = p_case_id
  UNION ALL
    SELECT court_time(filed_on, TIME '10:00'), 'APPEAL',
           'Appeal #' || appeal_id || ' to court ' || to_court_id || ': ' || appeal_status
    FROM appeal WHERE case_id = p_case_id
  UNION ALL
    SELECT COALESCE(paid_at, created_at), 'PAYMENT',
           payment_type || ' INR ' || amount || ' ' || status
    FROM payment WHERE case_id = p_case_id
  ORDER BY 1, 2;
$$;

/* -----------------------------------------------------------------------------
   Pin search_path on every function/procedure in the schema.
   Without this, triggers and functions only work when the CALLER's search_path
   happens to include lcms (found by a two-session test that connected with
   default settings: "function court_tz() does not exist"). Pinning also blocks
   search_path hijacking, a known PostgreSQL security issue.
   Safe to re-run; later files repeat it for the functions they add.
   ----------------------------------------------------------------------------- */
DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT p.oid::regprocedure AS sig, p.prokind
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'lcms'
               -- procedures that COMMIT cannot have a SET clause (PostgreSQL rule);
               -- refresh_analytics() schema-qualifies its objects instead
               AND p.proname <> 'refresh_analytics' LOOP
        EXECUTE format('ALTER %s %s SET search_path = lcms, public',
                       CASE r.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, r.sig);
    END LOOP;
END $$;
