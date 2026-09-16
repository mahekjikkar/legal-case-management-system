# 07 · Materialized Views

**File:** `sql/08_materialized_views.sql` · **Session 7**

## Why materialized views here?

A **materialized view** runs its query once, **stores the result like a table**, and is updated only when you run `REFRESH`.

They are better than normal views when all three hold:
1. **The query is expensive:** it scans years of hearings, case history and appeals.
2. **Slightly old data is acceptable:** a monthly trend or a judge's reversal rate doesn't change meaningfully minute to minute.
3. **Many people read it:** a management dashboard opened 500 times a day would run the heavy query 500 times as a normal view, or once per night as a materialized view.

Operational screens (today's hearings) stay as normal views, because stale data there would be wrong.

---

> Sample outputs below come from one run. Seed data is generated relative to the run date, so your numbers will differ slightly.

## 1. `mv_monthly_case_stats`
**Rows:** month × court × case type → cases filed, cases disposed, average days to dispose.
**Used for:** "Are filings outpacing disposals?", the court's institution vs. disposal register.
**Technique:** `generate_series` builds a month calendar so months with zero activity still appear; disposal uses the **first** `CLOSED` entry in `case_history` so a re-closure after appeal isn't double-counted.

## 2. `mv_judge_performance`
**Rows:** one per judge → cases assigned, pending, verdicts delivered, average days to verdict, hearings conducted, adjournment rate %, appeals decided, **verdicts reversed on appeal**, reversal rate %.
**Used for:** judicial administration, inspections.
```
 judge_name           | court_name                 | pending | verdicts | avg_days_to_verdict | adjournment_rate_pct | appeals_decided | reversal_rate_pct
 Judge Kavita Desai   | Surat District Court       |       1 |        9 |                 200 |                 19.0 |               4 |              50.0
 Judge Pradeep Shukla | Ahmedabad City Civil Court |       4 |        8 |                 254 |                 28.0 |               1 |             100.0
```
**Technique:** `LEFT JOIN LATERAL` for per-judge hearing counts (joining hearings directly would multiply the case counts), `FILTER`, `NULLIF`.

## 3. `mv_lawyer_performance`
**Rows:** lawyer × case type → cases, decided, won, lost, average days to verdict.
**Used for:** matching a new matter to the lawyer with the best record in that case type.

## 4. `mv_court_backlog_trend`
**Rows:** month-end × court → number of cases open **at that month-end**.
**Why this must be materialized:** "how many cases were open on 31 March 2025?" is a *point-in-time* question. Live, it means checking every case's filing date and first closure date against every month-end, which is expensive and grows with history. It changes only once a day.
```
 month_end  | open_cases_all_courts
 2026-09-30 |                    47
 2026-08-31 |                    47
 2026-07-31 |                    43
 2026-06-30 |                    41
```
> **Bug caught while building this:** the first version showed 88 open cases dropping to 47 in the current month. Seeded closures were timestamped with the moment the script ran, not the legal closure date. The fix separated **business time** (`case_history.changed_at`, settable through `app.effective_at` for imports) from **system time** (`audit_log.changed_at`). See `docs/01_schema_design.md` §3.

---

## Refreshing

### Plain refresh
```sql
REFRESH MATERIALIZED VIEW lcms.mv_judge_performance;
```
Rebuilds the snapshot, but takes an **exclusive lock**: anyone reading the view waits until the refresh finishes.

### Concurrent refresh (used here)
```sql
REFRESH MATERIALIZED VIEW CONCURRENTLY lcms.mv_judge_performance;
```
Builds the new result on the side, then applies only the differences. **Readers are never blocked.** Requirements:
- the materialized view must have a **UNIQUE index** (every view in this file has one, e.g. `uq_mv_judge_performance (judge_id)`);
- it must already be populated once.

Trade-off: slower than a plain refresh, since it has to compute a diff.

### Refresh procedure
```sql
CREATE OR REPLACE PROCEDURE refresh_analytics()
LANGUAGE plpgsql AS $$
DECLARE v_mv TEXT; v_start TIMESTAMPTZ;
BEGIN
    FOREACH v_mv IN ARRAY ARRAY['mv_monthly_case_stats','mv_judge_performance',
                                'mv_lawyer_performance','mv_court_backlog_trend'] LOOP
        v_start := clock_timestamp();
        EXECUTE format('REFRESH MATERIALIZED VIEW CONCURRENTLY lcms.%I', v_mv);   -- (1)
        COMMIT;                                                                   -- (2)
        RAISE NOTICE 'refreshed % in % ms', v_mv,
                     round(EXTRACT(EPOCH FROM clock_timestamp() - v_start) * 1000, 1);
    END LOOP;
END; $$;
```
1. Dynamic SQL; `format('%I', name)` quotes the identifier safely (prevents SQL injection through object names).
2. **Why a PROCEDURE and not a FUNCTION:** only procedures may `COMMIT` mid-way. Each view's refresh is committed and its locks released before the next starts, and a failure in the last view doesn't discard the first three.

```
CALL lcms.refresh_analytics();
NOTICE:  refreshed mv_monthly_case_stats in 7.7 ms
NOTICE:  refreshed mv_judge_performance in 7.1 ms
...
```
Call it **outside** `BEGIN … COMMIT`; a procedure can't commit an outer transaction it doesn't own.

### Scheduling
- **pg_cron** extension (inside PostgreSQL):
  ```sql
  SELECT cron.schedule('refresh-lcms', '30 1 * * *', 'CALL lcms.refresh_analytics()');   -- 01:30 daily
  ```
- or an OS cron job: `30 1 * * * psql -d legal_cms -c "CALL lcms.refresh_analytics()"`

`mv_judge_performance` stores `refreshed_at`, so a dashboard can print "data as of 01:30".

---

## Interview talking points
- A materialized view is a **cache with a SQL definition**. Its main problem is **staleness**, which is why the refresh schedule is part of the design.
- `CONCURRENTLY` + a unique index = zero read downtime.
- PostgreSQL has no automatic incremental refresh; each refresh recomputes the query. For very large data you'd move to summary tables maintained by triggers, or partitioned summaries.
- Materialized views can be indexed like tables: `CREATE INDEX ON mv_monthly_case_stats (court_id, month)`.
