# 04 · Stored Functions & Procedures

**File:** `sql/04_functions_procedures.sql` · **Session 4**

## Function or procedure?

| | `FUNCTION` | `PROCEDURE` |
|---|---|---|
| Called with | `SELECT f(...)` or inside a query | `CALL p(...)` |
| Returns | a value, a row, or a table | nothing (use `INOUT` parameters) |
| Transactions | always runs inside the caller's transaction | may `COMMIT`/`ROLLBACK` inside, if not called within an explicit `BEGIN` block |
| Used here for | actions that return an id (`register_case`, `schedule_hearing`), read helpers | workflows with no natural return value (`close_case`, `transfer_case`), batch jobs with intermediate commits (`refresh_analytics`) |

Both are **atomic by default**: if any statement inside raises an error, everything the call did is undone.

## Why put business logic inside the database?

1. **One source of truth.** A web app, a mobile app, a nightly import and a DBA's psql session all go through the same `schedule_hearing()`. The rules can't differ between them.
2. **Atomicity for free.** `register_case` creates a case, a lawyer link and a fee invoice. Doing that from an application needs careful transaction handling; in a function it's all-or-nothing automatically.
3. **Fewer round trips.** One call instead of 6–8 queries over the network.
4. **Security.** The application can be granted `EXECUTE` on functions without direct `INSERT` rights on tables.
5. **Row locks live next to the data** they protect (`SELECT … FOR UPDATE`).

**Counter-argument you should acknowledge in an interview:** database code is harder to unit-test and version than application code. This project mitigates that with SQL files in git, `CREATE OR REPLACE`, and an automated test suite (`tests/test_business_rules.sql`).

## PL/pgSQL building blocks used below

| Syntax | Meaning |
|---|---|
| `DECLARE v legal_case%ROWTYPE;` | variable shaped like a table row |
| `SELECT … INTO v FROM …;` | put a query result into a variable |
| `IF NOT FOUND THEN` | the previous `SELECT INTO`/`UPDATE` matched no row |
| `RAISE EXCEPTION 'text %', val USING ERRCODE = '…'` | abort with a message; `%` is replaced by `val` |
| `PERFORM f();` | call something and discard the result |
| `GET DIAGNOSTICS n = ROW_COUNT;` | how many rows the last statement changed |
| `BEGIN … EXCEPTION WHEN x THEN … END;` | catch an error; the block acts as a savepoint |
| `RETURN QUERY SELECT …` | return rows from a `RETURNS TABLE` function |
| `set_config('app.x', val, true)` | transaction-local setting that triggers can read |

---

## 1. `register_case()`: file a new case

**Business logic:** validate the petitioner, court and lawyer → assign the least-busy judge of that court (unless one is given) → generate a case number like `CRL/2026/000123` → create the case → link the petitioner's lawyer → raise a court-fee invoice due in 14 days.

**Why in the database:** five inserts that must succeed or fail together, plus a load-balancing decision that must see committed data and be protected from concurrent registrations.

