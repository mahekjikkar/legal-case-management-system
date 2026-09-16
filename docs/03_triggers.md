# 03 · Triggers

**File:** `sql/03_triggers.sql` · **Session 3** · **Tests:** `tests/test_business_rules.sql`

## Before you read: trigger basics in 60 seconds

```sql
CREATE TRIGGER name
  BEFORE | AFTER  INSERT OR UPDATE [OF col] OR DELETE  ON table
  FOR EACH ROW
  [WHEN (condition)]
  EXECUTE FUNCTION trigger_function(optional_args);
```

| Concept | Meaning |
|---|---|
| `BEFORE` trigger | Runs before the row is written. Can **change** `NEW` (e.g. fill a column) or **reject** the row with `RAISE EXCEPTION`. Must `RETURN NEW` (or `OLD` for DELETE). |
| `AFTER` trigger | Runs after the row is written. Used for **side effects** in other tables (history, audit, closing a case). Return value is ignored (`RETURN NULL`). |
| `NEW` / `OLD` | The row after / before the change. `OLD` doesn't exist on INSERT, `NEW` doesn't exist on DELETE. |
| `TG_OP` | `'INSERT'`, `'UPDATE'` or `'DELETE'`. |
| `TG_TABLE_NAME`, `TG_ARGV[]` | Table name, and arguments passed in `CREATE TRIGGER`. |
| `UPDATE OF col` | Fire only when that column appears in the UPDATE's SET list. |
| Firing order | Several triggers on the same table/event fire **alphabetically by name**, which is why names contain `_1_`, `_2_`. |
| Atomicity | A trigger runs inside the same transaction as the statement. If it raises an error, the statement **and everything the trigger did** are rolled back. |

**When to use a trigger:** the rule needs other rows or tables (a CHECK can only see the current row), or a side effect must happen no matter who writes the data.
**When not to:** if a constraint can express the rule, use the constraint. It's faster, declarative and race-free.

## Summary

| # | Trigger | Table | Timing | Purpose |
|---|---|---|---|---|
| T1 | `trg_audit_*` | 7 tables | AFTER I/U/D | Generic JSONB audit trail |
| T2 | `trg_*_immutable`, `trg_payment_no_delete` | audit_log, case_history, verdict, payment | BEFORE U/D | Append-only / legally final records |
| T3 | `trg_case_1_set_updated_at` | legal_case | BEFORE U | Maintain `updated_at` |
| T4 | `trg_case_2_status_guard` | legal_case | BEFORE I/U | Case status state machine |
| T5 | `trg_case_3_judge_court` | legal_case | BEFORE I/U | Judge must sit in the case's court |
| T6 | `trg_case_history` | legal_case | AFTER I/U | Automatic status timeline |
| T7 | `trg_case_prevent_delete` | legal_case | BEFORE D | Real cases can't be deleted |
| T8 | `trg_hearing_1_validate` | hearing | BEFORE I/U | Court hours, Sundays, same court, open case, auto hearing_no |
| T9 | `trg_hearing_2_lawyer_overlap`, `trg_represents_lawyer_overlap` | hearing, represents | BEFORE | Lawyer double-booking |
| T10 | `trg_hearing_3_starts_case` | hearing | AFTER I | First hearing → `IN_PROGRESS` |
| T11 | `trg_verdict_1_validate`, `trg_verdict_2_closes_case` | verdict | BEFORE / AFTER I | **Verdict automatically closes the case** |
| T12 | `trg_appeal_1_validate`, `trg_appeal_2_sync_case` | appeal | BEFORE / AFTER | **Appeal changes case status**, hierarchy + limitation rules |
| T13 | `trg_document_rules` | document | BEFORE I/D | Closed cases accept only judgment documents; no hard deletes |
| T14 | `trg_payment_status` | payment | BEFORE I/U | Payment state machine |

---

## Helper functions used by triggers

```sql
CREATE OR REPLACE FUNCTION current_app_user() RETURNS INT
LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('app.current_user_id', true), '')::INT;
$$;
```
- The database doesn't know which *application* user clicked the button; every request may use the same DB login.
- The application runs `SET LOCAL app.current_user_id = '1001'` at the start of each transaction.
- `current_setting(name, true)`: the `true` means "return NULL if not set" instead of raising an error.
- `NULLIF(x, '')`: turns an empty string into NULL, so `::INT` doesn't fail.
- `STABLE`: same result within one statement, which lets the planner call it once.

