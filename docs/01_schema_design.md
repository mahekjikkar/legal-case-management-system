# 01 · Schema Design

**File:** `sql/01_schema.sql` · **Session 1**

This document explains what changed from the original course project (v1), **why** each change was made, and the three new tables.

---

## 1. Problems found in the v1 scripts

Before adding features, the original scripts were run against PostgreSQL 16. They did not run. Fixing these is itself a good interview story: *"The first thing I did was test my own old project, and it didn't execute."*

| # | v1 problem | Why it's a problem | v2 fix |
|---|------------|--------------------|--------|
| 1 | Tables named `user` and `case` | Both are reserved words in PostgreSQL → `CREATE TABLE` fails | Renamed to `app_user` and `legal_case` |
| 2 | DDL and INSERT scripts disagree (`myuser`, `case_`, `state_`, `role_`, `place` vs `location`) | Scripts were edited separately and never run together | One consistent naming scheme; everything runs end to end via `run_all.sql` |
| 3 | `hearing.hearing_no` was the only primary key, but the data reuses hearing 1, 2, 3 for every case | Duplicate-key error on the second case | Surrogate `hearing_id` + `UNIQUE (case_id, hearing_no)` |
| 4 | `verdict` had a foreign key to `hearing(case_id, hearing_no)`, which wasn't a key | FK creation fails | Composite FK `(hearing_id, case_id) → hearing(hearing_id, case_id)` |
| 5 | Judges inserted with `court_id = 0` and no FK to `court` | Judge assigned to a court that doesn't exist | `judge.court_id NOT NULL REFERENCES court` |
| 6 | Lawyer/Judge/Petitioner reuse `user_id` but nothing enforces it | "Lawyer 99" could exist with no user 99 | Subtype PK is also an FK to `app_user` (enforced IS-A) |
| 7 | Verdict table used for hearing outcomes ("Requested more time", "Court rescheduled") with several "verdicts" per case | A verdict is final; mixing it with adjournments breaks every report | Hearing outcomes → `hearing.status` + `outcome_notes`; `verdict` is one final judgment per case |
| 8 | Hearings had only a date | Impossible to detect clashes ("judge already busy at 11:00") | `scheduled_start`, `scheduled_end`, `courtroom_id`, `judge_id` |

---

## 2. Changes to existing tables (and the reasoning)

### `legal_case` (was `case`)
- **Removed `next_hearing_date`.** The next hearing already exists as a row in `hearing`. Storing it again means two sources of truth: reschedule a hearing and forget to update the case, and the database now contradicts itself (an *update anomaly*). It is now **derived** in `v_active_cases`. This is a normalization argument: a column whose value is determined by other rows doesn't belong in this table.
- **Added `case_number`** (`CRL/2026/000123`): the human identifier printed on court papers. `case_id` stays the internal key.
- **Added `title`, `respondent_name`, `priority`**: real case files need them; `priority` drives urgent listing.
- **Added `closed_date` + `closure_reason`**: a case can end by verdict, withdrawal, settlement, or dismissal in default. Without the reason, "closed" is ambiguous and an appeal on a withdrawn case can't be rejected.
- **Added `created_at` / `updated_at`**: standard operational metadata.

### `verdict`
- **Removed `court_id`.** The court is already determined by `case_id → legal_case.court_id`. Keeping it is a transitive dependency, so a verdict could claim a different court than its own case.
- **Linked to the hearing** where it was pronounced, via a composite FK that also guarantees the hearing belongs to the same case.

### `represents`
- `role` (Proposition/Opposition) → `side` (`PETITIONER` / `RESPONDENT`) with a CHECK constraint.
- The existing PK `(case_id, lawyer_id)` already prevents one lawyer appearing for **both** sides of the same case, a real conflict-of-interest rule you get for free.

### `court`
- **Added `parent_court_id`** (self-referencing FK) to model the appellate hierarchy *District Court → High Court → Supreme Court*. Appeal validation walks this with a recursive query instead of hard-coding court names.

### New supporting table: `courtroom`
A court has several rooms. Without this table, "courtroom already occupied" can't be expressed.

### New lookup table: `case_status_transition`
Nine rows describing which status changes are legal (e.g. `CLOSED → UNDER_APPEAL` is fine, `CLOSED → FILED` is not). Keeping the state machine as **data** means adding a new rule is an `INSERT`, not a code change.