```sql
CREATE OR REPLACE FUNCTION register_case(
    p_title TEXT, p_case_type TEXT, p_petitioner_id INT, p_respondent_name TEXT,
    p_court_id INT, p_lawyer_id INT,
    p_priority TEXT DEFAULT 'NORMAL', p_judge_id INT DEFAULT NULL,
    p_filing_date DATE DEFAULT CURRENT_DATE, p_court_fee NUMERIC DEFAULT 500)      -- (1)
RETURNS TABLE (case_id INT, case_number VARCHAR, judge_id INT)                    -- (2)
LANGUAGE plpgsql AS $$
#variable_conflict use_column                                                     -- (3)
DECLARE
    v_case_id INT; v_number VARCHAR(30); v_judge_id INT := p_judge_id; v_prefix TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM petitioner WHERE petitioner_id = p_petitioner_id) THEN
        RAISE EXCEPTION 'Petitioner % not found', p_petitioner_id USING ERRCODE = 'no_data_found';   -- (4)
    END IF;
    -- (same for court and lawyer)

    IF v_judge_id IS NULL THEN
        PERFORM pg_advisory_xact_lock(hashtext('assign_judge'), p_court_id);     -- (5)
        SELECT j.judge_id INTO v_judge_id
        FROM judge j
        LEFT JOIN legal_case c ON c.judge_id = j.judge_id
                              AND c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')   -- (6)
        WHERE j.court_id = p_court_id
        GROUP BY j.judge_id
        ORDER BY COUNT(c.case_id), j.judge_id                                     -- (7)
        LIMIT 1;
        IF v_judge_id IS NULL THEN RAISE EXCEPTION 'Court % has no judges to assign', p_court_id; END IF;
    END IF;

    v_case_id := nextval(pg_get_serial_sequence('lcms.legal_case', 'case_id'));   -- (8)
    v_prefix  := CASE p_case_type WHEN 'Criminal' THEN 'CRL' WHEN 'Civil' THEN 'CIV' ... ELSE 'GEN' END;
    v_number  := v_prefix || '/' || EXTRACT(YEAR FROM p_filing_date) || '/' || lpad(v_case_id::TEXT, 6, '0');

    PERFORM set_config('app.status_reason', 'Case registered', true);            -- (9)
    INSERT INTO legal_case (case_id, case_number, title, case_type, priority, filing_date,
                            petitioner_id, respondent_name, court_id, judge_id)
    VALUES (v_case_id, v_number, p_title, p_case_type, p_priority, p_filing_date,
            p_petitioner_id, p_respondent_name, p_court_id, v_judge_id);          -- (10)

    INSERT INTO represents (case_id, lawyer_id, side, engaged_on)
    VALUES (v_case_id, p_lawyer_id, 'PETITIONER', p_filing_date);

    IF p_court_fee > 0 THEN
        INSERT INTO payment (case_id, payer_id, payment_type, amount, due_date, created_at)
        VALUES (v_case_id, p_petitioner_id, 'COURT_FEE', p_court_fee, p_filing_date + 14, p_filing_date);
    END IF;

    PERFORM set_config('app.status_reason', '', true);
    RETURN QUERY SELECT v_case_id, v_number, v_judge_id;                          -- (11)
END; $$;
```
1. `DEFAULT` parameters make the common call short; named notation (`p_judge_id => 1105`) makes long calls readable.
2. Returns a one-row table, so the caller gets the id, the printable number and the assigned judge.
3. The output columns are named `case_id` and `judge_id`, the same as table columns. This directive tells PL/pgSQL that an unqualified name in SQL means the **column**, avoiding "ambiguous reference" errors.
4. Friendly errors. An FK would also reject a bad id, but with a message like `violates foreign key constraint "legal_case_petitioner_id_fkey"`.
5. **Race protection for load balancing.** Two clerks registering cases in the same court at the same instant would both see judge A as least busy and both assign A. The per-court advisory lock makes them take turns (released at commit).
6. The case condition sits in the `ON` clause, **not** `WHERE`. With `WHERE`, judges with zero open cases would disappear from the `LEFT JOIN` result, and the least-busy judge could never be picked.
7. Fewest open cases first; `judge_id` breaks ties deterministically.
8. Reserve the id first so it can appear in the case number. Identity columns are backed by a sequence, and `pg_get_serial_sequence` finds it.
9. Tells the history trigger why this row was created.
10. All the triggers fire here: status must start as FILED, the judge must sit in this court, and the audit log and history rows are written.
11. Output.

**Test:**
```sql
SET search_path TO lcms;
SELECT * FROM register_case(
    p_title => 'Cheque bounce: Om Traders', p_case_type => 'Criminal',
    p_petitioner_id => 1305, p_respondent_name => 'Om Traders',
    p_court_id => 7, p_lawyer_id => 1202, p_priority => 'HIGH');
--  case_id | case_number     | judge_id
--       91 | CRL/2026/000091 |     1114      <- least-busy judge of Surat District Court

SELECT * FROM get_case_timeline(91);
SELECT * FROM payment WHERE case_id = 91;      -- PENDING court fee, due in 14 days
```