`is_higher_court(p_court, p_ancestor)` walks `parent_court_id` upward with a recursive CTE and returns true if `p_ancestor` is somewhere above. Used by the appeal trigger.

---

## T1 · Generic audit trail

**Why it exists:** a legal organisation must answer *"who changed this hearing date, when, and what was it before?"* for compliance and dispute resolution.

**Problem it solves:** without it, an UPDATE silently destroys the previous value. Writing audit code in every application screen is error-prone, and direct SQL fixes would bypass it anyway.

**Code** (abridged):
```sql
CREATE OR REPLACE FUNCTION trg_fn_audit_row() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
DECLARE
    v_old     JSONB := CASE WHEN TG_OP IN ('UPDATE','DELETE') THEN to_jsonb(OLD) END;   -- (1)
    v_new     JSONB := CASE WHEN TG_OP IN ('INSERT','UPDATE') THEN to_jsonb(NEW) END;   -- (2)
    v_row     JSONB := COALESCE(v_new, v_old);                                          -- (3)
    v_pk      TEXT;
    v_changed TEXT[];
BEGIN
    SELECT string_agg(v_row ->> col, ',') INTO v_pk FROM unnest(TG_ARGV) AS col;        -- (4)

    IF TG_OP = 'UPDATE' THEN
        SELECT array_agg(n.key ORDER BY n.key) INTO v_changed                            -- (5)
        FROM jsonb_each(v_new) AS n
        WHERE n.value IS DISTINCT FROM v_old -> n.key;

        IF v_changed IS NULL THEN RETURN NULL; END IF;                                   -- (6)
    END IF;

    INSERT INTO audit_log (table_name, operation, row_pk, old_data, new_data, changed_columns, app_user_id)
    VALUES (TG_TABLE_NAME, left(TG_OP, 1), v_pk, v_old, v_new, v_changed, current_app_user()); -- (7)
    RETURN NULL;                                                                         -- (8)
END; $$;

CREATE TRIGGER trg_audit_legal_case AFTER INSERT OR UPDATE OR DELETE ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('case_id');                           -- (9)
CREATE TRIGGER trg_audit_represents AFTER INSERT OR UPDATE OR DELETE ON represents
    FOR EACH ROW EXECUTE FUNCTION trg_fn_audit_row('case_id', 'lawyer_id');              -- (10)
```

**Line by line:**
1. `to_jsonb(OLD)` converts the whole old row into JSON, e.g. `{"case_id": 7, "priority": "LOW", ...}`. Only UPDATE/DELETE have an OLD row.
2. Same for the new row; only INSERT/UPDATE have one.
3. Whichever row exists, used to read the primary key.
4. `TG_ARGV` holds the PK column names given in `CREATE TRIGGER`. `v_row ->> col` extracts each as text, and `string_agg` joins composite keys as `"12,1201"`. **One function serves every table**; no per-table audit code.
5. For UPDATE, compare each key of the new JSON with the old one. `IS DISTINCT FROM` treats NULL correctly (`NULL = NULL` is unknown, `NULL IS DISTINCT FROM NULL` is false). The result is e.g. `{priority, updated_at}`.
6. An UPDATE that changed nothing (`SET x = x`) isn't logged, so there's no noise.
7. `left(TG_OP, 1)` gives `I`/`U`/`D`. `current_app_user()` records the app user. `db_user`, `txid` and `changed_at` come from column defaults.
8. AFTER trigger → return value ignored.
9. Attach the same function with the table's PK column as argument.
10. Composite-key example.

**Why AFTER and not BEFORE?** We only want to log changes that actually passed all BEFORE triggers and constraints.

**How to test:**
```sql
BEGIN;
SET LOCAL search_path TO lcms;
SET LOCAL app.current_user_id = '1001';
UPDATE legal_case SET priority = 'URGENT' WHERE case_id = 5;
SELECT operation, changed_columns, old_data->>'priority', new_data->>'priority', app_user_id, db_user
FROM audit_log ORDER BY audit_id DESC LIMIT 1;
-- U | {priority,updated_at} | NORMAL | URGENT | 1001 | postgres
ROLLBACK;   -- the audit row disappears too: auditing is part of the same transaction
```
Automated: tests **X01, X02**.

