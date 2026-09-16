# 09 · Indexing & Query Optimization

**Files:** `sql/10_indexes.sql` (Session 9), `sql/11_performance_lab.sql` + `sql/perf_queries.sql` (Session 10)
**Raw output of the run documented here:** `docs/performance_lab_output.txt`

---

## 1. How to read `EXPLAIN ANALYZE`

```sql
EXPLAIN (ANALYZE, BUFFERS) SELECT ...;
```
- `EXPLAIN` alone shows the **planned** strategy with estimated costs; nothing runs.
- `ANALYZE` **runs** the query and adds real times and row counts. (Wrap data-changing statements in `BEGIN … ROLLBACK`.)
- `BUFFERS` shows pages read from cache (`hit`) and from disk (`read`), often a better measure than time.

Example (Q2 before indexing):
```
Limit (actual time=56.846..59.876 rows=50 loops=1)
  ->  Gather Merge (actual time=56.844..59.869 rows=50 loops=1)
        Workers Launched: 2
        ->  Sort (actual time=25.901..25.905 rows=46 loops=3)
              Sort Key: filing_date
              ->  Parallel Seq Scan on legal_case (actual time=0.052..25.694 rows=533 loops=3)
                    Filter: ((court_id = 23) AND (case_status = ANY ('{FILED,IN_PROGRESS,ON_HOLD}')))
                    Rows Removed by Filter: 79467
                    Buffers: shared hit=240 read=4109
Execution Time: 59.898 ms
```
**Read it bottom-up (innermost first):**
| Item | Meaning |
|---|---|
| `Seq Scan` | reads every row of the table |
| `Rows Removed by Filter: 79467` (× 3 workers) | ~238,000 rows read and thrown away to find 1,600: the classic sign an index is missing |
| `actual time=0.052..25.694` | ms to first row .. ms to last row, **per loop** |
| `loops=3` | executed 3 times (leader + 2 parallel workers); multiply per-loop numbers by loops |
| `Buffers: read=4109` | 4,109 × 8 KB ≈ 32 MB read from disk |
| `Sort` + `Gather Merge` | sort the rows, then merge the workers' results |

Other node types you'll meet: `Index Scan` (walk the index, fetch matching rows), `Index Only Scan` (everything needed is in the index, so the table isn't visited), `Bitmap Index Scan` + `Bitmap Heap Scan` (collect matching locations first, then read pages in order; good for many matches), `Nested Loop` / `Hash Join` / `Merge Join`.

**Also compare estimated vs actual rows** (`EXPLAIN` without `COSTS OFF`). A big mismatch means stale statistics → run `ANALYZE`.

---

## 2. The performance lab

`sql/11_performance_lab.sql` builds a separate database with:

| table | rows |
|---|---|
| audit_log | 1,500,000 |
| hearing | 1,000,000 |
| document | 480,000 |
| represents | 480,000 |
| legal_case | 240,000 |
| payment | 240,000 |
| app_user | 103,240 |

It runs 12 queries, creates the indexes from `10_indexes.sql`, runs `ANALYZE`, and runs the same queries again. PostgreSQL 16, `jit = off`, warm cache.

```bash
createdb legal_cms_perf
psql -d legal_cms_perf -f sql/11_performance_lab.sql > perf_results.txt
```

### Results (measured)