---

## 2. `find_available_slots()`: suggest hearing dates

**Business logic:** for a case, list working-day slots (10:00–16:00, no Sundays) where the **judge**, **every lawyer on the case**, and **at least one courtroom** of that court are all free.

**Why in the database:** the check touches four tables and thousands of rows. Running it next to the data (with the same range logic as the constraints) is far cheaper than fetching every hearing into the application.

Key parts:
```sql
LANGUAGE sql STABLE
SET jit = off                                                   -- (1)
AS $$
WITH c AS (SELECT lc.case_id, lc.court_id, lc.judge_id FROM legal_case lc WHERE lc.case_id = p_case_id),
candidate AS MATERIALIZED (                                     -- (2)
    SELECT s, s + p_duration AS e, tstzrange(s, s + p_duration, '[)') AS slot
    FROM (SELECT court_time(d::DATE, h::TIME) AS s
          FROM generate_series(p_from, p_from + p_days - 1, INTERVAL '1 day') AS d
          CROSS JOIN generate_series(TIMESTAMP '2000-01-01 10:00', TIMESTAMP '2000-01-01 16:00', INTERVAL '1 hour') AS h
          WHERE EXTRACT(ISODOW FROM d) <> 7) x                  -- (3)
)
SELECT cand.s, cand.e, room.courtroom_id, room.room_no
FROM c CROSS JOIN candidate cand
CROSS JOIN LATERAL (                                            -- (4)
    SELECT cr.courtroom_id, cr.room_no FROM courtroom cr
    WHERE cr.court_id = c.court_id
      AND NOT EXISTS (SELECT 1 FROM hearing h WHERE h.courtroom_id = cr.courtroom_id
                      AND h.status IN ('SCHEDULED','COMPLETED')
                      AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && cand.slot)
    ORDER BY cr.room_no LIMIT 1
) AS room
WHERE NOT EXISTS (/* judge busy */ ...)                         -- (5)
  AND NOT EXISTS (/* any lawyer of this case busy in another case */ ...)
ORDER BY cand.s
LIMIT p_limit;
$$;
```
1. **A real performance fix.** `generate_series` is estimated at 1,000 rows by default, so the planner believed this query was huge and spent about 400 ms JIT-compiling a query that executes in about 5 ms. Found with `EXPLAIN ANALYZE`; `SET jit = off` on this function made the seed load go from 285 s to 5 s. See `docs/09_indexing_and_performance.md`.
2. `MATERIALIZED` computes the candidate slots once.
3. Every day × every hour = candidate slots; Sundays removed.
4. `LATERAL` means "for each candidate row, run this subquery using that row's values". Here: the first free courtroom at that slot. Rows with no free room drop out because it's a `CROSS JOIN`.
5. `NOT EXISTS` anti-joins remove slots where the judge or a lawyer is busy.

**Test:**
```sql
SELECT * FROM lcms.find_available_slots(15, CURRENT_DATE, 14);
```

---

## 3. `schedule_hearing()`: book a hearing

**Business logic:** reject the past, require an assigned judge, report a judge clash naming the conflicting case, auto-pick a free courtroom if none given, insert, and translate a last-moment race-condition error into a clear message.