---

## T2 · Append-only and legally final tables

**Why:** an audit log that can be edited is worthless; a pronounced verdict can only be changed by an appeal; financial records must never disappear.

**Problem:** `GRANT`/`REVOKE` protects against other users, but not against the table owner, a buggy migration or an accidental `DELETE` without `WHERE`.

```sql
CREATE OR REPLACE FUNCTION trg_fn_block_modification() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% on table "%" is not allowed: %', TG_OP, TG_TABLE_NAME, TG_ARGV[0]   -- (1)
        USING ERRCODE = 'insufficient_privilege',                                        -- (2)
              HINT    = 'Records in this table are append-only / legally final.';
END; $$;

CREATE TRIGGER trg_audit_log_immutable BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW EXECUTE FUNCTION trg_fn_block_modification('the audit trail is append-only'); -- (3)
CREATE TRIGGER trg_verdict_immutable BEFORE UPDATE OR DELETE ON verdict ...
CREATE TRIGGER trg_payment_no_delete BEFORE DELETE ON payment ...                        -- (4)
```
1. `%` placeholders are filled left to right: operation, table, and the reason passed as an argument.
2. A proper SQLSTATE lets applications handle it (`42501`).
3. One function, reused with a different message per table.
4. Payments may be UPDATEd (status changes) but never DELETEd.

**Test:** `DELETE FROM lcms.audit_log;` → `ERROR: DELETE on table "audit_log" is not allowed`. Automated: **V05, X03, X04**.

---

## T3 · `updated_at` maintenance

```sql
CREATE OR REPLACE FUNCTION trg_fn_set_updated_at() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();   -- change the row before it is written
    RETURN NEW;                -- BEFORE trigger must return the (modified) row
END; $$;
```
**Why:** nobody has to remember to set it; it can't be forged by the client. **Test:** update any case and compare `updated_at`.

---

## T4 · Case status state machine

**Why:** a case has a lifecycle: `FILED → IN_PROGRESS → CLOSED → UNDER_APPEAL → CLOSED`, with `ON_HOLD` for stays.

**Problem:** without it, `UPDATE legal_case SET case_status = 'FILED'` on a closed case would "reopen" it silently, and reports would count it as new.

```sql
CREATE OR REPLACE FUNCTION trg_fn_case_status_guard() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.case_status <> 'FILED' THEN                                    -- (1)
            RAISE EXCEPTION 'A new case must start with status FILED (got %)', NEW.case_status
                USING ERRCODE = 'check_violation';
        END IF;
    ELSIF NEW.case_status IS DISTINCT FROM OLD.case_status THEN               -- (2)
        IF NOT EXISTS (SELECT 1 FROM case_status_transition                   -- (3)
                       WHERE from_status = OLD.case_status AND to_status = NEW.case_status) THEN
            RAISE EXCEPTION 'Illegal status change for case %: % -> %',
                            OLD.case_number, OLD.case_status, NEW.case_status
                USING ERRCODE = 'check_violation',
                      HINT = 'See table case_status_transition for allowed moves.';
        END IF;
    END IF;
    RETURN NEW;
END; $$;

CREATE TRIGGER trg_case_2_status_guard BEFORE INSERT OR UPDATE OF case_status ON legal_case
    FOR EACH ROW EXECUTE FUNCTION trg_fn_case_status_guard();                 -- (4)
```
1. Every case is born `FILED`.
2. Only check when the status really changes.
3. The allowed moves are **data** in `case_status_transition`. `EXISTS` stops at the first match.
4. `UPDATE OF case_status`: updating a title doesn't run this check.

**Test:** `UPDATE lcms.legal_case SET case_status='FILED' WHERE case_status='CLOSED';` → `Illegal status change … CLOSED -> FILED`. Automated: **M01**.

---

## T5 · Judge must belong to the case's court

**Problem it solves:** v1 allowed a Surat case to be assigned to a judge of a different court (and even `court_id = 0`). A CHECK can't look up the judge's court, because that's another table.

```sql
IF NEW.judge_id IS NOT NULL THEN
    SELECT court_id INTO v_judge_court FROM judge WHERE judge_id = NEW.judge_id;   -- look up
    IF v_judge_court IS DISTINCT FROM NEW.court_id THEN                           -- compare (NULL-safe)
        RAISE EXCEPTION 'Judge % sits in court %, but case % belongs to court %', ...
```
Fires on `INSERT OR UPDATE OF judge_id, court_id`. **Test:** **S12**.