| Query | Business use | Before | After | Speed-up | Index that made the difference |
|---|---|---:|---:|---:|---|
| Q1 | Lawyer's hearings next 30 days | 60.2 ms | 4.2 ms | **14×** | `idx_represents_lawyer`, `idx_hearing_upcoming` |
| Q2 | 50 oldest open cases of a court | 59.9 ms | 0.19 ms | **310×** | `idx_case_open_by_court_filing` (partial, composite) |
| Q3a | Cause list: room + day | 98.2 ms | 0.058 ms | **1,690×** | `idx_hearing_room_start` |
| Q3b | Same, written with `&&` | 0.124 ms | 0.076 ms | already fast | existing exclusion-constraint GiST index |
| Q4 | Hearings of one case | 0.102 ms | 0.039 ms | already fast | existing `uq_hearing_no_per_case` |
| Q5 | Documents of one case | 71.5 ms | 0.028 ms | **2,550×** | `idx_document_case` |
| Q6 | 100 most overdue invoices | 82.7 ms | 0.136 ms | **610×** | `idx_payment_pending_due` (partial) |
| Q7 | Name prefix search | 35.0 ms | 0.248 ms | **140×** | `idx_app_user_name_lower` (expression) |
| Q8a | Cases filed in March 2025, **non-sargable** | 83.5 ms | 63.5 ms | **~1×** | none can help (see §4) |
| Q8b | Same, sargable range | 58.1 ms | 0.406 ms | **143×** | `idx_case_filing_date` |
| Q9 | Audit trail, one hour | 164.1 ms | 1.31 ms | **125×** | `brin_audit_log_changed_at` |
| Q10 | Open cases per judge in a court | 38.4 ms | 5.70 ms | **7×** | `idx_case_judge_status` |

---

## 3. Indexing strategy: which columns and why

**Principle:** don't index "every column". Index the **access paths** your real queries use: `WHERE`, `JOIN … ON`, `ORDER BY … LIMIT`.

### a) Foreign keys (PostgreSQL does **not** index them automatically)
`represents.lawyer_id`, `document.case_id`, `payment.case_id`, `appeal.case_id`, `legal_case.petitioner_id`, `judge.court_id`, …

Before, Q5 read the whole `document` table (5,455 pages) to return 2 rows:
```
Parallel Seq Scan on document (rows=1 loops=3)  Filter: (NOT is_deleted AND case_id = 100014)
  Rows Removed by Filter: 159999        Buffers: shared read=5455        Execution Time: 71.5 ms
```
After:
```
Index Scan using idx_document_case on document (rows=2)                  Execution Time: 0.028 ms
```
Missing FK indexes also make `DELETE` on the parent table slow, because every delete must check child tables for referencing rows.

### b) Composite indexes: column order matters
`represents` has PK `(case_id, lawyer_id)`. That serves "lawyers of case X", but **not** "cases of lawyer Y", because a B-tree is sorted by the first column like a phone book sorted by surname. So we added `idx_represents_lawyer (lawyer_id, case_id)`.

**Rule of thumb:** equality columns first, then the range/sort column. `(court_id, filing_date)` serves `WHERE court_id = ? ORDER BY filing_date`; `(filing_date, court_id)` would not.

### c) Partial indexes: index only the rows you query
```sql
CREATE INDEX idx_case_open_by_court_filing ON legal_case (court_id, filing_date)
    WHERE case_status IN ('FILED','IN_PROGRESS','ON_HOLD');
CREATE INDEX idx_hearing_upcoming  ON hearing (scheduled_start) WHERE status = 'SCHEDULED';
CREATE INDEX idx_payment_pending_due ON payment (due_date)     WHERE status = 'PENDING';
```
Smaller, faster to maintain, and cheaper to cache. `idx_hearing_upcoming` is **192 kB** versus **30 MB** for a full index on 1M hearings. The query's `WHERE` must imply the index's `WHERE` for the planner to use it.

Q2 after:
```
Limit (rows=50)
  ->  Index Scan using idx_case_open_by_court_filing on legal_case (rows=50)
        Index Cond: (court_id = 23)
Execution Time: 0.19 ms
```
No `Sort` node: the index already returns rows in `filing_date` order, and `LIMIT 50` stops after 50 entries.

### d) Covering index (`INCLUDE`)
`idx_hearing_case_start (case_id, scheduled_start) INCLUDE (status)` holds `status` in the index so some queries can use an **Index Only Scan**.