```sql
CREATE OR REPLACE FUNCTION schedule_hearing(p_case_id INT, p_start TIMESTAMPTZ,
    p_duration INTERVAL DEFAULT INTERVAL '1 hour', p_courtroom_id INT DEFAULT NULL, p_purpose TEXT DEFAULT NULL)
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE v_case legal_case%ROWTYPE; v_end TIMESTAMPTZ := p_start + p_duration;
        v_room INT := p_courtroom_id; v_conflict TEXT; v_hearing_id INT;
BEGIN
    SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Case % not found', p_case_id; END IF;

    IF p_start < now() THEN RAISE EXCEPTION 'Cannot schedule a hearing in the past (%)', p_start; END IF;   -- (1)
    IF v_case.judge_id IS NULL THEN RAISE EXCEPTION 'Case % has no judge assigned', v_case.case_number; END IF;

    SELECT lc.case_number INTO v_conflict                                                                   -- (2)
    FROM hearing h JOIN legal_case lc ON lc.case_id = h.case_id
    WHERE h.judge_id = v_case.judge_id AND h.status IN ('SCHEDULED','COMPLETED')
      AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && tstzrange(p_start, v_end, '[)')
    LIMIT 1;
    IF v_conflict IS NOT NULL THEN
        RAISE EXCEPTION 'Judge % is already hearing case % at that time', v_case.judge_id, v_conflict
            USING ERRCODE = 'exclusion_violation';
    END IF;

    IF v_room IS NULL THEN                                                                                  -- (3)
        SELECT cr.courtroom_id INTO v_room FROM courtroom cr
        WHERE cr.court_id = v_case.court_id AND NOT EXISTS (/* room busy */ ...)
        ORDER BY cr.room_no LIMIT 1;
        IF v_room IS NULL THEN RAISE EXCEPTION 'No courtroom is free in court % at %', v_case.court_id, p_start; END IF;
    END IF;

    BEGIN                                                                                                   -- (4)
        INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end, purpose)
        VALUES (p_case_id, NULL, v_room, v_case.judge_id, p_start, v_end, p_purpose)                      -- (5)
        RETURNING hearing_id INTO v_hearing_id;                                                             -- (6)
    EXCEPTION
        WHEN exclusion_violation THEN
            RAISE EXCEPTION 'Slot % is no longer available: %', p_start, SQLERRM USING ERRCODE = 'exclusion_violation';
    END;
    RETURN v_hearing_id;
END; $$;
```
1. Live scheduling never books the past. (Historical data imports insert directly and are still validated by the triggers.)
2. **Pre-check for a helpful message:** "already hearing CRL/2025/000042" is more useful than a constraint name.
3. Convenience: pick any free room.
4. **Why still catch errors after pre-checking?** Between our SELECT and our INSERT, another user may book the same slot. The exclusion constraint catches that; we convert it to a readable message. **Pre-check for usability, constraint for correctness.**
5. `hearing_no` NULL → auto-numbered by the trigger.
6. `RETURNING` gives back the generated id without a second query.

**Test:**
```sql
SET search_path TO lcms;
SELECT slot_start FROM find_available_slots(15) LIMIT 1 \gset
SELECT schedule_hearing(15, :'slot_start', INTERVAL '1 hour', NULL, 'Final arguments');
SELECT schedule_hearing(15, :'slot_start');            -- again, same time
-- ERROR: Judge 1113 is already hearing case CIV/2026/000015 at that time
```
Automated: **S01–S10**.

---

## 4. `adjourn_hearing()` [PROCEDURE]: adjourn and re-list

**Business logic:** mark a scheduled hearing `ADJOURNED` with a reason, and book the next date with the same duration.

**Why it's a single procedure:** if the new date is unavailable, the hearing must **not** be left adjourned with no next date. Two separate application calls could leave exactly that state.

