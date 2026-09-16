# 08 · Analytical SQL Reports

**File:** `sql/09_analytics.sql` · **Session 8**

Run all 20 reports: `psql -d legal_cms -f sql/09_analytics.sql`

> Sample numbers below come from one run. The seed data is generated relative to the day you run it, so your numbers will differ slightly.

| # | Report | Business question | Main techniques |
|---|---|---|---|
| R01 | Court with highest pending cases | Where is the backlog? | `FILTER`, `RANK()` over an aggregate |
| R02 | Judge workload vs court average | Is work fairly distributed inside a court? | CTE, `AVG() OVER (PARTITION BY)` |
| R03 | Busiest lawyer per specialisation | Who's at capacity in each practice area? | `ROW_NUMBER() OVER (PARTITION BY … ORDER BY …)`, top-N per group |
| R04 | Monthly filings trend | Are filings growing? | `generate_series` calendar, `LAG`, running `SUM() OVER`, 3-month moving average with `ROWS BETWEEN` |
| R05 | Average **and median** case duration by type | How long does a Family vs Criminal case take? | `PERCENTILE_CONT(0.5) WITHIN GROUP` |
| R06 | Appeal statistics by court | Which courts' verdicts are appealed and overturned? | `LEFT JOIN`, `FILTER`, `NULLIF`, `COALESCE` |
| R07 | Most common case types (Pareto) | Which few case types make up most of the work? | `SUM(COUNT(*)) OVER ()` grand total, cumulative % |
| R08 | Documents per case | Which matters are document-heavy? | `COUNT(col)` vs `COUNT(*)`, `NTILE(4)` quartiles |
| R09 | Closed vs active by filing year | Disposal progress per cohort, with subtotals | `GROUP BY ROLLUP`, `GROUPING()` |
| R10 | Case ageing buckets | The "pendency" table courts publish | `CASE`/`FILTER` pivot (rows → columns) |
| R11 | Cases that fell off the diary | Open cases with no next date: urgent admin action | `NOT EXISTS` anti-join, correlated subquery, `NULLS FIRST` |
| R12 | Adjournment rate & gaps between hearings | Which case types suffer most delay? | `LAG()` over each case's hearings |
| R13 | Most common adjournment reasons | Why do hearings not happen? | `regexp_replace`, share of total |
| R14 | Court hierarchy | Appellate structure as a tree | `WITH RECURSIVE`, depth, path string |
| R15 | Appeal journey | District → High → Supreme per case | `string_agg(… ORDER BY …)` |
| R16 | Repeat litigants | Clients with many cases | `HAVING`, `array_agg` |
| R17 | Lawyers who never lost | Relational "for all" question | `EXISTS` + `NOT EXISTS` |
| R18 | Revenue per quarter | Fee collection trend, QoQ growth | `date_trunc('quarter')`, `LAG` on aggregates |
| R19 | Busiest hour per court | When to staff the registry counter | `DISTINCT ON` |
| R20 | Case lifecycle funnel by cohort | What % of cases reach verdict? | `EXISTS` flags + `FILTER` |

---

## Walkthroughs of the most instructive reports

### R01: RANK over an aggregate
```sql
SELECT RANK() OVER (ORDER BY COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) DESC) AS rank,
       ct.court_name,
       COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS pending, ...
FROM legal_case c JOIN court ct USING (court_id)
GROUP BY ct.court_name ORDER BY rank LIMIT 5;
```
```
 rank | court_name                 | pending | total_cases | pending_pct
    1 | Saket District Court       |      12 |          14 |        85.7
    2 | Kanpur District Court      |       9 |          20 |        45.0
    3 | Jaipur District Court      |       8 |          11 |        72.7
    4 | Lucknow District Court     |       7 |          12 |        58.3
    4 | Ahmedabad City Civil Court |       7 |          17 |        41.2
```
Window functions run **after** `GROUP BY`, so `RANK()` can order by an aggregate. Two courts tie at 4, so `RANK` skips 5; `DENSE_RANK` would give 4, 4, 5; `ROW_NUMBER` would force 4, 5 arbitrarily. **Know all three for interviews.**

### R02: comparing a row with its group
```sql
WITH load AS ( ... per-judge open_cases ... )
SELECT court_name, full_name, open_cases,
       ROUND(AVG(open_cases) OVER (PARTITION BY court_name), 1) AS court_avg_open,
       open_cases - ROUND(AVG(open_cases) OVER (PARTITION BY court_name), 1) AS diff_from_court_avg
FROM load;
```
`GROUP BY` would collapse judges into one row per court. `PARTITION BY` computes the court average **while keeping each judge's row**.