---

## T6 · Automatic case history

**Why:** the court needs the full lifecycle of a case; the registry needs "cases closed this month".

**Problem:** relying on the application to insert history rows means history silently goes missing whenever someone forgets, or when a status changes via another trigger (a verdict closing a case).

```sql
CREATE OR REPLACE FUNCTION trg_fn_case_history() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.case_status IS DISTINCT FROM OLD.case_status THEN            -- (1)
        INSERT INTO case_history (case_id, old_status, new_status, changed_by, reason, changed_at)
        VALUES (NEW.case_id,
                CASE WHEN TG_OP = 'UPDATE' THEN OLD.case_status END,                        -- (2)
                NEW.case_status,
                current_app_user(),
                COALESCE(NULLIF(current_setting('app.status_reason', true), ''),            -- (3)
                         CASE WHEN TG_OP = 'INSERT' THEN 'Case registered' ELSE 'Status updated' END),
                COALESCE(NULLIF(current_setting('app.effective_at', true), '')::TIMESTAMPTZ, now())); -- (4)
    END IF;
    RETURN NULL;
END; $$;
```
1. Log the creation and every real status change.
2. No old status on the first row (a CASE with no ELSE returns NULL).
3. **Passing context into a trigger:** procedures call `set_config('app.status_reason', 'Verdict: ACQUITTED', true)` before updating the case, and the trigger reads it. The `true` makes the setting transaction-local. `COALESCE` provides a default when no reason was given.
4. **Business time.** Normally `now()`. A historical import sets `app.effective_at` so a case closed in 2024 is recorded as closed in 2024 (see `docs/01_schema_design.md` §3).

**Test:**
```sql
SELECT * FROM lcms.get_case_timeline(1) WHERE event_type = 'STATUS';
```
Automated: **M02**.

---

## T7 · Prevent deleting real cases

```sql
IF OLD.case_status <> 'FILED'
   OR EXISTS (SELECT 1 FROM hearing WHERE case_id = OLD.case_id)
   OR EXISTS (SELECT 1 FROM payment WHERE case_id = OLD.case_id AND status = 'PAID') THEN
    RAISE EXCEPTION 'Case % cannot be deleted ... Close it instead.', OLD.case_number
        USING ERRCODE = 'restrict_violation';
END IF;
RETURN OLD;   -- for DELETE triggers, returning OLD lets the delete proceed
```
**Why:** only a data-entry mistake (still FILED, nothing attached) may be removed. `ON DELETE CASCADE` on hearings would otherwise wipe court history. **Test:** **X06**.

---

## T8 · Hearing validation

**Business rules enforced:**
1. The case must be open (`FILED` or `IN_PROGRESS`), so no hearings on closed or on-hold cases.
2. The courtroom and judge must belong to the case's court.
3. No hearings on Sunday.
4. Within court hours, 09:00–18:00 IST, and on a single day.
5. Not before the filing date.
6. `hearing_no` is numbered automatically per case (1, 2, 3…).

(Judge and courtroom double-booking are **not** here; the exclusion constraints handle them.)

