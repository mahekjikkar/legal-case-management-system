/* =============================================================================
   File 03 : TRIGGERS
   -----------------------------------------------------------------------------
   Rule of thumb used in this project:
     * If a rule can be written as a constraint  -> constraint (02_constraints.sql)
     * If it needs to look at OTHER rows/tables  -> trigger (this file)
     * If it is a multi-step workflow            -> function/procedure (04)

   Triggers on the same table & event fire in ALPHABETICAL order of their name,
   which is why some names contain _1_, _2_ ...

   Full explanation of every trigger: docs/03_triggers.md
   ============================================================================= */
SET search_path TO lcms, public;

/* =============================================================================
   0. HELPER FUNCTIONS
   ============================================================================= */

-- Which application user is making this change?
-- The app runs  SET LOCAL app.current_user_id = '1001'  at the start of each
-- transaction. current_setting(..., true) returns NULL instead of an error if unset.
CREATE OR REPLACE FUNCTION current_app_user() RETURNS INT
LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('app.current_user_id', true), '')::INT;
$$;

-- All courts in this system operate in Indian Standard Time.
CREATE OR REPLACE FUNCTION court_tz() RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$ SELECT 'Asia/Kolkata'::TEXT $$;

-- Is p_ancestor somewhere ABOVE p_court in the appellate hierarchy?
-- Uses a recursive CTE to walk parent_court_id upward.
CREATE OR REPLACE FUNCTION is_higher_court(p_court INT, p_ancestor INT) RETURNS BOOLEAN
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE chain AS (
        SELECT parent_court_id AS court_id FROM court WHERE court_id = p_court
        UNION ALL
        SELECT c.parent_court_id FROM court c JOIN chain ch ON c.court_id = ch.court_id
        WHERE c.parent_court_id IS NOT NULL
    )
    SELECT EXISTS (SELECT 1 FROM chain WHERE court_id = p_ancestor);
$$;

