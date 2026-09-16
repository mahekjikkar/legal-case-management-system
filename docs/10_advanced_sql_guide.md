# 10 · Advanced SQL Guide (with examples from this project)

Each section: **what it is → when to use it → an example you can run on `legal_cms`** (`SET search_path TO lcms;` first).

---

## 1. CTEs (`WITH`)
**What:** a named sub-query that exists for one statement.
**When:** to break a long query into readable steps, reuse an intermediate result, or write recursion.

```sql
WITH open_cases AS (
    SELECT court_id, COUNT(*) AS n FROM legal_case
    WHERE case_status IN ('FILED','IN_PROGRESS','ON_HOLD') GROUP BY court_id
),
judges AS (
    SELECT court_id, COUNT(*) AS n FROM judge GROUP BY court_id
)
SELECT c.court_name, o.n AS open_cases, j.n AS judges, ROUND(o.n::NUMERIC / j.n, 1) AS per_judge
FROM court c JOIN open_cases o USING (court_id) JOIN judges j USING (court_id)
ORDER BY per_judge DESC;
```
**Performance note:** since PostgreSQL 12, a CTE used once is usually *inlined* into the main query (optimized as a whole). `WITH x AS MATERIALIZED (…)` forces it to be computed once and stored; `NOT MATERIALIZED` forces inlining. `find_available_slots()` uses `MATERIALIZED` for its candidate slots.

## 2. Recursive CTEs
**What:** a CTE that references itself: anchor query `UNION ALL` recursive query, repeated until no new rows.
**When:** hierarchies and graphs (org charts, folder trees, **court hierarchy**, appeal chains).

```sql
-- all courts ABOVE Surat District Court (court 7)
WITH RECURSIVE up AS (
    SELECT court_id, court_name, parent_court_id, 0 AS level FROM court WHERE court_id = 7
    UNION ALL
    SELECT c.court_id, c.court_name, c.parent_court_id, up.level + 1
    FROM court c JOIN up ON c.court_id = up.parent_court_id
)
SELECT level, court_name FROM up;
--  0 Surat District Court | 1 Gujarat High Court | 2 Supreme Court of India
```
Used in production code by `is_higher_court()`, which validates every appeal. Guard against cycles in real data with a depth limit or `CYCLE` clause (PostgreSQL 14+); here `chk_court_not_own_parent` blocks the simplest cycle.

## 3. Window functions
**What:** a calculation across related rows **without collapsing them** (unlike `GROUP BY`).
**Syntax:** `function() OVER (PARTITION BY … ORDER BY … [frame])`

| Function | Use | Project example |
|---|---|---|
| `ROW_NUMBER()` | unique sequence; "top-N per group" | cause-list serial numbers (`v_daily_cause_list`), busiest lawyer per specialisation (R03) |
| `RANK()` / `DENSE_RANK()` | rankings with ties | court with most pending cases (R01) |
| `LAG()` / `LEAD()` | previous / next row | month-over-month filings (R04), gap between hearings (R12) |
| `SUM() OVER (ORDER BY …)` | running total | cumulative filings (R04), Pareto % (R07) |
| `AVG() OVER (PARTITION BY …)` | group average next to each row | judge vs court average (R02) |
| `NTILE(n)` | split into n buckets | document-count quartiles (R08) |
| `SUM(x) OVER ()` | grand total on every row | share of total (R07, R13) |

```sql
-- each hearing with the previous hearing date of the same case and the gap in days
SELECT c.case_number, h.hearing_no, h.scheduled_start::DATE AS this_date,
       LAG(h.scheduled_start::DATE) OVER w AS previous_date,
       h.scheduled_start::DATE - LAG(h.scheduled_start::DATE) OVER w AS gap_days
FROM hearing h JOIN legal_case c USING (case_id)
WHERE c.case_id = 1
WINDOW w AS (PARTITION BY h.case_id ORDER BY h.scheduled_start);   -- named window, reused twice
```

**Top-N per group** (a very common interview question):
```sql
SELECT * FROM (
    SELECT ct.court_name, c.case_number, c.filing_date,
           ROW_NUMBER() OVER (PARTITION BY c.court_id ORDER BY c.filing_date) AS rn
    FROM legal_case c JOIN court ct USING (court_id)
    WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
) x WHERE rn <= 2;          -- the 2 oldest pending cases in every court
```
Window functions can't appear in `WHERE` (they're computed after it), hence the sub-query.

**Frames:** `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW` = sliding 3-row window (moving average, R04). With `ORDER BY` and no frame, the default is `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`, which gives a running total, and **ties are included together**, a classic surprise.

## 4. CASE
**What:** if/else inside SQL.
```sql
SELECT case_number,
       CASE WHEN CURRENT_DATE - filing_date < 180 THEN '< 6 months'
            WHEN CURRENT_DATE - filing_date < 365 THEN '6-12 months'
            WHEN CURRENT_DATE - filing_date < 730 THEN '1-2 years'
            ELSE '2+ years' END AS age_bucket
FROM legal_case WHERE case_status = 'IN_PROGRESS';
```
Used for: ageing buckets (R10), case-number prefixes in `register_case`, choosing `closure_reason` in the appeal trigger, labelling `ROLLUP` rows (R09). A `CASE` without `ELSE` returns NULL.

## 5. FILTER (conditional aggregation)
```sql
SELECT court_id,
       COUNT(*) FILTER (WHERE case_status = 'CLOSED')      AS closed,
       COUNT(*) FILTER (WHERE case_status = 'IN_PROGRESS') AS running
FROM legal_case GROUP BY court_id;
```
Cleaner than `SUM(CASE WHEN … THEN 1 ELSE 0 END)`, and one scan instead of several sub-queries. Used in almost every view. This is also how you **pivot** rows into columns (R10, R18).