```sql
DECLARE
    v_case        legal_case%ROWTYPE;                                                    -- (1)
    v_local_start TIMESTAMP := NEW.scheduled_start AT TIME ZONE court_tz();              -- (2)
    ...
BEGIN
    SELECT * INTO v_case FROM legal_case WHERE case_id = NEW.case_id FOR UPDATE;         -- (3)

    IF TG_OP = 'INSERT' AND NEW.hearing_no IS NULL THEN                                  -- (4)
        SELECT COALESCE(MAX(hearing_no), 0) + 1 INTO NEW.hearing_no
        FROM hearing WHERE case_id = NEW.case_id;
    END IF;

    IF TG_OP = 'INSERT'                                                                  -- (5)
       OR (NEW.status = 'SCHEDULED'
           AND (NEW.scheduled_start, NEW.scheduled_end, NEW.courtroom_id, NEW.judge_id, NEW.status)
               IS DISTINCT FROM
               (OLD.scheduled_start, OLD.scheduled_end, OLD.courtroom_id, OLD.judge_id, OLD.status)) THEN

        IF v_case.case_status NOT IN ('FILED','IN_PROGRESS') THEN ... RAISE                -- rule 1
        SELECT court_id INTO v_room_court  FROM courtroom WHERE courtroom_id = NEW.courtroom_id;
        IF v_room_court IS DISTINCT FROM v_case.court_id THEN ... RAISE                   -- rule 2
        IF EXTRACT(ISODOW FROM v_local_start) = 7 THEN ... RAISE                           -- (6) rule 3
        IF v_local_start::TIME < TIME '09:00' OR v_local_end::TIME > TIME '18:00'
           OR v_local_start::DATE <> v_local_end::DATE THEN ... RAISE                      -- rule 4
        IF v_local_start::DATE < v_case.filing_date THEN ... RAISE                         -- rule 5
    END IF;
    RETURN NEW;                                                                          -- (7)
```
1. `%ROWTYPE` declares a variable shaped like a whole row of `legal_case`.
2. Hearings are stored in UTC (`TIMESTAMPTZ`); court hours are local. `AT TIME ZONE 'Asia/Kolkata'` converts to local wall-clock time before comparing with 09:00.
3. **`FOR UPDATE` locks the parent case row.** Two users adding a hearing to the same case at the same moment would both compute `MAX(hearing_no)+1 = 4`, and one would crash on the unique constraint. With the lock, the second waits and then computes 5.
4. Auto-numbering by modifying `NEW`, which only a BEFORE trigger can do. `COALESCE(MAX…, 0)` handles the first hearing.
5. **When to validate:** every INSERT (even historical `COMPLETED` imports must respect court rules), and on UPDATE only when a scheduled hearing is moved. A plain status change (`SCHEDULED → CANCELLED`) skips validation; that's what allows the verdict trigger to cancel hearings of a case it is closing. Row-value comparison `(a,b,c) IS DISTINCT FROM (x,y,z)` checks many columns at once.
6. `ISODOW`: Monday = 1 … Sunday = 7.
7. Return the (possibly modified) row.

**Test:** **S01** (Sunday), **S02** (hours), **S04–S05** (numbering), **V06** (closed case).
```sql
SELECT lcms.schedule_hearing(10, (DATE '2026-09-20' + TIME '19:00') AT TIME ZONE 'Asia/Kolkata');
-- ERROR: Hearing must be within court hours 09:00-18:00 IST
```

---

## T9 · Lawyers cannot be in two hearings at once

**Why:** a lawyer double-booked across two courtrooms leads to an adjournment ("counsel not available", the third most common reason in our own report R13).

**Why a trigger and not an EXCLUDE constraint:** the lawyer isn't a column of `hearing`. They're connected via `represents`, and exclusion constraints can only compare columns within one table.

**The concurrency problem, and the fix:** a naive trigger (SELECT for conflicts → if none, allow INSERT) has a race. Two sessions booking the same lawyer at the same instant both see "no conflict". We serialize with a **transaction-level advisory lock** per lawyer.