/* =============================================================================
   T1. AUDIT LOG  (generic, one function for many tables)
   Why: legal data must be traceable - who changed what, when, from what value.
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_audit_row() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_old     JSONB := CASE WHEN TG_OP IN ('UPDATE','DELETE') THEN to_jsonb(OLD) END;
    v_new     JSONB := CASE WHEN TG_OP IN ('INSERT','UPDATE') THEN to_jsonb(NEW) END;
    v_row     JSONB := COALESCE(v_new, v_old);
    v_pk      TEXT;
    v_changed TEXT[];
BEGIN
    -- TG_ARGV holds the primary-key column name(s) given in CREATE TRIGGER.
    SELECT string_agg(v_row ->> col, ',') INTO v_pk
    FROM unnest(TG_ARGV) AS col;

    IF TG_OP = 'UPDATE' THEN
        -- Which columns actually changed?
        SELECT array_agg(n.key ORDER BY n.key) INTO v_changed
        FROM jsonb_each(v_new) AS n
        WHERE n.value IS DISTINCT FROM v_old -> n.key;

        IF v_changed IS NULL THEN          -- UPDATE that changed nothing: don't log noise
            RETURN NULL;
        END IF;
    END IF;

    INSERT INTO audit_log (table_name, operation, row_pk, old_data, new_data, changed_columns, app_user_id)
    VALUES (TG_TABLE_NAME, left(TG_OP, 1), v_pk, v_old, v_new, v_changed, current_app_user());

    RETURN NULL;                           -- AFTER trigger: return value is ignored
END;
$$;

CREATE TRIGGER trg_audit_legal_case AFTER INSERT OR UPDATE OR DELETE ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('case_id');
CREATE TRIGGER trg_audit_hearing    AFTER INSERT OR UPDATE OR DELETE ON hearing
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('hearing_id');
CREATE TRIGGER trg_audit_verdict    AFTER INSERT OR UPDATE OR DELETE ON verdict
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('verdict_id');
CREATE TRIGGER trg_audit_appeal     AFTER INSERT OR UPDATE OR DELETE ON appeal
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('appeal_id');
CREATE TRIGGER trg_audit_payment    AFTER INSERT OR UPDATE OR DELETE ON payment
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('payment_id');
CREATE TRIGGER trg_audit_document   AFTER INSERT OR UPDATE OR DELETE ON document
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('doc_id');
CREATE TRIGGER trg_audit_represents AFTER INSERT OR UPDATE OR DELETE ON represents
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('case_id', 'lawyer_id');

/* =============================================================================
   T2. APPEND-ONLY TABLES  (audit_log, case_history, verdict, payment deletes)
   Why: an audit trail that can be edited is worthless; a verdict is final.
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_block_modification() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% on table "%" is not allowed: %', TG_OP, TG_TABLE_NAME, TG_ARGV[0]
        USING ERRCODE = 'insufficient_privilege',
              HINT    = 'Records in this table are append-only / legally final.';
END;
$$;

CREATE TRIGGER trg_audit_log_immutable BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW EXECUTE FUNCTION trg_fn_block_modification('the audit trail is append-only');
CREATE TRIGGER trg_case_history_immutable BEFORE UPDATE OR DELETE ON case_history
    FOR EACH ROW EXECUTE FUNCTION trg_fn_block_modification('case history is append-only');
CREATE TRIGGER trg_verdict_immutable BEFORE UPDATE OR DELETE ON verdict
    FOR EACH ROW EXECUTE FUNCTION trg_fn_block_modification('a pronounced verdict can only be challenged by appeal');
CREATE TRIGGER trg_payment_no_delete BEFORE DELETE ON payment
    FOR EACH ROW EXECUTE FUNCTION trg_fn_block_modification('financial records are never deleted; use status REFUNDED/FAILED');

/* =============================================================================
   T3. updated_at MAINTENANCE
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_set_updated_at() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_case_1_set_updated_at BEFORE UPDATE ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_set_updated_at();

/* =============================================================================
   T4. CASE STATUS STATE MACHINE
   Why: stops impossible jumps such as CLOSED -> FILED or FILED -> UNDER_APPEAL.
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_case_status_guard() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.case_status <> 'FILED' THEN
            RAISE EXCEPTION 'A new case must start with status FILED (got %)', NEW.case_status
                USING ERRCODE = 'check_violation';
        END IF;
    ELSIF NEW.case_status IS DISTINCT FROM OLD.case_status THEN
        IF NOT EXISTS (SELECT 1 FROM case_status_transition
                       WHERE from_status = OLD.case_status AND to_status = NEW.case_status) THEN
            RAISE EXCEPTION 'Illegal status change for case %: % -> %',
                            OLD.case_number, OLD.case_status, NEW.case_status
                USING ERRCODE = 'check_violation',
                      HINT = 'See table case_status_transition for allowed moves.';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_case_2_status_guard BEFORE INSERT OR UPDATE OF case_status ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_case_status_guard();

/* =============================================================================
   T5. JUDGE MUST BELONG TO THE CASE'S COURT
   Why: v1 allowed a Surat case to be assigned to a Delhi judge.
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_case_judge_court() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_judge_court INT;
BEGIN
    IF NEW.judge_id IS NOT NULL THEN
        SELECT court_id INTO v_judge_court FROM judge WHERE judge_id = NEW.judge_id;
        IF v_judge_court IS DISTINCT FROM NEW.court_id THEN
            RAISE EXCEPTION 'Judge % sits in court %, but case % belongs to court %',
                            NEW.judge_id, v_judge_court, NEW.case_number, NEW.court_id
                USING ERRCODE = 'foreign_key_violation';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_case_3_judge_court BEFORE INSERT OR UPDATE OF judge_id, court_id ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_case_judge_court();

/* =============================================================================
   T6. CASE HISTORY  (automatic status timeline)
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_case_history() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.case_status IS DISTINCT FROM OLD.case_status THEN
        INSERT INTO case_history (case_id, old_status, new_status, changed_by, reason, changed_at)
        VALUES (NEW.case_id,
                CASE WHEN TG_OP = 'UPDATE' THEN OLD.case_status END,
                NEW.case_status,
                current_app_user(),
                -- procedures put a human-readable reason here with set_config(..., true)
                COALESCE(NULLIF(current_setting('app.status_reason', true), ''),
                         CASE WHEN TG_OP = 'INSERT' THEN 'Case registered' ELSE 'Status updated' END),
                -- BUSINESS time: when the event legally happened. Normally now(), but a
                -- migration/backfill of old records sets app.effective_at to the real date.
                -- (audit_log.changed_at always stays SYSTEM time = when the row was written.)
                COALESCE(NULLIF(current_setting('app.effective_at', true), '')::TIMESTAMPTZ, now()));
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_case_history AFTER INSERT OR UPDATE OF case_status ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_case_history();

/* =============================================================================
   T7. PREVENT DELETING REAL CASES
   Why: only a case entered by mistake (still FILED, nothing attached) may be removed.
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_case_prevent_delete() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.case_status <> 'FILED'
       OR EXISTS (SELECT 1 FROM hearing WHERE case_id = OLD.case_id)
       OR EXISTS (SELECT 1 FROM payment WHERE case_id = OLD.case_id AND status = 'PAID') THEN
        RAISE EXCEPTION 'Case % cannot be deleted (status %, has hearings or payments). Close it instead.',
                        OLD.case_number, OLD.case_status
            USING ERRCODE = 'restrict_violation';
    END IF;
    RETURN OLD;
END;
$$;

CREATE TRIGGER trg_case_prevent_delete BEFORE DELETE ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_case_prevent_delete();

/* =============================================================================
   T8. HEARING VALIDATION
   Rules: case must be open | courtroom and judge belong to the case's court |
          not on Sunday | within court hours 09:00-18:00 IST | not before filing |
          hearing_no auto-numbered per case.
   (Judge & courtroom double-booking are handled by EXCLUSION constraints.)
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_hearing_validate() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_case        legal_case%ROWTYPE;
    v_room_court  INT;
    v_judge_court INT;
    v_local_start TIMESTAMP := NEW.scheduled_start AT TIME ZONE court_tz();
    v_local_end   TIMESTAMP := NEW.scheduled_end   AT TIME ZONE court_tz();
BEGIN
    -- Lock the parent case row: two sessions adding hearings to the same case
    -- now queue up instead of both computing the same hearing_no.
    SELECT * INTO v_case FROM legal_case WHERE case_id = NEW.case_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Case % does not exist', NEW.case_id USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF TG_OP = 'INSERT' AND NEW.hearing_no IS NULL THEN
        SELECT COALESCE(MAX(hearing_no), 0) + 1 INTO NEW.hearing_no
        FROM hearing WHERE case_id = NEW.case_id;
    END IF;

    -- The remaining checks run for EVERY new hearing (whatever its status), and on
    -- UPDATE only when a scheduled hearing is moved to another time/room/judge.
    -- Plain status changes (SCHEDULED -> COMPLETED/CANCELLED) skip them, which is
    -- what lets the verdict trigger cancel hearings of a case it is closing.
    IF TG_OP = 'INSERT'
       OR (NEW.status = 'SCHEDULED'
           AND (NEW.scheduled_start, NEW.scheduled_end, NEW.courtroom_id, NEW.judge_id, NEW.status)
               IS DISTINCT FROM
               (OLD.scheduled_start, OLD.scheduled_end, OLD.courtroom_id, OLD.judge_id, OLD.status)) THEN

        IF v_case.case_status NOT IN ('FILED','IN_PROGRESS') THEN
            RAISE EXCEPTION 'Cannot schedule a hearing for case % because it is %',
                            v_case.case_number, v_case.case_status USING ERRCODE = 'check_violation';
        END IF;

        SELECT court_id INTO v_room_court  FROM courtroom WHERE courtroom_id = NEW.courtroom_id;
        SELECT court_id INTO v_judge_court FROM judge     WHERE judge_id     = NEW.judge_id;

        IF v_room_court IS DISTINCT FROM v_case.court_id THEN
            RAISE EXCEPTION 'Courtroom % is not in the court hearing case %', NEW.courtroom_id, v_case.case_number
                USING ERRCODE = 'check_violation';
        END IF;
        IF v_judge_court IS DISTINCT FROM v_case.court_id THEN
            RAISE EXCEPTION 'Judge % does not sit in the court hearing case %', NEW.judge_id, v_case.case_number
                USING ERRCODE = 'check_violation';
        END IF;

        IF EXTRACT(ISODOW FROM v_local_start) = 7 THEN
            RAISE EXCEPTION 'Hearings cannot be scheduled on a Sunday (%)', v_local_start::DATE
                USING ERRCODE = 'check_violation';
        END IF;

        IF v_local_start::TIME < TIME '09:00' OR v_local_end::TIME > TIME '18:00'
           OR v_local_start::DATE <> v_local_end::DATE THEN
            RAISE EXCEPTION 'Hearing must be within court hours 09:00-18:00 IST (got % to %)',
                            v_local_start, v_local_end USING ERRCODE = 'check_violation';
        END IF;

        IF v_local_start::DATE < v_case.filing_date THEN
            RAISE EXCEPTION 'Hearing date % is before the filing date %', v_local_start::DATE, v_case.filing_date
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_hearing_1_validate BEFORE INSERT OR UPDATE ON hearing
    FOR EACH ROW EXECUTE FUNCTION trg_fn_hearing_validate();

/* =============================================================================
   T9. LAWYER DOUBLE-BOOKING
   A lawyer is linked to hearings only indirectly (through represents), so an
   EXCLUDE constraint cannot express this rule -> trigger + advisory lock.
   ============================================================================= */

