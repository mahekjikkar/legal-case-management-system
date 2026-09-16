# Interview Guide

How to talk about this project, and answers to the questions it will trigger.

## The 60-second pitch
> "It started as a second-year DBMS project, a normalized schema for a legal case management system. When I revisited it, the scripts didn't even run on PostgreSQL: reserved-word table names, a hearing key that couldn't hold the sample data. I fixed that, then turned it into something a court registry could actually use.
>
> The core is business rules enforced inside the database. A verdict automatically closes its case and cancels remaining hearings. An appeal moves the case to 'under appeal' and is checked against the court hierarchy with a recursive query and a 90-day limitation period. Judges and courtrooms can't be double-booked because I used PostgreSQL exclusion constraints on time ranges, and I demonstrated with two concurrent sessions that a normal check-then-insert approach does allow double booking.
>
> On top of that there are stored procedures for workflows like registering a case or transferring it between judges atomically, an audit trail, views and materialized views for dashboards, twenty analytical reports, and a performance lab on a million hearings where indexing took typical queries from around 60–160 ms to under a millisecond. Everything is backed by an automated SQL test suite."

## Numbers worth remembering (keep it to one or two in a spoken answer)
- 51 automated tests, all passing
- 1M-hearing performance lab: cause-list query 98 ms → 0.06 ms; audit query 164 ms → 1.3 ms with an index 1,300× smaller than a B-tree (BRIN)
- A seed load went from 285 s to 5 s after finding that JIT compilation was the bottleneck
- Inserting with 4 extra indexes was ~18× slower, which is why indexes are chosen per query pattern

---

## Likely questions and strong answers

**Why put business logic in the database instead of the backend?**
Rules like "no double booking" and "verdict closes the case" must hold regardless of which application, script or person writes the data. The database is the only layer every write passes through. Constraints and triggers also run inside the same transaction, so there's no half-applied rule. The trade-off is testability, which I addressed with an automated SQL test suite.

**Constraint vs trigger: how did you decide?**
Constraint whenever the rule involves only the row, or can be expressed as an exclusion on one table. It's declarative, faster, and race-free. Trigger only when the rule needs other tables (judge must sit in the case's court, lawyer overlap through `represents`). Procedure when it's a multi-step workflow.

**How do you prevent double booking under concurrency?**
Exclusion constraint: `EXCLUDE USING gist (judge_id WITH =, tstzrange(start, end, '[)') WITH &&)`. The check happens during index insertion, so a second concurrent insert waits for the first transaction and then fails. I tested this with two sessions. For lawyers, which link through a junction table, I used a trigger with a transaction-level advisory lock per lawyer, acquired in id order to avoid deadlocks.

**What's a race condition in check-then-insert?**
Two transactions both run the SELECT before either INSERT commits, both see no conflict, both insert. My demo script shows exactly two bookings for the same slot.

**Explain the half-open range `[)`.**
Includes the start, excludes the end. 10:00–11:00 and 11:00–12:00 don't overlap, so back-to-back hearings are allowed. Using a closed range would wrongly reject them.

**What does `FOR UPDATE` do, and where did you use it?**
Locks the selected rows until commit, so other transactions that want to modify or lock them wait. Used when auto-numbering hearings per case (otherwise two sessions compute the same next number), when recording a payment (prevents double payment), and in `close_case`/`transfer_case`.

**What happens if a trigger fails halfway?**
The whole statement, and everything done by the trigger chain, rolls back. It's one transaction.

**Walk me through `transfer_case`.**
Lock the case, validate, update the case's judge (a trigger checks the new judge is in the same court), then move future hearings (the exclusion constraint checks the new judge's diary). If step two fails, I re-raise, and the whole call rolls back including step one. A test proves the judge is unchanged after a failed transfer.

**Why did you remove `next_hearing_date`?**
It duplicated information in the hearing table, which is an update anomaly waiting to happen. It's now derived in a view.

**View vs materialized view?**
A view is a stored query, always current. A materialized view stores results and must be refreshed. I use views for operational screens like today's hearings, and materialized views for expensive trends like backlog at every month-end, refreshed concurrently (which needs a unique index) by a procedure that commits after each refresh.

**How do you find and fix a slow query?**
`EXPLAIN (ANALYZE, BUFFERS)`: look for sequential scans with many rows removed by filter, estimate vs actual row mismatches, and sorts feeding a LIMIT. Then first try rewriting (sargable predicates, EXISTS), then statistics, then an index matched to the access path. Measure again.

**What's a sargable predicate?**
One an index can seek on. `EXTRACT(YEAR FROM filing_date) = 2025` isn't; `filing_date >= '2025-01-01' AND filing_date < '2026-01-01'` is. In my lab the same question went from 63 ms to 0.4 ms with the same index, only by rewriting.

**Composite index column order?**
Equality columns first, then range or sort columns. The represents primary key `(case_id, lawyer_id)` couldn't serve "cases of a lawyer", so I added `(lawyer_id, case_id)`.

**When would you not add an index?**
When the query is rare, the table is small, a constraint already created a usable index (my Q4 case), or the table is write-heavy. I measured inserts being ~18× slower with four secondary indexes.

**What's a partial index? BRIN?**
Partial indexes only index rows matching a WHERE, e.g. only SCHEDULED hearings: 192 kB vs 30 MB. BRIN stores min/max per block range, ideal for append-only time-ordered data like an audit log: 24 kB vs 32 MB for a B-tree.

**Tell me about a bug you found.**
Pick one:
1. A trigger helper built a time range from a row before the CHECK constraint validated it, so a bad row produced a vague "range lower bound" error instead of my named constraint. Found by an automated test.
2. Functions called each other without schema qualification, so they failed for connections with a default `search_path`. Found by the concurrency test. Fixed by pinning `search_path` on every function, which also closes a known security hole.
3. The backlog report showed everything closing this month because history timestamps recorded load time, not the legal event time. Fixed by separating business time from system time.

**What would you do next with more time?**
- Row-level security so lawyers only see their own cases
- Table partitioning of `hearing` and `audit_log` by year
- `pg_cron` for scheduled refreshes
- `pg_stat_statements` monitoring
- Retry logic for serialization failures in a real application layer

**Is it normalized?**
Yes, BCNF for the operational tables. The audit log stores JSONB snapshots, deliberately denormalized because it must preserve what a row looked like at that moment.