```sql
-- helper: first conflicting hearing for a lawyer in [start, end), ignoring one case
CREATE OR REPLACE FUNCTION lawyer_conflict(p_lawyer_id INT, p_start TIMESTAMPTZ, p_end TIMESTAMPTZ,
                                           p_ignore_case INT DEFAULT NULL) RETURNS INT
LANGUAGE sql STABLE AS $$
    SELECT h.hearing_id
    FROM represents r JOIN hearing h ON h.case_id = r.case_id                        -- (1)
    WHERE r.lawyer_id = p_lawyer_id
      AND h.status IN ('SCHEDULED','COMPLETED')
      AND (p_ignore_case IS NULL OR h.case_id <> p_ignore_case)
      AND tstzrange(h.scheduled_start, h.scheduled_end, '[)') && tstzrange(p_start, p_end, '[)')  -- (2)
    LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION trg_fn_hearing_lawyer_overlap() RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_lawyer INT; v_conflict INT;
BEGIN
    IF NEW.scheduled_end <= NEW.scheduled_start OR NEW.status NOT IN ('SCHEDULED','COMPLETED') THEN  -- (3)
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE'
       AND (NEW.scheduled_start, NEW.scheduled_end) IS NOT DISTINCT FROM (OLD.scheduled_start, OLD.scheduled_end)
       AND OLD.status IN ('SCHEDULED','COMPLETED') THEN
        RETURN NEW;                                                                     -- (4)
    END IF;

    FOR v_lawyer IN SELECT lawyer_id FROM represents WHERE case_id = NEW.case_id ORDER BY lawyer_id LOOP  -- (5)
        PERFORM pg_advisory_xact_lock(hashtext('lawyer'), v_lawyer);                   -- (6)
        v_conflict := lawyer_conflict(v_lawyer, NEW.scheduled_start, NEW.scheduled_end, NEW.case_id);
        IF v_conflict IS NOT NULL THEN
            RAISE EXCEPTION 'Lawyer % already has hearing % at that time', v_lawyer, v_conflict
                USING ERRCODE = 'exclusion_violation';                                   -- (7)
        END IF;
    END LOOP;
    RETURN NEW;
END; $$;
```
1. All hearings of all cases this lawyer represents.
2. `&&` = ranges overlap; `'[)'` = half-open, so back-to-back is fine.
3. If end ≤ start, step aside so `chk_hearing_time_order` reports the real problem (building an invalid range here would raise a vaguer "range bound" error; this was found by test C05). Cancelled/adjourned hearings occupy nobody's time.
4. Status-only updates don't need re-checking.
5. **`ORDER BY lawyer_id` prevents deadlocks.** If session A locks lawyer 1 then 2, and session B locks 2 then 1, they could wait for each other forever. Locking in a consistent order makes that impossible.
6. `pg_advisory_xact_lock(key1, key2)` is an application-defined lock, released automatically at COMMIT/ROLLBACK. `hashtext('lawyer')` namespaces the key so it doesn't collide with other advisory locks (e.g. judge assignment). A second session booking the same lawyer **waits here** until the first commits, then sees its hearing.
7. The same SQLSTATE as the exclusion constraints, so `schedule_hearing` handles all three conflict kinds identically.

`trg_represents_lawyer_overlap` applies the same rule from the other direction: adding a lawyer to a case whose upcoming hearings clash with the lawyer's existing diary.

**Test:** **S10** and **S11**.

---

## T10 · First hearing moves the case to IN_PROGRESS

```sql
IF NEW.status IN ('SCHEDULED','COMPLETED','ADJOURNED') THEN
    PERFORM set_config('app.status_reason', 'First hearing listed', true);   -- reason for T6
    UPDATE legal_case SET case_status = 'IN_PROGRESS'
    WHERE case_id = NEW.case_id AND case_status = 'FILED';                   -- only the first time
    PERFORM set_config('app.status_reason', '', true);                       -- clear it
END IF;
```
**Note the trigger chain:** this UPDATE fires T3, T4 (validates FILED→IN_PROGRESS), T6 (writes history) and T1 (audit). Keeping each trigger small and single-purpose makes those chains understandable. **Test:** **S04**.

---

## T11 · Verdict automatically closes the case

**Why:** in v1, recording a verdict and closing the case were two separate manual steps, and they drifted apart (a "Closed" case with no verdict, a verdict on an "In Progress" case).

### `trg_verdict_1_validate` (BEFORE INSERT)
```sql
SELECT * INTO v_case    FROM legal_case WHERE case_id    = NEW.case_id FOR UPDATE;     -- (1)
SELECT * INTO v_hearing FROM hearing    WHERE hearing_id = NEW.hearing_id;

IF v_case.case_status NOT IN ('FILED','IN_PROGRESS','ON_HOLD') THEN RAISE ...          -- (2)
IF v_hearing.status IN ('CANCELLED','ADJOURNED') THEN RAISE ...                        -- (3)
IF v_hearing.scheduled_start > now() THEN RAISE ...                                    -- (4)

NEW.verdict_date := COALESCE(NEW.verdict_date, (v_hearing.scheduled_start AT TIME ZONE court_tz())::DATE);  -- (5)
IF NEW.verdict_date <> (v_hearing.scheduled_start AT TIME ZONE court_tz())::DATE THEN RAISE ...

IF EXISTS (SELECT 1 FROM payment WHERE case_id = NEW.case_id                           -- (6)
           AND payment_type = 'COURT_FEE' AND status IN ('PENDING','FAILED')) THEN RAISE ...
RETURN NEW;
```
1. Lock the case, so nobody schedules a hearing while the verdict is being recorded.
2. Only an open case can receive a verdict.
3. A verdict isn't pronounced at a hearing that didn't take place.
4. …or one that hasn't happened yet (test **V02**).
5. Fill the date from the hearing if not given; reject a mismatch.
6. Business rule: court fees must be paid before judgment (test **V01**).