```sql
CREATE OR REPLACE PROCEDURE adjourn_hearing(p_hearing_id INT, p_new_start TIMESTAMPTZ, p_reason TEXT,
                                           INOUT p_new_hearing_id INT DEFAULT NULL)         -- (1)
LANGUAGE plpgsql AS $$
DECLARE v_h hearing%ROWTYPE;
BEGIN
    SELECT * INTO v_h FROM hearing WHERE hearing_id = p_hearing_id FOR UPDATE;              -- (2)
    IF NOT FOUND THEN RAISE EXCEPTION 'Hearing % not found', p_hearing_id; END IF;
    IF v_h.status <> 'SCHEDULED' THEN RAISE EXCEPTION 'Only a SCHEDULED hearing can be adjourned ...'; END IF;

    UPDATE hearing SET status = 'ADJOURNED', outcome_notes = 'Adjourned: ' || p_reason
    WHERE hearing_id = p_hearing_id;                                                        -- (3)

    p_new_hearing_id := schedule_hearing(v_h.case_id, p_new_start,
                                         v_h.scheduled_end - v_h.scheduled_start,          -- (4)
                                         NULL, 'Adjourned from hearing #' || v_h.hearing_no);
END; $$;
```
1. `INOUT` is how a procedure returns a value: `CALL adjourn_hearing(42, '...', 'Witness absent', NULL);` displays the new id.
2. Lock the hearing so two clerks can't adjourn it simultaneously.
3. Adjourned hearings leave the exclusion constraints' `WHERE`, so the old slot is freed.
4. Same length as the original. If `schedule_hearing` raises, the UPDATE in step 3 is undone too.

**Test:** automated **T03–T05** (T03/T04 prove the rollback).

---

## 5. `record_verdict()`

A deliberately thin wrapper that inserts the verdict with `verdict_date` NULL. The triggers (T11) validate, fill the date, complete the hearing, cancel remaining hearings and close the case.
```sql
SELECT lcms.record_verdict(p_hearing_id => 120, p_verdict_type => 'ACQUITTED', p_summary => 'Benefit of doubt');
```
**Why keep the logic in triggers, not here?** Then even a direct `INSERT INTO verdict` (an import, a DBA fix) closes the case correctly.

---

## 6. `close_case()` [PROCEDURE]: close without a verdict

**Business logic:** withdrawal, settlement or dismissal in default. Rejects `VERDICT` (that must go through `record_verdict`), locks the case, cancels future hearings, closes with a reason that includes how many hearings were cancelled.

```sql
IF p_reason NOT IN ('WITHDRAWN','SETTLED','DISMISSED_IN_DEFAULT') THEN RAISE ...;             -- (1)
SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id FOR UPDATE;                   -- (2)
IF v_case.case_status NOT IN ('FILED','IN_PROGRESS','ON_HOLD') THEN RAISE ...;

UPDATE hearing SET status = 'CANCELLED', outcome_notes = 'Case ' || lower(p_reason)
WHERE case_id = p_case_id AND status = 'SCHEDULED';
GET DIAGNOSTICS v_cancelled = ROW_COUNT;                                                     -- (3)

PERFORM set_config('app.status_reason',
    p_reason || COALESCE(': ' || p_note, '') || ' (' || v_cancelled || ' hearings cancelled)', true);  -- (4)
UPDATE legal_case SET case_status = 'CLOSED', closed_date = p_date, closure_reason = p_reason
WHERE case_id = p_case_id;
```
1. Guards the closure reason.
2. `FOR UPDATE` blocks a concurrent `schedule_hearing`, whose trigger also locks this row, until we finish.
3. Number of rows the UPDATE touched.
4. `': ' || NULL` is NULL, so `COALESCE` drops the separator when there's no note, a common string-building idiom.

**Test:**
```sql
CALL lcms.close_case(p_case_id => 20, p_reason => 'SETTLED', p_note => 'Lok Adalat settlement');
SELECT * FROM lcms.get_case_timeline(20) ORDER BY event_time DESC LIMIT 3;
```
Automated: **T06, T07**.

---

## 7. `file_appeal()` / `decide_appeal()`

`file_appeal` inserts with `from_court_id = NULL`; the trigger derives the correct court, checks the hierarchy, the 90-day limitation and the lawyer. `decide_appeal` moves the appeal through its state machine; the trigger updates the case.

