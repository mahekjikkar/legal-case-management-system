# 02 · Constraints

**File:** `sql/02_constraints.sql` · **Session 2**

## Why constraints first?

A constraint is a rule the database guarantees for **every** write: from the application, a psql session, a data import, or a bug. Application checks can be bypassed; constraints can't.

**Order of preference used in this project:**
1. **Constraint** (CHECK, UNIQUE, FK, EXCLUDE): declarative, always enforced, zero code.
2. **Trigger**: only when the rule needs other rows or tables.
3. **Procedure**: for multi-step workflows.

Every constraint is **named** (`chk_…`, `uq_…`, `fk_…`, `excl_…`), so the error message tells you which business rule failed:

```
ERROR: new row for relation "legal_case" violates check constraint "chk_case_closure_consistency"
```

---

## 1. Data-format constraints

| Constraint | Table | Rule | Error it prevents |
|---|---|---|---|
| `chk_lawyer_phone`, `chk_petitioner_phone` | lawyer, petitioner_phone | `~ '^[6-9][0-9]{9}$'` | "12345", "+91 98…" in a 10-digit column |
| `chk_*_email` | judge, lawyer, petitioner_email | email regex | "abc", "a@b" |
| `chk_petitioner_email_lower` | petitioner_email | `email = lower(email)` | `A@x.com` and `a@x.com` both stored as different emails |
| `chk_petitioner_pincode` | petitioner | `^[1-9][0-9]{5}$` | 5-digit or zero-leading PIN codes |
| `chk_lawyer_experience` | lawyer | `BETWEEN 0 AND 70` | negative or absurd experience |
| `chk_user_name_not_blank`, `chk_case_title_not_blank` | | `btrim(x) <> ''` | `NOT NULL` alone allows `'   '` |

## 2. Domain (allowed values) constraints

`chk_case_type`, `chk_case_status`, `chk_case_priority`, `chk_hearing_status`, `chk_verdict_type`, `chk_appeal_status`, `chk_document_type`, `chk_payment_type`, `chk_payment_method`, `chk_court_type`, `chk_lawyer_specialisation`.