### `trg_verdict_2_closes_case` (AFTER INSERT)
```sql
UPDATE hearing SET status = 'COMPLETED'
WHERE hearing_id = NEW.hearing_id AND status = 'SCHEDULED';                            -- (1)

UPDATE hearing SET status = 'CANCELLED',
                   outcome_notes = 'Auto-cancelled: verdict pronounced on ' || NEW.verdict_date
WHERE case_id = NEW.case_id AND hearing_id <> NEW.hearing_id AND status = 'SCHEDULED'; -- (2)

PERFORM set_config('app.status_reason', 'Verdict: ' || NEW.verdict_type, true);         -- (3)
UPDATE legal_case
SET    case_status = 'CLOSED', closed_date = NEW.verdict_date, closure_reason = 'VERDICT'
WHERE  case_id = NEW.case_id;                                                            -- (4)
```
1. The hearing where judgment was given is by definition completed.
2. Future dates on the diary are freed, so judges and rooms become available.
3. History will say "Verdict: ACQUITTED".
4. Close the case. All three columns are set together, as `chk_case_closure_consistency` requires.

**Why AFTER for the side effects?** The verdict row must exist (and pass constraints) before we act on it; if any of these updates fails, the whole INSERT is rolled back.

**Test:**
```sql
BEGIN;
SET LOCAL search_path TO lcms;
-- pick a past completed hearing of an open case with paid court fee
SELECT h.hearing_id FROM hearing h JOIN legal_case c USING (case_id)
WHERE c.case_status = 'IN_PROGRESS' AND h.status = 'COMPLETED'
  AND NOT EXISTS (SELECT 1 FROM payment p WHERE p.case_id = c.case_id AND p.status = 'PENDING')
LIMIT 1 \gset
SELECT record_verdict(:hearing_id, 'IN_FAVOUR_OF_PETITIONER');
SELECT case_status, closure_reason FROM legal_case WHERE case_id = (SELECT case_id FROM hearing WHERE hearing_id = :hearing_id);
-- CLOSED | VERDICT
ROLLBACK;
```
Automated: **V01–V06**.

---

## T12 · Appeal rules and case status sync

### `trg_appeal_1_validate` (BEFORE INSERT OR UPDATE)
On **INSERT**:
```sql
c_limitation_days CONSTANT INT := 90;                                                    -- (1)

SELECT * INTO v_case FROM legal_case WHERE case_id = NEW.case_id FOR UPDATE;
IF v_case.case_status <> 'CLOSED' OR v_case.closure_reason NOT IN ('VERDICT','APPEAL_DECIDED') THEN RAISE ...  -- (2)

SELECT a.to_court_id, a.decided_on INTO v_forum, v_decided_on                           -- (3)
FROM appeal a WHERE a.case_id = NEW.case_id AND a.appeal_status IN ('ALLOWED','DISMISSED')
ORDER BY a.decided_on DESC, a.appeal_id DESC LIMIT 1;
IF v_forum IS NULL THEN
    v_forum := v_case.court_id;
    SELECT verdict_date INTO v_decided_on FROM verdict WHERE case_id = NEW.case_id;
END IF;

NEW.from_court_id := COALESCE(NEW.from_court_id, v_forum);                               -- (4)
IF NOT is_higher_court(NEW.from_court_id, NEW.to_court_id) THEN RAISE ...               -- (5)
IF NEW.filed_on < v_decided_on OR NEW.filed_on > v_decided_on + c_limitation_days THEN RAISE ...  -- (6)
IF NEW.filed_by_lawyer_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM represents ...) THEN RAISE ... -- (7)
```
1. Limitation period: an appeal filed too late is time-barred.
2. You can only appeal a **decision**: not a withdrawn or settled case, and not a case already under appeal (which also blocks a second simultaneous appeal).
3. **Which decision is being challenged?** If a High Court appeal was already decided, a new appeal challenges the High Court (a second appeal to the Supreme Court). Otherwise it challenges the original court's verdict.
4. The caller doesn't need to know the from-court; the trigger derives it.
5. Recursive hierarchy check: a Surat District Court case can go to Gujarat HC or the Supreme Court, never to another district court (test **A01**).
6. 90-day window (test **A02**).
7. Only a lawyer on the case may file (test **A03**).