```sql
SET search_path TO lcms;
-- a case closed by verdict within the last 90 days
SELECT c.case_id, ct.parent_court_id FROM legal_case c JOIN verdict v USING (case_id) JOIN court ct USING (court_id)
WHERE c.case_status = 'CLOSED' AND c.closure_reason = 'VERDICT' AND v.verdict_date >= CURRENT_DATE - 90 LIMIT 1 \gset
SELECT file_appeal(:case_id, :parent_court_id, NULL, 'Error in appreciation of evidence') AS appeal_id \gset
SELECT case_status FROM legal_case WHERE case_id = :case_id;       -- UNDER_APPEAL
CALL decide_appeal(:appeal_id, 'ADMITTED');
CALL decide_appeal(:appeal_id, 'DISMISSED');
SELECT case_status, closure_reason FROM legal_case WHERE case_id = :case_id;   -- CLOSED | APPEAL_DECIDED
```
Automated: **A01–A08**.

---

## 8. `transfer_case()` [PROCEDURE]: the key transaction example

**Business logic:** move a case to another judge of the same court (e.g. a judge is transferred or recuses) **and** move all its future hearings to that judge.

**Why it matters:** the two steps must succeed together. A case whose judge changed but whose hearings still list the old judge would put the wrong judge's name on the cause list.

```sql
SELECT * INTO v_case FROM legal_case WHERE case_id = p_case_id FOR UPDATE;
-- validations: exists, open, not already with that judge

UPDATE legal_case SET judge_id = p_new_judge_id WHERE case_id = p_case_id;                  -- step 1 (T5 checks court)

BEGIN
    UPDATE hearing SET judge_id = p_new_judge_id
    WHERE case_id = p_case_id AND status = 'SCHEDULED' AND scheduled_start > now();          -- step 2 (EXCLUDE checks diary)
    GET DIAGNOSTICS v_moved = ROW_COUNT;
EXCEPTION WHEN exclusion_violation THEN
    RAISE EXCEPTION 'Transfer of % aborted: judge % is busy at one of its hearing times',
                    v_case.case_number, p_new_judge_id USING ERRCODE = 'exclusion_violation';
END;
RAISE NOTICE 'Case % transferred to judge % (% future hearings moved). Reason: %', ...;
```
If step 2 fails, the re-raised exception aborts the whole `CALL`, which also undoes step 1. `sql/06_transactions.sql` Demo 1 shows this with real data; tests **T01/T02** prove it automatically.

---

## 9. `record_payment()` [PROCEDURE]

```sql
SELECT status INTO v_status FROM payment WHERE payment_id = p_payment_id FOR UPDATE;
IF v_status <> 'PENDING' THEN RAISE EXCEPTION 'Payment % is %, not PENDING', ...; END IF;
UPDATE payment SET status = 'PAID', payment_method = p_method, transaction_ref = p_txn_ref, paid_at = p_paid_at
WHERE payment_id = p_payment_id;
```
**The double-payment problem:** two cashiers open the same invoice. Without `FOR UPDATE`, both read `PENDING` and both record a payment. With it, the second waits, then reads `PAID` and gets a clear error. `uq_payment_transaction_ref` is the second line of defence. **Test:** **T08**.

---

## 10. `get_case_timeline()`

`RETURNS TABLE (event_time, event_type, details)` built from six `UNION ALL` branches (status history, hearings, documents, verdict, appeals, payments), sorted by time. One call gives the complete story of a case.
```sql
SELECT * FROM lcms.get_case_timeline(1);
```
`UNION ALL` rather than `UNION`: the branches can't produce duplicates, so skipping the de-duplication sort is free performance.

---

## Other utilities

- `next_court_day(date, n)`: the n-th working day after a date (skips Sundays); used by tests and seed data.
- `court_time(date, time)`: builds a `TIMESTAMPTZ` from an IST date and time.
- `refresh_analytics()` [PROCEDURE], in `08_materialized_views.sql`: refreshes materialized views with a `COMMIT` after each.
