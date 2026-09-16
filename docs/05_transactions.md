# 05 · Transactions & Concurrency

**Files:** `sql/06_transactions.sql` (single-session demos), `tests/concurrency_demo.sh` (real two-session race) · **Session 5**

## ACID, mapped to this project

| Property | Meaning | Where you can see it here |
|---|---|---|
| **Atomicity** | all statements of a transaction succeed, or none do | `transfer_case`: the case's judge change is undone if moving its hearings fails (Demo 1, tests T01–T02). `adjourn_hearing`: a hearing is never left adjourned with no new date (T03–T04). |
| **Consistency** | every transaction takes the database from one valid state to another | ~50 constraints and 14 triggers reject any change that breaks a rule, e.g. `chk_case_closure_consistency`. |
| **Isolation** | concurrent transactions don't see each other's half-done work | Exclusion constraints, `FOR UPDATE` row locks, advisory locks (below). `REPEATABLE READ` for consistent reports (Demo 5). |
| **Durability** | once `COMMIT` returns, the data survives a crash | PostgreSQL's write-ahead log (WAL). Nothing to code, but know the term. |

## Transaction syntax

```sql
BEGIN;                         -- or BEGIN ISOLATION LEVEL REPEATABLE READ;
  ... statements ...
  SAVEPOINT sp1;               -- a point you can go back to
  ... statements ...
  ROLLBACK TO SAVEPOINT sp1;   -- undo only the work after sp1
COMMIT;                        -- or ROLLBACK; to undo everything
```

In `psql`, each statement outside `BEGIN … COMMIT` is its own transaction (autocommit). A function or procedure call is always atomic as a single statement.

---

## Demo 1: Atomicity with `transfer_case`

`sql/06_transactions.sql` picks a running case with a future hearing, makes the other judge of that court busy at exactly that time, then calls `transfer_case`.

```
 case_number     | judge_before
 CIV/2026/000015 |         1113

NOTICE:  transfer_case failed as expected: Transfer of CIV/2026/000015 aborted:
         judge 1114 is busy at one of its hearing times

 case_number     | judge_after | unchanged
 CIV/2026/000015 |        1113 | t
```
Step 1 (`UPDATE legal_case SET judge_id = …`) **had succeeded**. Step 2 failed on the exclusion constraint, and the error rolled back step 1 as well. Without a transaction you'd have a case assigned to judge 1114 whose hearings still show judge 1113.

---

## Demo 2: `SAVEPOINT`

```sql
BEGIN;
SAVEPOINT before_priority_change;
UPDATE legal_case SET priority = 'URGENT' WHERE case_type = 'Family' AND case_status = 'IN_PROGRESS';
-- urgent_family_cases: 5   (oops, wrong filter)
ROLLBACK TO SAVEPOINT before_priority_change;
-- urgent_family_cases_after_rollback_to_savepoint: 3
UPDATE legal_case SET priority = 'HIGH' WHERE case_id = ...;   -- this work continues normally
COMMIT;
```
**Use case:** a long data-correction script where one step turns out wrong, and you don't want to redo everything before it.

---

## Demo 3: Implicit savepoints in PL/pgSQL (bulk work that skips failures)

A `BEGIN … EXCEPTION … END` block inside PL/pgSQL **is** a savepoint: if the block fails, only its own changes are undone.

```sql
FOR v_case IN SELECT case_id, case_number FROM legal_case WHERE court_id = 7 AND case_status = 'IN_PROGRESS' LOOP
    BEGIN
        PERFORM schedule_hearing(v_case.case_id, v_slot);
        v_ok := v_ok + 1;
    EXCEPTION WHEN OTHERS THEN
        v_fail := v_fail + 1;
        RAISE NOTICE 'skipped %: %', v_case.case_number, left(SQLERRM, 80);
    END;
END LOOP;
```
Output: `Booked 2 hearings, skipped 5 conflicts (a court has 2 judges and 2 rooms)`.

The same mechanism powers the automated test suite: each `expect_error` runs a failing statement inside an exception block, and the failure leaves no trace.

> Savepoints aren't free. Each one allocates a subtransaction; thousands inside one transaction slow things down. Fine for dozens of bookings, not for millions of rows.

---

## Demo 4: `FOR UPDATE SKIP LOCKED`, a safe work queue

```sql
SELECT p.payment_id, c.case_number, p.amount, p.due_date
FROM payment p JOIN legal_case c USING (case_id)
WHERE p.status = 'PENDING'
ORDER BY p.due_date
LIMIT 5
FOR UPDATE OF p SKIP LOCKED;
```
Several reminder workers run this at the same time. Each locks up to 5 invoices; `SKIP LOCKED` makes the others skip rows already taken instead of waiting. No invoice gets two reminders, and no worker blocks. This is the standard way to build a job queue on PostgreSQL.