On **UPDATE**, the appeal state machine: `FILED → ADMITTED | DISMISSED | WITHDRAWN`, `ADMITTED → ALLOWED | DISMISSED | WITHDRAWN`; `decided_on` is auto-filled for final statuses.

### `trg_appeal_2_sync_case` (AFTER INSERT OR UPDATE OF appeal_status)
```sql
IF TG_OP = 'INSERT' THEN
    UPDATE legal_case SET case_status = 'UNDER_APPEAL' WHERE case_id = NEW.case_id;          -- (1)
ELSIF NEW.appeal_status IN ('ALLOWED','DISMISSED','WITHDRAWN')
      AND OLD.appeal_status NOT IN ('ALLOWED','DISMISSED','WITHDRAWN') THEN
    UPDATE legal_case
    SET case_status = 'CLOSED',
        closed_date = GREATEST(closed_date, NEW.decided_on),                                  -- (2)
        closure_reason = CASE WHEN NEW.appeal_status = 'WITHDRAWN' THEN closure_reason
                              ELSE 'APPEAL_DECIDED' END                                        -- (3)
    WHERE case_id = NEW.case_id;
END IF;
```
1. **Appeal automatically changes the case status.**
2. The case's final closure moves to the appeal decision date.
3. A withdrawn appeal leaves the original verdict as the final decision.

**Test:** **A04–A08**.
```sql
SELECT case_number, case_status FROM lcms.legal_case WHERE case_status = 'UNDER_APPEAL';
```

---

## T13 · Document rules

```sql
IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'Documents are legal records and cannot be deleted. Use UPDATE ... SET is_deleted = true';
END IF;
SELECT case_status INTO v_status FROM legal_case WHERE case_id = NEW.case_id;
IF v_status IN ('CLOSED','UNDER_APPEAL')
   AND NEW.doc_type NOT IN ('Judgment Copy','Court Order','Appeal Memo') THEN
    RAISE EXCEPTION 'Case is %; only Judgment Copy, Court Order or Appeal Memo can be uploaded (got %)', ...
```
**Why:** after judgment, new "evidence" can't be added to the record, but the certified judgment copy and appeal memo must be. **Test:** **D01–D03**.

---

## T14 · Payment state machine

```sql
IF TG_OP = 'UPDATE' THEN
    IF (NEW.amount, NEW.case_id, NEW.payment_type) IS DISTINCT FROM (OLD.amount, OLD.case_id, OLD.payment_type)
       AND OLD.status <> 'PENDING' THEN RAISE ...          -- a settled invoice's amount is frozen
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
           (OLD.status = 'PENDING' AND NEW.status IN ('PAID','FAILED'))
        OR (OLD.status = 'FAILED'  AND NEW.status = 'PENDING')
        OR (OLD.status = 'PAID'    AND NEW.status = 'REFUNDED')) THEN RAISE ...
END IF;
IF NEW.status = 'PAID' AND NEW.paid_at IS NULL THEN NEW.paid_at := now(); END IF;
```
**Why:** prevents "un-paying" a receipt (`PAID → PENDING`) or editing the amount after payment, both classic fraud patterns. **Test:** **X05**.

---

## Common interview questions about these triggers

**"Aren't triggers bad practice?"**
Hidden, cascading logic is bad practice. Here each trigger does one thing, is named by table and order, is documented, and is covered by an automated test. Rules that must hold no matter who writes the data belong in the database.

**"What's the performance cost?"**
Row-level triggers add per-row work. The whole 90-case seed with ~700 hearings, which fires every trigger, loads in about 5 seconds. For bulk loads (the 1M-row performance lab) user triggers are disabled with `ALTER TABLE … DISABLE TRIGGER USER` while constraints stay active.

**"What happens if a trigger fails halfway?"**
Nothing is half-done. The trigger runs in the statement's transaction, so the original statement and every change the trigger chain made are rolled back together.

**"Trigger vs constraint for double booking?"**
Constraint where possible (judge, courtroom); trigger plus advisory lock where the data model requires it (lawyer). See `docs/05_transactions.md` for the race-condition demonstration.
