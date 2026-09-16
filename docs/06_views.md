# 06 · Views

**File:** `sql/07_views.sql` · **Session 6**

A view is a saved query. It stores no data; every `SELECT` from a view runs the underlying query against the current tables, so results are always up to date.

**Why views in a legal organisation?**
- **Simplicity:** a registry clerk types `SELECT * FROM v_pending_hearings WHERE court_name = 'Surat District Court'` instead of a six-table join.
- **Consistency:** "active case" or "win rate" is defined once, not re-invented in every report.
- **Security:** grant access to a view that exposes only safe columns.
- **Refactoring freedom:** tables can change while the view keeps the same shape for applications.

> Sample outputs come from one run; seed data is relative to the run date, so your numbers will differ.

---

## 1. `v_active_cases`: the registry's working list

**Who uses it:** court registry, managing partners of a law firm.
**Questions it answers:** Which matters are running? How old are they? When is each one next listed? How many adjournments? Is money outstanding?

**Notable techniques:**
- `next_hearing_at` is **derived** from `hearing`, replacing v1's stored `next_hearing_date` (which could go stale).
- `LEFT JOIN LATERAL (…) ON TRUE` computes per-case sub-results (lawyer list, hearing stats, outstanding amount) without multiplying rows. Joining hearings and payments directly would create hearings × payments rows and wrong sums.
- `COUNT(*) FILTER (WHERE status = 'ADJOURNED')` computes several conditional counts in one pass.

```sql
SELECT case_number, case_type, priority, days_pending, judge_name, hearings_held, adjournments, next_hearing_at::DATE
FROM lcms.v_active_cases ORDER BY days_pending DESC LIMIT 5;
```
```
 case_number      | case_type | priority | days_pending | judge_name           | hearings_held | adjournments | next_hearing_at
 FAM/2023/000088  | Family    | NORMAL   |         1277 | Justice Harish Iyer  |            25 |            9 | 2026-10-22
 LAB/2023/000009  | Labour    | LOW      |         1017 | Judge Imran Siddiqui |            18 |           10 |
```
(A blank `next_hearing_at` is a warning sign: see analytics report R11.)

## 2. `v_pending_hearings`: what's coming up

**Who uses it:** lawyers' clerks preparing briefs, court staff, SMS/email reminder jobs.
Every future `SCHEDULED` hearing with IST time, days from today, court, room, judge and lawyers.

```sql
SELECT starts_at_ist, case_number, court_name, room_no, judge_name
FROM lcms.v_pending_hearings WHERE days_from_today <= 7 ORDER BY starts_at_ist;
```

## 3. `v_daily_cause_list`: the court's daily list

**Who uses it:** every Indian court publishes a *cause list* each day, the ordered list of matters per courtroom. Lawyers check it every morning.
`ROW_NUMBER() OVER (PARTITION BY courtroom, date ORDER BY start)` produces the serial numbers.

```sql
SELECT serial_no, time_ist, case_number, parties, purpose, bench
FROM lcms.v_daily_cause_list
WHERE hearing_date = CURRENT_DATE + 1 AND court_name = 'Kanpur District Court'
ORDER BY room_no, serial_no;
```

## 4. `v_court_workload`: is a court overloaded?

**Who uses it:** High Court administration deciding where to post additional judges.
Judges, open and disposed cases, **open cases per judge**, average age of pending cases, hearings in the next 30 days.

```
 court_name            | judges | open_cases | disposed_cases | open_cases_per_judge | avg_open_case_age_days
 Jaipur District Court |      2 |         10 |              8 |                  5.0 |                    277
 Surat District Court  |      2 |          7 |              9 |                  3.5 |                    409
```
`NULLIF(judges, 0)` avoids division by zero for a court with no judges.

## 5. `v_lawyer_dashboard`: an advocate's practice at a glance

**Who uses it:** individual lawyers, and firm partners allocating new matters.
Total/active/decided cases, cases won, **win rate**, hearings in the next 7 days, next hearing, fees received.

- "Won" = the verdict favours the lawyer's `side`, using the helper `verdict_winner(verdict_type)`: `CONVICTED` and `IN_FAVOUR_OF_PETITIONER` favour the petitioner; `ACQUITTED`, `IN_FAVOUR_OF_RESPONDENT` and `DISMISSED` favour the respondent; `SETTLED` counts for nobody and is excluded from the win-rate denominator.
- `COUNT(DISTINCT …)` because the join to verdicts can repeat rows.

## 6. `v_case_financials`: accounts department

Total paid, outstanding, refunded, overdue invoice count, last payment date per case.

## 7. `v_lawyer_public_directory`: security example

```sql
CREATE VIEW v_lawyer_public_directory WITH (security_barrier) AS
SELECT u.full_name, l.specialisation, l.experience_years, l.bar_council_no
FROM lawyer l JOIN app_user u ON u.user_id = l.lawyer_id WHERE u.is_active;
```
A public "find a lawyer" page gets `GRANT SELECT ON v_lawyer_public_directory TO web_readonly;` and **no** access to `lawyer`, so phone numbers and fee data stay private.
`security_barrier` stops a malicious user-supplied function in a `WHERE` clause from seeing rows the view filters out.

---

## Views vs materialized views vs tables

| | View | Materialized view | Table |
|---|---|---|---|
| Stores data | no | yes (snapshot) | yes |
| Always current | **yes** | only after `REFRESH` | you maintain it |
| Read speed | same as the query | fast, like a table | fast |
| Indexable | no (indexes on base tables are used) | **yes** | yes |
| Use for | operational screens: today's hearings, my cases | heavy analytics that may be hours old | source data |

Everything in this file is operational (a clerk must see a hearing the moment it's booked), so these are normal views. Heavy trend analytics are in `08_materialized_views.sql`.

**Performance note:** a view is not slower than its query. PostgreSQL merges the view definition into your query and can push your `WHERE` filter down into it, so the indexes from `10_indexes.sql` are still used.