**Honest result (Q4):** this query was already fast before we added it, because `uq_hearing_no_per_case (case_id, hearing_no)` (created by a UNIQUE constraint) already has `case_id` first. The new index saves only ~0.06 ms. **Lesson: check which indexes your constraints already created before adding more.** In production I'd keep it only if the index-only scan mattered for a hot endpoint.

### e) Expression index
```sql
CREATE INDEX idx_app_user_name_lower ON app_user (lower(full_name) text_pattern_ops);
```
A normal index on `full_name` can't serve `WHERE lower(full_name) LIKE 'geeta%'`, because the query searches a *computed* value. Indexing the expression itself fixes that. `text_pattern_ops` lets `LIKE 'prefix%'` use the index regardless of collation. (A `LIKE '%middle%'` search needs a trigram `pg_trgm` GIN index instead.)

### f) BRIN for append-only time data
```sql
CREATE INDEX brin_audit_log_changed_at ON audit_log USING brin (changed_at);
```
A **Block Range INdex** stores only the min/max `changed_at` for each range of table pages. It works when the physical row order follows the column, which is true for an append-only log.

| Index on `audit_log.changed_at` (1.5M rows) | Size |
|---|---:|
| B-tree | **32 MB** |
| BRIN | **24 kB** (1,300× smaller) |

Q9 still went from 164 ms to 1.3 ms:
```
Bitmap Heap Scan on audit_log (rows=60)
  Rows Removed by Index Recheck: 9284
  Heap Blocks: lossy=128
  ->  Bitmap Index Scan on brin_audit_log_changed_at
```
"Lossy" means BRIN only knows which *page ranges* might match, so PostgreSQL re-checks rows in those pages. It's a little slower than a B-tree lookup, but at a tiny fraction of the size. BRIN would be useless on a column that isn't physically ordered, such as `legal_case.priority`.

### g) GiST indexes you already have
The exclusion constraints created GiST indexes on `(judge_id, time range)` and `(courtroom_id, time range)`. See §5.

---

## 4. Query optimization techniques (rewrites, not just indexes)

### Sargable predicates (Q8)
"Sargable" = *Search ARGument ABLE*: a predicate the index can use to seek.

```sql
-- Q8a  NON-sargable: the function hides the column from the index
WHERE EXTRACT(YEAR FROM filing_date) = 2025 AND EXTRACT(MONTH FROM filing_date) = 3
-- Q8b  sargable: plain range on the raw column
WHERE filing_date >= DATE '2025-03-01' AND filing_date < DATE '2025-04-01'
```
| | Before index | After index |
|---|---:|---:|
| Q8a | 83.5 ms | **63.5 ms**: reads all 240,000 index entries and filters them (`Rows Removed by Filter: 78987` × 3) |
| Q8b | 58.1 ms | **0.41 ms**: seeks straight to March |

