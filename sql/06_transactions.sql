/* =============================================================================
   File 06 : TRANSACTIONS  (ACID in practice)
   -----------------------------------------------------------------------------
   Every demo here ends in ROLLBACK, so running this file changes nothing.
   Read it top to bottom alongside docs/05_transactions.md.

   Two-terminal experiments (row locks, race conditions, isolation levels) can't
   be shown in one script; they are written out step by step in the doc.
   ============================================================================= */
SET search_path TO lcms, public;
\echo
\echo '=== DEMO 1: Atomicity - a multi-step business action is all-or-nothing ==='

BEGIN;
-- Pick a running case that has a future hearing, and the other judge of its court.
CREATE TEMP TABLE demo1 ON COMMIT DROP AS
SELECT c.case_id, c.case_number, c.judge_id AS old_judge,
       (SELECT j.judge_id FROM judge j WHERE j.court_id = c.court_id AND j.judge_id <> c.judge_id LIMIT 1) AS new_judge,
       h.scheduled_start
FROM legal_case c
JOIN hearing h ON h.case_id = c.case_id AND h.status = 'SCHEDULED'
WHERE c.case_status = 'IN_PROGRESS'
ORDER BY h.scheduled_start
LIMIT 1;

-- Make the new judge busy at exactly that time, using a different case of theirs.
DO $$
DECLARE d RECORD; v_case INT; v_room INT;
BEGIN
    SELECT * INTO d FROM demo1;
    SELECT c.case_id INTO v_case FROM legal_case c
    WHERE c.judge_id = d.new_judge AND c.case_status IN ('FILED','IN_PROGRESS')
      AND NOT EXISTS (SELECT 1 FROM represents r1 JOIN represents r2 USING (lawyer_id)
                      WHERE r1.case_id = c.case_id AND r2.case_id = d.case_id)
    LIMIT 1;
    SELECT courtroom_id INTO v_room FROM courtroom cr
    WHERE cr.court_id = (SELECT court_id FROM legal_case WHERE case_id = d.case_id)
      AND NOT EXISTS (SELECT 1 FROM hearing h WHERE h.courtroom_id = cr.courtroom_id
                      AND h.status = 'SCHEDULED' AND h.scheduled_start = d.scheduled_start)
    LIMIT 1;
    INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end, purpose)
    VALUES (v_case, NULL, v_room, d.new_judge, d.scheduled_start, d.scheduled_start + INTERVAL '1 hour', 'Demo clash');
    RAISE NOTICE 'Judge % now busy at %', d.new_judge, d.scheduled_start;
END $$;

SELECT case_number, old_judge AS judge_before FROM demo1;

-- transfer_case = step 1 (update case) + step 2 (update hearings). Step 2 will fail.
DO $$
DECLARE d RECORD;
BEGIN
    SELECT * INTO d FROM demo1;
    BEGIN
        CALL transfer_case(d.case_id, d.new_judge, 'Demo transfer');
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'transfer_case failed as expected: %', SQLERRM;
    END;
END $$;

-- Step 1 was undone as well: the case still has its original judge.
SELECT d.case_number, c.judge_id AS judge_after, (c.judge_id = d.old_judge) AS unchanged
FROM demo1 d JOIN legal_case c USING (case_id);
ROLLBACK;


\echo
\echo '=== DEMO 2: SAVEPOINT - undo part of a transaction, keep the rest ==='

BEGIN;
SELECT set_config('app.current_user_id', '1001', true);

-- A registry clerk marks all running Family matters URGENT...
SAVEPOINT before_priority_change;
UPDATE legal_case SET priority = 'URGENT' WHERE case_type = 'Family' AND case_status = 'IN_PROGRESS';
SELECT COUNT(*) AS urgent_family_cases FROM legal_case WHERE case_type = 'Family' AND priority = 'URGENT';