### R04: time series done properly
```sql
WITH months AS (SELECT generate_series(DATE '2025-01-01', date_trunc('month', CURRENT_DATE)::DATE, INTERVAL '1 month')::DATE AS month),
filings AS (SELECT date_trunc('month', filing_date)::DATE AS month, COUNT(*) AS filed FROM legal_case GROUP BY 1)
SELECT to_char(m.month, 'Mon YYYY'),
       COALESCE(f.filed, 0) AS filed,
       COALESCE(f.filed, 0) - LAG(COALESCE(f.filed, 0)) OVER (ORDER BY m.month) AS change_vs_prev_month,
       SUM(COALESCE(f.filed, 0)) OVER (ORDER BY m.month) AS running_total,
       ROUND(AVG(COALESCE(f.filed, 0)) OVER (ORDER BY m.month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS moving_avg_3m
FROM months m LEFT JOIN filings f USING (month);
```
- **Calendar table (`generate_series`) + LEFT JOIN**: without it, a month with zero filings simply disappears and `LAG` compares the wrong months.
- `SUM() OVER (ORDER BY month)`: with `ORDER BY` in the window, the default frame is "from the first row to the current row", which gives a running total.
- `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW`: an explicit 3-row sliding frame.

### R05: mean vs median
```
 case_type | decided | avg_days | median_days
 Family    |       5 |      148 |          86
```
The Family average (148) is far above the median (86): a few very long matters pull the mean up. **Durations are skewed; report medians.** `PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY x)` is an *ordered-set aggregate*.

### R09: ROLLUP subtotals
```sql
SELECT CASE WHEN GROUPING(EXTRACT(YEAR FROM filing_date)) = 1 THEN 'ALL YEARS' ELSE EXTRACT(YEAR FROM filing_date)::TEXT END,
       CASE WHEN GROUPING(case_status) = 1 THEN '(subtotal)' ELSE case_status END,
       COUNT(*)
FROM legal_case
GROUP BY ROLLUP (EXTRACT(YEAR FROM filing_date), case_status);
```
`ROLLUP(a, b)` = `GROUP BY (a, b)` + `(a)` + `()`: detail rows, a subtotal per year, and a grand total, in one scan. `GROUPING(col)` returns 1 on the rows where that column was rolled up, which is how you label them.

### R11: NOT EXISTS vs NOT IN
```sql
WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
  AND NOT EXISTS (SELECT 1 FROM hearing h
                  WHERE h.case_id = c.case_id AND h.status = 'SCHEDULED' AND h.scheduled_start > now())
```
**Why not `case_id NOT IN (SELECT case_id FROM …)`?** If the subquery returns even one NULL, `x NOT IN (…, NULL)` evaluates to unknown for every row, and the query silently returns **nothing**. `NOT EXISTS` is NULL-safe, and the planner runs it as an efficient *anti-join* that stops at the first match.

### R14: recursive CTE
```sql
WITH RECURSIVE tree AS (
    SELECT court_id, court_name, court_type, 0 AS depth, court_name::TEXT AS path      -- anchor: the root
    FROM court WHERE parent_court_id IS NULL
    UNION ALL
    SELECT c.court_id, c.court_name, c.court_type, t.depth + 1, t.path || '  >  ' || c.court_name   -- recursive step
    FROM court c JOIN tree t ON c.parent_court_id = t.court_id
)
SELECT repeat('    ', depth) || court_name AS hierarchy, court_type, depth FROM tree ORDER BY path;
```
```
 Supreme Court of India
     Allahabad High Court
         Kanpur District Court
         Lucknow District Court
     Delhi High Court
         Saket District Court
```
How it executes: run the anchor → feed its rows to the recursive part → feed those results back in → stop when a step returns no rows. The same idea (walking **up** instead of down) powers `is_higher_court()`, which validates every appeal.

### R17: "for all" with double negation
"Lawyers who **won all** their decided cases" is expressed as "lawyers who have decided cases (`EXISTS`) and for whom **no** decided case was lost (`NOT EXISTS`)". SQL has no `FOR ALL`, so this double negation is the standard pattern (relational division).

### R19: DISTINCT ON
```sql
SELECT DISTINCT ON (ct.court_name) ct.court_name, EXTRACT(HOUR FROM ...) AS hour_ist, COUNT(*) AS hearings
FROM ... GROUP BY ct.court_name, 2
ORDER BY ct.court_name, hearings DESC, hour_ist;
```
PostgreSQL-specific: keep the **first row of each group** according to `ORDER BY`. The portable equivalent is `ROW_NUMBER() … WHERE rn = 1` (see R03).

---

## Suggested extra reports to try yourself
- Longest-serving pending case per court (`DISTINCT ON` or `ROW_NUMBER`)
- Petitioner's total spend across all cases (`v_case_financials` + `GROUP BY petitioner`)
- Year-over-year change in average disposal time (`LAG(…, 12)` on `mv_monthly_case_stats`)
- Judges whose adjournment rate is more than 1.5× their court's average (R02 pattern on `mv_judge_performance`)