`FOR UPDATE OF p` locks only `payment` rows, not the joined `legal_case` rows.

---

## Demo 5: Isolation levels

| Level | Each statement sees… | Anomalies still possible | Use here |
|---|---|---|---|
| READ COMMITTED (default) | data committed before **that statement** began | non-repeatable reads, phantoms | normal operations |
| REPEATABLE READ | the snapshot from the **first statement** of the transaction | serialization failures (must retry) | month-end report where several queries must agree |
| SERIALIZABLE | as if transactions ran one at a time | serialization failures (must retry) | alternative to explicit locks for complex invariants |

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT COUNT(*) AS open_cases    FROM legal_case WHERE case_status IN ('FILED','IN_PROGRESS','ON_HOLD');
SELECT COUNT(*) AS open_hearings FROM hearing    WHERE status = 'SCHEDULED';
COMMIT;
```
Both numbers come from the same snapshot, even if other sessions commit new cases between the two queries.

### Try it with two terminals
| Terminal A | Terminal B |
|---|---|
| `BEGIN ISOLATION LEVEL REPEATABLE READ;` | |
| `SELECT COUNT(*) FROM lcms.legal_case;` → 90 | |
| | `SELECT * FROM lcms.register_case('Test','Civil',1301,'X',7,1206);` (autocommits) |
| `SELECT COUNT(*) FROM lcms.legal_case;` → **still 90** | |
| `COMMIT;` then `SELECT COUNT(*) …` → 91 | |

Repeat with plain `BEGIN;` (READ COMMITTED): the second count shows 91 immediately.

---

## Demo 6: Audit rows belong to the transaction

```sql
BEGIN;
SELECT set_config('app.current_user_id', '1002', true);
UPDATE legal_case SET priority = 'URGENT' WHERE case_id = ...;
SELECT ..., app_user_id, txid = txid_current() AS same_transaction FROM audit_log ORDER BY audit_id DESC LIMIT 1;
--  U | {priority,updated_at} | LOW | URGENT | 1002 | t
ROLLBACK;   -- the audit row is rolled back too
```
The trigger's audit row is part of the same transaction: a change that didn't happen leaves no audit record, and a change that did happen can't lose its audit record. `txid` lets you group everything one transaction changed.

---

## The race condition, demonstrated for real

Run: `bash tests/concurrency_demo.sh`

### Part 1: exclusion constraint (the design used for judges and courtrooms)
```
A: inserted, NOT committed yet - holding for 3 seconds
B: inserting same judge, same time, different room... (will wait for A)
A: committed
ERROR:  conflicting key value violates exclusion constraint "excl_judge_no_double_booking"
```
Measured timestamps: B started its INSERT at `18:03:43.770`, **waited** while A's row was uncommitted, and failed at `18:03:45.778`, right after A committed at `18:03:45.776`. If A had rolled back, B would have succeeded.

### Part 2: naive "check, then insert" (what a trigger or application check does)
```
A: conflicts found = 0
B: conflicts found = 0
Bookings for judge 1 in the same slot: 2
```
Both sessions checked before either inserted, both saw a free slot, and the judge is now double-booked. **This is why the project uses exclusion constraints wherever the rule fits in one table.**

### How the lawyer rule avoids the same race
Lawyer conflicts need a join through `represents`, so they can't be an exclusion constraint. The trigger therefore takes `pg_advisory_xact_lock(hashtext('lawyer'), lawyer_id)` before checking. A second session booking the same lawyer blocks on that lock until the first commits, then its check sees the first booking. Locks are taken in `lawyer_id` order to rule out deadlocks.

---

## Locking toolbox used in this project

| Tool | Where | Protects against |
|---|---|---|
| Exclusion constraint | `hearing` (judge, courtroom) | double booking under any concurrency |
| `SELECT … FOR UPDATE` | hearing trigger (locks the case), `close_case`, `transfer_case`, `record_payment`, `adjourn_hearing` | two sessions changing the same case/payment based on stale reads |
| `FOR UPDATE SKIP LOCKED` | payment work queue (Demo 4) | two workers taking the same job |
| `pg_advisory_xact_lock` | lawyer overlap trigger, judge auto-assignment in `register_case` | races on rules that no single row or constraint represents |
| Consistent lock order | lawyer loop `ORDER BY lawyer_id` | deadlocks |
| `COMMIT` inside a procedure | `refresh_analytics()` | holding locks longer than needed in batch jobs |

## Deadlocks in one paragraph
Session 1 locks row X and wants Y; session 2 locks Y and wants X. Neither can proceed. PostgreSQL detects this after `deadlock_timeout` (1 s) and aborts one with `ERROR: deadlock detected`. Prevention: always acquire locks in the same order, keep transactions short, and let the application retry on `40P01` (deadlock) and `40001` (serialization failure).