---

## 3. The three new tables

### `payment`
Court fees, lawyer fees and fines. A legal organisation's first questions are often financial ("what's outstanding on this matter?"), and v1 had no money at all.
- `NUMERIC(12,2)`, never `FLOAT`: floats can't represent 0.10 exactly.
- `status`: `PENDING → PAID | FAILED`, `FAILED → PENDING` (retry), `PAID → REFUNDED`.
- Composite FK `(case_id, lawyer_id) → represents`, so you can only pay a lawyer who is on that case.

### `case_history`
One row per status change, written by a trigger, never by application code. It answers "when did this case close and why?", and it is **append-only**.
- `changed_at` is **business time**: when the event legally happened. A data migration can back-date it through the `app.effective_at` session setting.

### `audit_log`
A generic record of every INSERT/UPDATE/DELETE on important tables: old row, new row (as `JSONB`), changed columns, the app user, the database user and the transaction id.
- `changed_at` is **system time**: when the database row was written.
- **Why both?** If a 2024 case file is migrated in 2026, `case_history` says *closed 2024-05-16* while `audit_log` says *written 2026-09-15*. Both facts are true and both matter, for different audiences (court vs. compliance).

---

## 4. Entity-relationship diagram

```mermaid
erDiagram
    APP_USER ||--o| ADMIN : "is a"
    APP_USER ||--o| LAWYER : "is a"
    APP_USER ||--o| JUDGE : "is a"
    APP_USER ||--o| PETITIONER : "is a"
    ADMIN ||--o{ MANAGES : ""
    APP_USER ||--o{ MANAGES : ""
    PETITIONER ||--o{ PETITIONER_EMAIL : has
    PETITIONER ||--o{ PETITIONER_PHONE : has
    COURT ||--o{ COURT : "parent of"
    COURT ||--o{ COURTROOM : has
    COURT ||--o{ JUDGE : "sits in"
    COURT ||--o{ LEGAL_CASE : hears
    PETITIONER ||--o{ LEGAL_CASE : files
    JUDGE ||--o{ LEGAL_CASE : "assigned to"
    LEGAL_CASE ||--o{ REPRESENTS : ""
    LAWYER ||--o{ REPRESENTS : ""
    LEGAL_CASE ||--o{ HEARING : has
    COURTROOM ||--o{ HEARING : "held in"
    JUDGE ||--o{ HEARING : presides
    HEARING ||--o| VERDICT : "pronounced at"
    LEGAL_CASE ||--o| VERDICT : ""
    LEGAL_CASE ||--o{ APPEAL : ""
    LEGAL_CASE ||--o{ DOCUMENT : ""
    LEGAL_CASE ||--o{ PAYMENT : ""
    REPRESENTS ||--o{ PAYMENT : "lawyer fee"
    LEGAL_CASE ||--o{ CASE_HISTORY : ""
```

(`AUDIT_LOG` has no foreign keys on purpose: it must keep history even for rows that no longer exist.)

---

## 5. Is it still in BCNF?

Yes. Every new table's non-key attributes depend on the whole key and nothing but the key:
- `payment`: all columns depend on `payment_id`.
- `case_history`: all columns depend on `history_id`.
- The removed columns (`next_hearing_date`, `verdict.court_id`) were exactly the ones that introduced redundancy.

`audit_log.old_data/new_data` are JSONB snapshots, deliberately denormalized. An audit record must preserve what the row looked like *at that moment*, even if the schema later changes.

## 6. Design decisions worth mentioning in an interview

- **Own schema (`lcms`)**: the whole project resets with one `DROP SCHEMA lcms CASCADE`.
- **Identity columns** (`GENERATED ... AS IDENTITY`), the SQL-standard replacement for `SERIAL`. `app_user` uses `GENERATED ALWAYS`, so the application can't accidentally choose ids; seed data uses `OVERRIDING SYSTEM VALUE` explicitly.
- **`TIMESTAMPTZ` for hearings**: stored in UTC, displayed in `Asia/Kolkata`. Court-hour rules convert explicitly with `AT TIME ZONE`.
- **Soft delete for documents** (`is_deleted`): legal records are never physically erased.