-- Returns the first conflicting hearing for this lawyer in [p_start, p_end), or NULL.
CREATE OR REPLACE FUNCTION lawyer_conflict(p_lawyer_id INT, p_start TIMESTAMPTZ, p_end TIMESTAMPTZ,
                                           p_ignore_case INT DEFAULT NULL)
RETURNS INT LANGUAGE sql STABLE AS $$
    SELECT h.hearing_id
    FROM   represents r
    JOIN   hearing h ON h.case_id = r.case_id
    WHERE  r.lawyer_id = p_lawyer_id
      AND  h.status IN ('SCHEDULED','COMPLETED')
      AND  (p_ignore_case IS NULL OR h.case_id <> p_ignore_case)
      AND  tstzrange(h.scheduled_start, h.scheduled_end, '[)') && tstzrange(p_start, p_end, '[)')
    LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION trg_fn_hearing_lawyer_overlap() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_lawyer   INT;
    v_conflict INT;
BEGIN
    -- Invalid times: step aside and let CHECK chk_hearing_time_order report it
    -- (building tstzrange(end < start) here would raise a vaguer "range bound" error).
    -- Cancelled/adjourned hearings don't occupy anyone's time.
    IF NEW.scheduled_end <= NEW.scheduled_start OR NEW.status NOT IN ('SCHEDULED','COMPLETED') THEN
        RETURN NEW;
    END IF;
    -- On UPDATE, only re-check if the time moved or the hearing became active again.
    IF TG_OP = 'UPDATE'
       AND (NEW.scheduled_start, NEW.scheduled_end) IS NOT DISTINCT FROM (OLD.scheduled_start, OLD.scheduled_end)
       AND OLD.status IN ('SCHEDULED','COMPLETED') THEN
        RETURN NEW;
    END IF;

    -- ORDER BY lawyer_id: always take locks in the same order -> no deadlocks.
    FOR v_lawyer IN SELECT lawyer_id FROM represents WHERE case_id = NEW.case_id ORDER BY lawyer_id LOOP
        -- Transaction-level advisory lock per lawyer: a second session booking the
        -- same lawyer waits here until we commit, so both can't pass the check.
        PERFORM pg_advisory_xact_lock(hashtext('lawyer'), v_lawyer);

        v_conflict := lawyer_conflict(v_lawyer, NEW.scheduled_start, NEW.scheduled_end, NEW.case_id);
        IF v_conflict IS NOT NULL THEN
            RAISE EXCEPTION 'Lawyer % already has hearing % at that time', v_lawyer, v_conflict
                USING ERRCODE = 'exclusion_violation';
        END IF;
    END LOOP;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_hearing_2_lawyer_overlap BEFORE INSERT OR UPDATE ON hearing
    FOR EACH ROW EXECUTE FUNCTION trg_fn_hearing_lawyer_overlap();