## 6. COALESCE and NULLIF
- `COALESCE(a, b, c)` → the first non-NULL value.
- `NULLIF(a, b)` → NULL if `a = b`, otherwise `a`.

```sql
SELECT court_name,
       COALESCE(open_cases_per_judge, 0)                   AS per_judge,     -- show 0 instead of blank
       ROUND(100.0 * disposed_cases / NULLIF(open_cases + disposed_cases, 0), 1) AS disposal_pct  -- no divide-by-zero
FROM v_court_workload;
```
Project idioms:
- `COALESCE(MAX(hearing_no), 0) + 1`: the first hearing of a case gets number 1.
- `NULLIF(current_setting('app.current_user_id', true), '')::INT`: an unset setting becomes NULL, not a cast error.
- `p_reason || COALESCE(': ' || p_note, '')`: since `': ' || NULL` is NULL, the separator disappears when there's no note.

**NULL rules to remember:** `NULL = NULL` is NULL (not true), so use `IS NULL` / `IS DISTINCT FROM`. `COUNT(col)` skips NULLs; `COUNT(*)` doesn't. `SUM` of no rows is NULL, not 0.

## 7. EXISTS / NOT EXISTS
```sql
-- lawyers with at least one hearing in the next 7 days
SELECT u.full_name FROM lawyer l JOIN app_user u ON u.user_id = l.lawyer_id
WHERE EXISTS (SELECT 1 FROM represents r JOIN hearing h USING (case_id)
              WHERE r.lawyer_id = l.lawyer_id AND h.status = 'SCHEDULED'
                AND h.scheduled_start BETWEEN now() AND now() + INTERVAL '7 days');
```
- `EXISTS` stops at the first matching row; `SELECT 1` is conventional (the selected columns are ignored).
- `NOT EXISTS` is NULL-safe; **`NOT IN` is not**: if the sub-query returns any NULL, `NOT IN` returns no rows at all.
- A join to test existence can duplicate rows (a lawyer with 3 hearings appears 3 times); `EXISTS` never does.

## 8. LATERAL
**What:** a sub-query in `FROM` that can reference columns of tables to its left, i.e. "for each row, run this".
**When:** top-N per row, or per-row aggregates that would otherwise multiply join rows.
```sql
-- each court with its 2 most recent verdicts
SELECT ct.court_name, v.case_number, v.verdict_date
FROM court ct
CROSS JOIN LATERAL (
    SELECT c.case_number, vd.verdict_date
    FROM legal_case c JOIN verdict vd USING (case_id)
    WHERE c.court_id = ct.court_id
    ORDER BY vd.verdict_date DESC LIMIT 2
) v;
```
Used in `v_active_cases` (lawyers, hearing stats, outstanding money per case) and `find_available_slots()` (first free courtroom per slot). `LEFT JOIN LATERAL … ON TRUE` keeps rows where the sub-query returns nothing.

## 9. GROUPING SETS / ROLLUP / CUBE
```sql
SELECT court_id, case_type, COUNT(*)
FROM legal_case
GROUP BY GROUPING SETS ((court_id, case_type), (court_id), (case_type), ());
```
- `ROLLUP(a, b)` = `(a,b), (a), ()`: hierarchical subtotals (R09).
- `CUBE(a, b)` = all combinations: `(a,b), (a), (b), ()`.
- `GROUPING(col) = 1` marks subtotal rows.

## 10. DISTINCT ON (PostgreSQL)
```sql
-- latest hearing of every case
SELECT DISTINCT ON (case_id) case_id, hearing_no, scheduled_start, status
FROM hearing ORDER BY case_id, scheduled_start DESC;
```
Keeps the first row per `case_id` according to `ORDER BY`. The `ORDER BY` must start with the `DISTINCT ON` columns.

## 11. Ranges and the overlap operator
```sql
SELECT tstzrange('2026-10-01 10:00+05:30', '2026-10-01 11:00+05:30', '[)')
    && tstzrange('2026-10-01 11:00+05:30', '2026-10-01 12:00+05:30', '[)');   -- false: back-to-back
```
`&&` overlap, `@>` contains, `*` intersection, `upper()`/`lower()` bounds. Ranges + GiST + `EXCLUDE` are the backbone of the scheduling rules.

## 12. JSONB (audit log)
```sql
-- every priority change, with before/after values
SELECT changed_at, row_pk AS case_id,
       old_data ->> 'priority' AS before, new_data ->> 'priority' AS after, app_user_id
FROM audit_log
WHERE table_name = 'legal_case' AND 'priority' = ANY (changed_columns)
ORDER BY changed_at DESC;
```
`->` returns JSON, `->>` returns text, `to_jsonb(row)` converts a whole row, `jsonb_each()` expands keys into rows (used to compute `changed_columns`).

## 13. Useful PostgreSQL-isms seen in the code
| Feature | Example |
|---|---|
| `RETURNING` | `INSERT … RETURNING hearing_id INTO v_id`: no second query for the new id |
| `generate_series` | calendars (R04), candidate slots, bulk test data |
| `string_agg(x, ', ' ORDER BY y)` / `array_agg` | lawyer lists, appeal journeys |
| `PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY x)` | medians (R05) |
| `date_trunc('month', d)` | monthly grouping |
| `interval` arithmetic | `filing_date + 14`, `now() + INTERVAL '30 days'` |
| `AT TIME ZONE` | store UTC, apply court hours in IST |
| `FOR UPDATE [SKIP LOCKED]` | row locking, work queues |
| `IS DISTINCT FROM` | NULL-safe comparison in triggers |
| Row-value comparison | `(a, b) IS DISTINCT FROM (x, y)` compares several columns at once |