-- ...realises it was the wrong filter, and undoes ONLY that step.
ROLLBACK TO SAVEPOINT before_priority_change;
SELECT COUNT(*) AS urgent_family_cases_after_rollback_to_savepoint
FROM legal_case WHERE case_type = 'Family' AND priority = 'URGENT';

-- Work done after the savepoint is independent and can still be committed.
UPDATE legal_case SET priority = 'HIGH'
WHERE case_id = (SELECT MIN(case_id) FROM legal_case WHERE case_status = 'IN_PROGRESS');
ROLLBACK;   -- (demo only; in real life this would be COMMIT)


\echo
\echo '=== DEMO 3: Savepoints inside PL/pgSQL - bulk scheduling that skips conflicts ==='
-- A BEGIN ... EXCEPTION block in PL/pgSQL is an implicit SAVEPOINT:
-- a failed booking is rolled back on its own, the successful ones stay.

BEGIN;
DO $$
DECLARE
    v_case RECORD;
    v_ok   INT := 0;
    v_fail INT := 0;
    v_slot TIMESTAMPTZ := court_time(next_court_day(CURRENT_DATE, 20), TIME '10:00');
BEGIN
    -- Try to put EVERY in-progress case of one court at the same 10:00 slot.
    FOR v_case IN SELECT case_id, case_number FROM legal_case
                  WHERE court_id = 7 AND case_status = 'IN_PROGRESS' ORDER BY case_id LOOP
        BEGIN
            PERFORM schedule_hearing(v_case.case_id, v_slot);
            v_ok := v_ok + 1;
        EXCEPTION WHEN OTHERS THEN
            v_fail := v_fail + 1;
            RAISE NOTICE 'skipped %: %', v_case.case_number, left(SQLERRM, 80);
        END;
    END LOOP;
    RAISE NOTICE 'Booked % hearings, skipped % conflicts (a court has 2 judges and 2 rooms)', v_ok, v_fail;
END $$;
ROLLBACK;


\echo
\echo '=== DEMO 4: SELECT ... FOR UPDATE SKIP LOCKED - a safe work queue ==='
-- Several payment-reminder workers run in parallel. Each grabs up to 5 overdue
-- invoices; SKIP LOCKED means worker B silently skips rows worker A is holding,
-- so no invoice is processed twice and no worker blocks.

BEGIN;
SELECT p.payment_id, c.case_number, p.amount, p.due_date
FROM payment p
JOIN legal_case c USING (case_id)
WHERE p.status = 'PENDING'
ORDER BY p.due_date
LIMIT 5
FOR UPDATE OF p SKIP LOCKED;
ROLLBACK;


\echo
\echo '=== DEMO 5: Isolation levels - what each transaction "sees" ==='
-- READ COMMITTED (default): each statement sees data committed before IT started.
-- REPEATABLE READ: every statement sees the snapshot taken at the FIRST statement.
-- Useful for a consistent month-end report whose queries must agree with each other.

BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT COUNT(*) AS open_cases  FROM legal_case WHERE case_status IN ('FILED','IN_PROGRESS','ON_HOLD');
SELECT COUNT(*) AS open_hearings FROM hearing  WHERE status = 'SCHEDULED';
-- Even if other sessions commit new cases now, both numbers above belong to the same snapshot.
SHOW transaction_isolation;
COMMIT;


\echo
\echo '=== DEMO 6: Who changed what, in which transaction (audit_log + txid) ==='
BEGIN;
SELECT set_config('app.current_user_id', '1002', true);
UPDATE legal_case SET priority = 'URGENT'
WHERE case_id = (SELECT MIN(case_id) FROM legal_case WHERE case_status = 'IN_PROGRESS');

SELECT audit_id, table_name, operation, row_pk, changed_columns,
       old_data ->> 'priority' AS old_priority, new_data ->> 'priority' AS new_priority,
       app_user_id, txid = txid_current() AS same_transaction
FROM audit_log
ORDER BY audit_id DESC
LIMIT 1;
ROLLBACK;   -- the audit row disappears too: auditing is part of the same atomic transaction