**Why CHECK instead of a lookup table or ENUM?**
- Short, stable lists → `CHECK (x IN (...))` is simplest and visible in the table definition.
- A PostgreSQL `ENUM` is hard to change (values can't be removed easily).
- A lookup table is better when the list changes often or has attributes. That's why `case_status_transition` **is** a table.

## 3. Cross-column consistency: the most valuable CHECKs

### `chk_case_closure_consistency` (legal_case)
```sql
CHECK (
  (case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) = (closed_date IS NULL)
  AND (closed_date IS NULL) = (closure_reason IS NULL))
```
Comparing two booleans with `=` means "both true or both false":
- open case ⇔ no closed date
- closed date present ⇔ closure reason present

**Prevents:** a `CLOSED` case with no date, an open case with a closed date, a closed date with no reason. A "half-closed" row is impossible.

### `chk_payment_paid_at` and `chk_payment_paid_proof` (payment)
- `PAID`/`REFUNDED` ⇔ `paid_at IS NOT NULL`
- `PAID`/`REFUNDED` ⇒ `payment_method` and `transaction_ref` present

**Prevents:** money marked received with no timestamp or no proof.

### `chk_payment_lawyer_fee`
`(payment_type = 'LAWYER_FEE') = (lawyer_id IS NOT NULL)`: a lawyer fee needs a lawyer; a court fee must not name one.

### `chk_appeal_decision_consistency`
Final appeal statuses (`ALLOWED`, `DISMISSED`, `WITHDRAWN`) ⇔ `decided_on` present.

### `chk_court_parent_required`
`(court_type = 'Supreme Court') = (parent_court_id IS NULL)`: only the Supreme Court is at the top of the tree.

### Date sanity
- `chk_case_closed_after_filed`: `closed_date >= filing_date`
- `chk_hearing_time_order`: `scheduled_end > scheduled_start`
- `chk_hearing_max_length`: at most 8 hours
- `chk_case_filing_date`: between 1950 and `CURRENT_DATE`
- `chk_appeal_dates_not_future`

> **Interview nuance:** CHECK constraints are supposed to be immutable, and `CURRENT_DATE` isn't. It's acceptable here because `filing_date <= CURRENT_DATE` can only go from false to true as time passes, never the other way, so a row that passed once can never later "fail" during a dump/restore.

---

## 4. UNIQUE constraints

| Constraint | Why |
|---|---|
| `uq_case_number` | two cases can't share a court number |
| `uq_lawyer_bar_council_no`, `uq_lawyer_email`, `uq_judge_email` | real-world identifiers |
| `uq_courtroom_per_court (court_id, room_no)` | "CR-1" exists in every court, but only once per court |
| `uq_hearing_no_per_case (case_id, hearing_no)` | hearing #3 of case 17 is unique |
| `uq_verdict_per_case (case_id)` | one final verdict per case |
| `uq_payment_transaction_ref` | a bank reference can't be recorded twice (double-entry of the same payment) |

### Partial UNIQUE indexes (a UNIQUE constraint with a WHERE)
```sql
CREATE UNIQUE INDEX uq_one_open_appeal_per_case
    ON appeal (case_id) WHERE appeal_status IN ('FILED','ADMITTED');
```
A plain `UNIQUE(case_id)` would block a legitimate second appeal (High Court → Supreme Court) after the first is decided. The partial index allows **at most one open** appeal per case, any number of decided ones.

`uq_document_active_path`: same idea, so a soft-deleted document's path can be reused.

---

## 5. Foreign keys that encode business rules

### `fk_verdict_hearing_same_case`
```sql
FOREIGN KEY (hearing_id, case_id) REFERENCES hearing (hearing_id, case_id)
```
A plain FK on `hearing_id` only proves the hearing exists. The composite FK proves it exists **and belongs to the same case**. This needed `uq_hearing_id_case UNIQUE (hearing_id, case_id)` on hearing, since an FK must point at a unique key.

### `fk_payment_lawyer_on_case`
```sql
FOREIGN KEY (case_id, lawyer_id) REFERENCES represents (case_id, lawyer_id)
```
You can only pay a lawyer who represents that case. With the default `MATCH SIMPLE`, if `lawyer_id` is NULL (a court fee) the FK is skipped, which is exactly what we want.

---

## 6. EXCLUSION constraints: double-booking made impossible

```sql
ALTER TABLE hearing ADD CONSTRAINT excl_judge_no_double_booking
EXCLUDE USING gist (
    judge_id WITH =,
    tstzrange(scheduled_start, scheduled_end, '[)') WITH &&
) WHERE (status IN ('SCHEDULED','COMPLETED'));
```

**Read it as:** *no two rows may have an equal `judge_id` AND overlapping (`&&`) time ranges, considering only active hearings.*

- `tstzrange(start, end, '[)')` is a **half-open** range: includes the start, excludes the end. So 10:00–11:00 and 11:00–12:00 **don't** overlap, and back-to-back hearings are allowed.
- `USING gist`: range overlap needs a GiST index. `btree_gist` (enabled in file 01) lets GiST also handle `=` on an integer.
- `WHERE (...)`: cancelled/adjourned hearings free the slot.
- The same constraint exists for `courtroom_id`.

**Why not a trigger?** A trigger does `SELECT … overlapping?` and then `INSERT`. Two sessions can both run the SELECT before either inserts, both see "free", and both insert. That's a **race condition**. The exclusion constraint is checked inside the index insertion, so the second session always fails. See `docs/05_transactions.md` for a two-terminal demonstration.

**Why lawyers use a trigger instead:** a lawyer isn't a column of `hearing`; they're linked through `represents`, and an exclusion constraint can only compare columns of one table. The lawyer trigger compensates with an advisory lock (see `docs/03_triggers.md`).

---

## 7. How to test

All constraints are exercised by `tests/test_business_rules.sql` (tests C01–C06, S07, S09). Manually:

```sql
SET search_path TO lcms;
UPDATE lawyer SET phone_no = '12345' WHERE lawyer_id = 1201;
-- ERROR: ... violates check constraint "chk_lawyer_phone"

UPDATE legal_case SET case_status = 'CLOSED' WHERE case_status = 'IN_PROGRESS';
-- ERROR: ... violates check constraint "chk_case_closure_consistency"
```