**Same data, same index, a 150× difference caused only by how the condition is written.** Other common non-sargable forms: `WHERE amount * 1.18 > 1000`, `WHERE col::TEXT = '5'`, `WHERE lower(email) = …` (unless there's an expression index), `WHERE date_trunc('day', ts) = …`.

Also note `< '2025-04-01'` instead of `<= '2025-03-31'`: half-open ranges are correct for timestamps too, with no 23:59:59.999 edge case.

### Rewrite to use an index you already own (Q3)
Q3a asked "hearings in room 57 on this day" with `scheduled_start BETWEEN …`. Before indexes it scanned 1M rows (98 ms). Q3b asks the same question with the range-overlap operator, **and returns in 0.12 ms without any new index**:
```sql
WHERE courtroom_id = :room_id
  AND status IN ('SCHEDULED','COMPLETED')                           -- matches the constraint's WHERE
  AND tstzrange(scheduled_start, scheduled_end, '[)') && tstzrange(:day_start, :day_end, '[)')
```
```
Bitmap Index Scan on excl_courtroom_no_double_booking (rows=4)
```
The exclusion constraint already maintains a GiST index on exactly `(courtroom_id, tstzrange(...))`. Writing the query in the same form (same expression, and a `status` filter that implies the index's `WHERE`) lets the planner use it. **Before adding an index, see whether the query can be phrased to use one that exists.**

### JIT compilation can cost more than the query (found in this project)
While loading seed data, `find_available_slots()` took ~450 ms per call, and the 90-case seed took **285 seconds**. `EXPLAIN ANALYZE` showed the plan itself finished in ~7 ms:
```
Limit (actual time=428.706..428.713 rows=1)      <- top node: 428 ms
  ->  Sort (actual time=7.283..7.287 rows=1)     <- actual work: 7 ms
```
The ~420 ms gap was **JIT compilation**. `generate_series()` has a default row estimate of 1,000, so the planner multiplied estimates (1,000 days × 1,000 hours × …), decided the query was enormous, and compiled it to machine code via LLVM.

Two fixes tried:
1. `MATERIALIZED` CTE (a hypothesis that time-zone conversion was repeated): **no improvement**, so the hypothesis was wrong. Measure, don't guess.
2. `SET jit = off` on the function: **5 ms per call; seed load 285 s → 5 s.**

```sql
CREATE FUNCTION find_available_slots(...) ... LANGUAGE sql STABLE SET jit = off AS $$ ... $$;
```
JIT helps long analytical queries over millions of rows; it hurts short queries with overestimated row counts. Other options: raise `jit_above_cost`, or give set-returning functions realistic `ROWS` estimates.

### Other techniques used in this project
| Technique | Where | Why |
|---|---|---|
| `EXISTS` / `NOT EXISTS` instead of `IN` / `NOT IN` | R11, R17, triggers | stops at first match; NULL-safe |
| `LIMIT 1` in existence lookups | `lawyer_conflict()` | stop scanning once a conflict is found |
| `UNION ALL` instead of `UNION` | `get_case_timeline()` | no de-duplication sort when duplicates are impossible |
| `COUNT(*) FILTER (WHERE …)` | views, reports | several conditional counts in **one** table pass instead of several subqueries |
| `LATERAL` for per-row aggregates | `v_active_cases` | avoids join fan-out (rows multiplied by hearings × payments) |
| Materialized views | `08_materialized_views.sql` | compute heavy analytics once per night |
| `ANALYZE` after bulk loads | end of seed, index files | the planner decides using statistics; stale stats → bad plans |
| Disable user triggers for bulk synthetic loads | performance lab | row-by-row validation isn't needed for generated data; constraints stay on |

---

## 5. The cost of indexes

Indexes aren't free: every INSERT/UPDATE must update every index on the table.

Measured in the lab, inserting the same **200,000 hearing rows**:
| Table | Time |
|---|---:|
| no secondary indexes | **54 ms** |
| with 4 secondary indexes | **963 ms** (~18× slower) |

(Temporary tables, so WAL isn't included; on a real table the gap is similar or larger.)

So:
- index for real, frequent query patterns, not hypothetical ones;
- prefer **partial** indexes where queries target a small subset;
- remove unused indexes; `pg_stat_user_indexes.idx_scan = 0` over a long period identifies them;
- for large one-off loads, create indexes **after** loading (the lab does exactly this).

---

## 6. A repeatable optimization workflow
1. Find slow queries: `pg_stat_statements` (extension) or `log_min_duration_statement`.
2. `EXPLAIN (ANALYZE, BUFFERS)` the slow query.
3. Look for: `Seq Scan` with a large `Rows Removed by Filter`; estimated rows far from actual rows; a `Sort` feeding a `LIMIT`; a nested loop with a huge `loops=`; a big gap between node times and total time (JIT, planning, locks).
4. Fix in this order: **rewrite** the query (sargable, `EXISTS`, use existing indexes) → **statistics** (`ANALYZE`) → **add an index** matched to the access path → **schema/caching** changes (materialized view, partitioning).
5. Measure again and keep the numbers. That's what this document is.