-- Same rule from the other direction: adding a lawyer to a case whose upcoming
-- hearings clash with that lawyer's existing diary.
CREATE OR REPLACE FUNCTION trg_fn_represents_lawyer_overlap() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_h        RECORD;
    v_conflict INT;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('lawyer'), NEW.lawyer_id);
    FOR v_h IN SELECT scheduled_start, scheduled_end FROM hearing
               WHERE case_id = NEW.case_id AND status = 'SCHEDULED' LOOP
        v_conflict := lawyer_conflict(NEW.lawyer_id, v_h.scheduled_start, v_h.scheduled_end, NEW.case_id);
        IF v_conflict IS NOT NULL THEN
            RAISE EXCEPTION 'Lawyer % cannot join case %: clashes with their hearing %',
                            NEW.lawyer_id, NEW.case_id, v_conflict USING ERRCODE = 'exclusion_violation';
        END IF;
    END LOOP;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_represents_lawyer_overlap BEFORE INSERT ON represents
    FOR EACH ROW EXECUTE FUNCTION trg_fn_represents_lawyer_overlap();

/* =============================================================================
   T10. FIRST HEARING MOVES CASE  FILED -> IN_PROGRESS
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_hearing_starts_case() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status IN ('SCHEDULED','COMPLETED','ADJOURNED') THEN
        PERFORM set_config('app.status_reason', 'First hearing listed', true);
        UPDATE legal_case SET case_status = 'IN_PROGRESS'
        WHERE case_id = NEW.case_id AND case_status = 'FILED';
        PERFORM set_config('app.status_reason', '', true);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_hearing_3_starts_case AFTER INSERT ON hearing
    FOR EACH ROW EXECUTE FUNCTION trg_fn_hearing_starts_case();

/* =============================================================================
   T11. VERDICT RULES  +  VERDICT AUTOMATICALLY CLOSES THE CASE
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_verdict_validate() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_case    legal_case%ROWTYPE;
    v_hearing hearing%ROWTYPE;
BEGIN
    SELECT * INTO v_case    FROM legal_case WHERE case_id    = NEW.case_id FOR UPDATE;
    SELECT * INTO v_hearing FROM hearing    WHERE hearing_id = NEW.hearing_id;

    IF v_case.case_status NOT IN ('FILED','IN_PROGRESS','ON_HOLD') THEN
        RAISE EXCEPTION 'Case % is % - a verdict can only be recorded on an open case',
                        v_case.case_number, v_case.case_status USING ERRCODE = 'check_violation';
    END IF;

    IF v_hearing.status IN ('CANCELLED','ADJOURNED') THEN
        RAISE EXCEPTION 'Verdict cannot be pronounced at a % hearing', v_hearing.status
            USING ERRCODE = 'check_violation';
    END IF;

    -- A verdict is pronounced AT a hearing, so that hearing can't be in the future.
    IF v_hearing.scheduled_start > now() THEN
        RAISE EXCEPTION 'Hearing % has not taken place yet (%); verdict cannot be recorded',
                        v_hearing.hearing_id, v_hearing.scheduled_start USING ERRCODE = 'check_violation';
    END IF;

    -- The verdict date is the date of the hearing where it was pronounced.
    NEW.verdict_date := COALESCE(NEW.verdict_date, (v_hearing.scheduled_start AT TIME ZONE court_tz())::DATE);
    IF NEW.verdict_date <> (v_hearing.scheduled_start AT TIME ZONE court_tz())::DATE THEN
        RAISE EXCEPTION 'Verdict date % does not match hearing date %',
                        NEW.verdict_date, (v_hearing.scheduled_start AT TIME ZONE court_tz())::DATE
            USING ERRCODE = 'check_violation';
    END IF;

    -- Court fee must be settled before final judgment.
    IF EXISTS (SELECT 1 FROM payment WHERE case_id = NEW.case_id
               AND payment_type = 'COURT_FEE' AND status IN ('PENDING','FAILED')) THEN
        RAISE EXCEPTION 'Case % has an unpaid court fee; verdict cannot be recorded', v_case.case_number
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_verdict_1_validate BEFORE INSERT ON verdict
    FOR EACH ROW EXECUTE FUNCTION trg_fn_verdict_validate();

CREATE OR REPLACE FUNCTION trg_fn_verdict_closes_case() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    -- 1. the hearing where the verdict was given is, by definition, completed
    UPDATE hearing SET status = 'COMPLETED'
    WHERE hearing_id = NEW.hearing_id AND status = 'SCHEDULED';

    -- 2. any other hearings still on the diary are no longer needed
    UPDATE hearing SET status = 'CANCELLED',
                       outcome_notes = 'Auto-cancelled: verdict pronounced on ' || NEW.verdict_date
    WHERE case_id = NEW.case_id AND hearing_id <> NEW.hearing_id AND status = 'SCHEDULED';

    -- 3. close the case (status guard + history triggers fire on this UPDATE)
    PERFORM set_config('app.status_reason', 'Verdict: ' || NEW.verdict_type, true);
    UPDATE legal_case
    SET    case_status = 'CLOSED', closed_date = NEW.verdict_date, closure_reason = 'VERDICT'
    WHERE  case_id = NEW.case_id;
    PERFORM set_config('app.status_reason', '', true);

    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_verdict_2_closes_case AFTER INSERT ON verdict
    FOR EACH ROW EXECUTE FUNCTION trg_fn_verdict_closes_case();

/* =============================================================================
   T12. APPEAL RULES  +  APPEAL CHANGES CASE STATUS
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_appeal_validate() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    c_limitation_days CONSTANT INT := 90;  -- appeal must be filed within 90 days of the decision
    v_case         legal_case%ROWTYPE;
    v_forum        INT;    -- court whose decision is being challenged
    v_decided_on   DATE;
BEGIN
    IF TG_OP = 'INSERT' THEN
        SELECT * INTO v_case FROM legal_case WHERE case_id = NEW.case_id FOR UPDATE;

        IF v_case.case_status <> 'CLOSED' OR v_case.closure_reason NOT IN ('VERDICT','APPEAL_DECIDED') THEN
            RAISE EXCEPTION 'Only a decided case can be appealed (case % is %, reason %)',
                            v_case.case_number, v_case.case_status, COALESCE(v_case.closure_reason, '-')
                USING ERRCODE = 'check_violation';
        END IF;

        -- The decision being challenged is the latest decided appeal, else the original verdict.
        SELECT a.to_court_id, a.decided_on INTO v_forum, v_decided_on
        FROM appeal a
        WHERE a.case_id = NEW.case_id AND a.appeal_status IN ('ALLOWED','DISMISSED')
        ORDER BY a.decided_on DESC, a.appeal_id DESC LIMIT 1;

        IF v_forum IS NULL THEN
            v_forum := v_case.court_id;
            SELECT verdict_date INTO v_decided_on FROM verdict WHERE case_id = NEW.case_id;
        END IF;

        NEW.from_court_id := COALESCE(NEW.from_court_id, v_forum);
        IF NEW.from_court_id <> v_forum THEN
            RAISE EXCEPTION 'Appeal must be against court % (the last decision), not court %',
                            v_forum, NEW.from_court_id USING ERRCODE = 'check_violation';
        END IF;

        IF NOT is_higher_court(NEW.from_court_id, NEW.to_court_id) THEN
            RAISE EXCEPTION 'Court % is not a higher court than court %', NEW.to_court_id, NEW.from_court_id
                USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.filed_on < v_decided_on OR NEW.filed_on > v_decided_on + c_limitation_days THEN
            RAISE EXCEPTION 'Appeal filed on % is outside the limitation period (% to %)',
                            NEW.filed_on, v_decided_on, v_decided_on + c_limitation_days
                USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.filed_by_lawyer_id IS NOT NULL AND NOT EXISTS
           (SELECT 1 FROM represents WHERE case_id = NEW.case_id AND lawyer_id = NEW.filed_by_lawyer_id) THEN
            RAISE EXCEPTION 'Lawyer % does not represent case %', NEW.filed_by_lawyer_id, v_case.case_number
                USING ERRCODE = 'check_violation';
        END IF;

    ELSIF NEW.appeal_status IS DISTINCT FROM OLD.appeal_status THEN
        -- appeal state machine
        IF NOT ((OLD.appeal_status = 'FILED'    AND NEW.appeal_status IN ('ADMITTED','DISMISSED','WITHDRAWN'))
             OR (OLD.appeal_status = 'ADMITTED' AND NEW.appeal_status IN ('ALLOWED','DISMISSED','WITHDRAWN'))) THEN
            RAISE EXCEPTION 'Illegal appeal status change % -> %', OLD.appeal_status, NEW.appeal_status
                USING ERRCODE = 'check_violation';
        END IF;
        IF NEW.appeal_status IN ('ALLOWED','DISMISSED','WITHDRAWN') THEN
            NEW.decided_on := COALESCE(NEW.decided_on, CURRENT_DATE);
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_appeal_1_validate BEFORE INSERT OR UPDATE ON appeal
    FOR EACH ROW EXECUTE FUNCTION trg_fn_appeal_validate();

CREATE OR REPLACE FUNCTION trg_fn_appeal_sync_case() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM set_config('app.status_reason', 'Appeal #' || NEW.appeal_id || ' filed', true);
        UPDATE legal_case SET case_status = 'UNDER_APPEAL' WHERE case_id = NEW.case_id;

    ELSIF NEW.appeal_status IN ('ALLOWED','DISMISSED','WITHDRAWN')
          AND OLD.appeal_status NOT IN ('ALLOWED','DISMISSED','WITHDRAWN') THEN
        PERFORM set_config('app.status_reason', 'Appeal #' || NEW.appeal_id || ' ' || NEW.appeal_status, true);
        UPDATE legal_case
        SET    case_status = 'CLOSED',
               closed_date = GREATEST(closed_date, NEW.decided_on),
               closure_reason = CASE WHEN NEW.appeal_status = 'WITHDRAWN' THEN closure_reason
                                     ELSE 'APPEAL_DECIDED' END
        WHERE  case_id = NEW.case_id;
    END IF;
    PERFORM set_config('app.status_reason', '', true);
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_appeal_2_sync_case AFTER INSERT OR UPDATE OF appeal_status ON appeal
    FOR EACH ROW EXECUTE FUNCTION trg_fn_appeal_sync_case();

/* =============================================================================
   T13. DOCUMENT RULES
   - closed cases only accept post-judgment documents
   - documents are never hard-deleted (soft delete via is_deleted)
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_document_rules() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_status VARCHAR(20);
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Documents are legal records and cannot be deleted. Use UPDATE ... SET is_deleted = true'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT case_status INTO v_status FROM legal_case WHERE case_id = NEW.case_id;
    IF v_status IN ('CLOSED','UNDER_APPEAL')
       AND NEW.doc_type NOT IN ('Judgment Copy','Court Order','Appeal Memo') THEN
        RAISE EXCEPTION 'Case is %; only Judgment Copy, Court Order or Appeal Memo can be uploaded (got %)',
                        v_status, NEW.doc_type USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_document_rules BEFORE INSERT OR DELETE ON document
    FOR EACH ROW EXECUTE FUNCTION trg_fn_document_rules();

/* =============================================================================
   T14. PAYMENT STATUS RULES
   PENDING -> PAID | FAILED ;  FAILED -> PENDING (retry) ;  PAID -> REFUNDED
   ============================================================================= */
CREATE OR REPLACE FUNCTION trg_fn_payment_status() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.amount, NEW.case_id, NEW.payment_type) IS DISTINCT FROM (OLD.amount, OLD.case_id, OLD.payment_type)
           AND OLD.status <> 'PENDING' THEN
            RAISE EXCEPTION 'Amount/case/type of a % payment cannot be changed', OLD.status
                USING ERRCODE = 'check_violation';
        END IF;

        IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
               (OLD.status = 'PENDING' AND NEW.status IN ('PAID','FAILED'))
            OR (OLD.status = 'FAILED'  AND NEW.status = 'PENDING')
            OR (OLD.status = 'PAID'    AND NEW.status = 'REFUNDED')) THEN
            RAISE EXCEPTION 'Illegal payment status change % -> %', OLD.status, NEW.status
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;

    IF NEW.status = 'PAID' AND NEW.paid_at IS NULL THEN
        NEW.paid_at := now();
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_payment_status BEFORE INSERT OR UPDATE ON payment
    FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_status();
