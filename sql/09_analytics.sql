/* =============================================================================
   File 09 : ANALYTICAL SQL  (reports a legal organisation would actually ask for)
   -----------------------------------------------------------------------------
   Each report lists the SQL techniques it demonstrates.
   Techniques explained in: docs/08_analytical_sql.md and docs/10_advanced_sql_guide.md
   ============================================================================= */
SET search_path TO lcms, public;
\pset null '-'

\echo
\echo '=== R01. Court with the highest pending cases (RANK) ==='
-- Techniques: FILTER, RANK() vs DENSE_RANK(), window over an aggregate
SELECT RANK() OVER (ORDER BY COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) DESC) AS rank,
       ct.court_name,
       COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS pending,
       COUNT(*)                                                                    AS total_cases,
       ROUND(100.0 * COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) / COUNT(*), 1) AS pending_pct
FROM legal_case c JOIN court ct USING (court_id)
GROUP BY ct.court_name
ORDER BY rank
LIMIT 5;

\echo
\echo '=== R02. Judge workload vs the average of their own court (window AVG over PARTITION) ==='
-- Techniques: CTE, AVG() OVER (PARTITION BY), comparing a row with its group
WITH load AS (
    SELECT j.judge_id, u.full_name, ct.court_name,
           COUNT(c.case_id) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS open_cases,
           COUNT(h.hearing_id)                                                            AS upcoming_hearings
    FROM judge j
    JOIN app_user u  ON u.user_id = j.judge_id
    JOIN court ct    ON ct.court_id = j.court_id
    LEFT JOIN legal_case c ON c.judge_id = j.judge_id
    LEFT JOIN hearing h    ON h.case_id = c.case_id AND h.judge_id = j.judge_id
                          AND h.status = 'SCHEDULED' AND h.scheduled_start > now()
    GROUP BY j.judge_id, u.full_name, ct.court_name
)
SELECT court_name, full_name AS judge, open_cases, upcoming_hearings,
       ROUND(AVG(open_cases) OVER (PARTITION BY court_name), 1)            AS court_avg_open,
       open_cases - ROUND(AVG(open_cases) OVER (PARTITION BY court_name), 1) AS diff_from_court_avg
FROM load
WHERE court_name LIKE '%District%'
ORDER BY court_name, open_cases DESC;

\echo
\echo '=== R03. Lawyer workload + busiest lawyer per specialisation (ROW_NUMBER) ==='
-- Techniques: ROW_NUMBER() OVER (PARTITION BY ... ORDER BY ...), "top-N per group"
WITH lw AS (
    SELECT l.specialisation, u.full_name,
           COUNT(*) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS active_cases,
           COUNT(*)                                                                    AS all_cases
    FROM lawyer l
    JOIN app_user u   ON u.user_id = l.lawyer_id
    JOIN represents r ON r.lawyer_id = l.lawyer_id
    JOIN legal_case c ON c.case_id = r.case_id
    GROUP BY l.specialisation, u.full_name
),
ranked AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY specialisation ORDER BY active_cases DESC, all_cases DESC) AS rn
    FROM lw
)
SELECT specialisation, full_name AS busiest_lawyer, active_cases, all_cases
FROM ranked WHERE rn = 1
ORDER BY active_cases DESC;

\echo
\echo '=== R04. Monthly case filings: running total, month-over-month change, 3-month moving average ==='
-- Techniques: generate_series to fill empty months, LAG, SUM() OVER (running), AVG() OVER (ROWS frame)
WITH months AS (
    SELECT generate_series(DATE '2025-01-01', date_trunc('month', CURRENT_DATE)::DATE, INTERVAL '1 month')::DATE AS month
),
filings AS (
    SELECT date_trunc('month', filing_date)::DATE AS month, COUNT(*) AS filed
    FROM legal_case GROUP BY 1
)
SELECT to_char(m.month, 'Mon YYYY')                                             AS month,
       COALESCE(f.filed, 0)                                                     AS filed,
       COALESCE(f.filed, 0) - LAG(COALESCE(f.filed, 0)) OVER (ORDER BY m.month) AS change_vs_prev_month,
       SUM(COALESCE(f.filed, 0)) OVER (ORDER BY m.month)                        AS running_total_since_jan_2025,
       ROUND(AVG(COALESCE(f.filed, 0)) OVER (ORDER BY m.month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS moving_avg_3m
FROM months m LEFT JOIN filings f USING (month)
ORDER BY m.month;

\echo
\echo '=== R05. Average and MEDIAN case duration by case type ==='
-- Techniques: PERCENTILE_CONT (ordered-set aggregate), mean vs median (skew)
SELECT c.case_type,
       COUNT(*)                                                                   AS decided_cases,
       ROUND(AVG(v.verdict_date - c.filing_date))                                 AS avg_days,
       PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY v.verdict_date - c.filing_date) AS median_days,
       MIN(v.verdict_date - c.filing_date)                                        AS fastest,
       MAX(v.verdict_date - c.filing_date)                                        AS slowest
FROM legal_case c JOIN verdict v USING (case_id)
GROUP BY c.case_type
ORDER BY median_days DESC;

\echo
\echo '=== R06. Appeal statistics by court (appeal rate, success rate) ==='
-- Techniques: LEFT JOIN + FILTER, NULLIF to avoid divide-by-zero, COALESCE
SELECT ct.court_name,
       COUNT(DISTINCT v.case_id)                                                   AS verdicts,
       COUNT(DISTINCT a.case_id)                                                   AS appealed_cases,
       ROUND(100.0 * COUNT(DISTINCT a.case_id) / NULLIF(COUNT(DISTINCT v.case_id), 0), 1) AS appeal_rate_pct,
       COUNT(a.appeal_id) FILTER (WHERE a.appeal_status = 'ALLOWED')               AS allowed,
       COUNT(a.appeal_id) FILTER (WHERE a.appeal_status = 'DISMISSED')             AS dismissed,
       COUNT(a.appeal_id) FILTER (WHERE a.appeal_status IN ('FILED','ADMITTED'))   AS pending,
       COALESCE(ROUND(100.0 * COUNT(a.appeal_id) FILTER (WHERE a.appeal_status = 'ALLOWED')
             / NULLIF(COUNT(a.appeal_id) FILTER (WHERE a.appeal_status IN ('ALLOWED','DISMISSED')), 0), 1), 0) AS success_rate_pct
FROM legal_case c
JOIN court ct   ON ct.court_id = c.court_id
JOIN verdict v  ON v.case_id = c.case_id
LEFT JOIN appeal a ON a.case_id = c.case_id AND a.from_court_id = c.court_id
GROUP BY ct.court_name
ORDER BY appeal_rate_pct DESC NULLS LAST;

\echo
\echo '=== R07. Most common case types with share of total and cumulative share (Pareto) ==='
-- Techniques: window SUM() OVER () for grand total, cumulative percentage
SELECT case_type,
       COUNT(*)                                                         AS cases,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)               AS share_pct,
       ROUND(100.0 * SUM(COUNT(*)) OVER (ORDER BY COUNT(*) DESC, case_type)
                   / SUM(COUNT(*)) OVER (), 1)                          AS cumulative_pct
FROM legal_case
GROUP BY case_type
ORDER BY cases DESC, case_type;

\echo
\echo '=== R08. Documents per case, including cases with only the mandatory filings (NTILE buckets) ==='
-- Techniques: LEFT JOIN + COUNT(col) vs COUNT(*), NTILE() quartiles
WITH docs AS (
    SELECT c.case_number, c.case_status,
           COUNT(d.doc_id) FILTER (WHERE NOT d.is_deleted)              AS documents,
           COALESCE(SUM(d.file_size_bytes) FILTER (WHERE NOT d.is_deleted), 0) / 1048576.0 AS total_mb
    FROM legal_case c LEFT JOIN document d USING (case_id)
    GROUP BY c.case_id
)
SELECT NTILE(4) OVER (ORDER BY documents) AS quartile, case_number, case_status, documents, ROUND(total_mb, 2) AS total_mb
FROM docs
ORDER BY documents DESC
LIMIT 8;

\echo
\echo '=== R09. Closed vs active cases per year of filing (ROLLUP gives subtotals + grand total) ==='
-- Techniques: GROUP BY ROLLUP, GROUPING() to label subtotal rows, CASE
SELECT CASE WHEN GROUPING(EXTRACT(YEAR FROM filing_date)) = 1 THEN 'ALL YEARS'
            ELSE EXTRACT(YEAR FROM filing_date)::TEXT END                               AS filing_year,
       CASE WHEN GROUPING(case_status) = 1 THEN '(subtotal)' ELSE case_status END      AS status,
       COUNT(*)                                                                         AS cases
FROM legal_case
GROUP BY ROLLUP (EXTRACT(YEAR FROM filing_date), case_status)
ORDER BY GROUPING(EXTRACT(YEAR FROM filing_date)), EXTRACT(YEAR FROM filing_date), GROUPING(case_status), case_status;

\echo
\echo '=== R10. Case ageing buckets for open cases (the "pendency" report courts publish) ==='
-- Techniques: CASE bucketing, FILTER pivot (rows -> columns)
SELECT ct.court_name,
       COUNT(*) FILTER (WHERE CURRENT_DATE - c.filing_date <  180)                   AS "< 6 months",
       COUNT(*) FILTER (WHERE CURRENT_DATE - c.filing_date BETWEEN 180 AND 364)      AS "6-12 months",
       COUNT(*) FILTER (WHERE CURRENT_DATE - c.filing_date BETWEEN 365 AND 729)      AS "1-2 years",
       COUNT(*) FILTER (WHERE CURRENT_DATE - c.filing_date >= 730)                   AS "2+ years",
       COUNT(*)                                                                      AS total_open
FROM legal_case c JOIN court ct USING (court_id)
WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
GROUP BY ct.court_name
ORDER BY "2+ years" DESC, total_open DESC;

\echo
\echo '=== R11. Cases that fell off the diary: open, but NO upcoming hearing listed (NOT EXISTS) ==='
-- Techniques: NOT EXISTS (anti-join) - stops at the first match and is NULL-safe (unlike NOT IN),
--             correlated scalar subquery, NULLS FIRST
SELECT c.case_number, c.case_status, c.filing_date,
       (SELECT MAX(h.scheduled_start AT TIME ZONE court_tz())::DATE
        FROM hearing h WHERE h.case_id = c.case_id AND h.status = 'COMPLETED')             AS last_heard,
       CURRENT_DATE - (SELECT MAX(h.scheduled_start AT TIME ZONE court_tz())::DATE
                       FROM hearing h WHERE h.case_id = c.case_id AND h.status = 'COMPLETED') AS days_since_heard
FROM legal_case c
WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
  AND NOT EXISTS (SELECT 1 FROM hearing h
                  WHERE h.case_id = c.case_id
                    AND h.status = 'SCHEDULED'
                    AND h.scheduled_start > now())
ORDER BY days_since_heard DESC NULLS FIRST;

\echo
\echo '=== R12. Adjournment analysis: gap between consecutive hearings (LAG over hearings) ==='
-- Techniques: LAG() OVER (PARTITION BY case ORDER BY date), interval maths, aggregating a window result
WITH gaps AS (
    SELECT h.case_id, h.status,
           (h.scheduled_start::DATE - LAG(h.scheduled_start::DATE) OVER (PARTITION BY h.case_id ORDER BY h.scheduled_start)) AS days_since_prev
    FROM hearing h
    WHERE h.status IN ('COMPLETED','ADJOURNED')
)
SELECT c.case_type,
       ROUND(AVG(days_since_prev))                                                  AS avg_gap_days,
       ROUND(100.0 * COUNT(*) FILTER (WHERE g.status = 'ADJOURNED') / COUNT(*), 1)   AS adjourned_pct,
       COUNT(DISTINCT g.case_id)                                                    AS cases
FROM gaps g JOIN legal_case c USING (case_id)
GROUP BY c.case_type
ORDER BY adjourned_pct DESC;

\echo
\echo '=== R13. Most common adjournment reasons ==='
SELECT regexp_replace(outcome_notes, '^Adjourned: ', '') AS reason, COUNT(*) AS times,
       ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1) AS pct
FROM hearing WHERE status = 'ADJOURNED'
GROUP BY 1 ORDER BY times DESC;

\echo
\echo '=== R14. Court hierarchy with every court''s path to the Supreme Court (RECURSIVE CTE) ==='
-- Techniques: WITH RECURSIVE, anchor + recursive member, building a path string, depth
WITH RECURSIVE tree AS (
    SELECT court_id, court_name, court_type, 0 AS depth, court_name::TEXT AS path
    FROM court WHERE parent_court_id IS NULL
    UNION ALL
    SELECT c.court_id, c.court_name, c.court_type, t.depth + 1, t.path || '  >  ' || c.court_name
    FROM court c JOIN tree t ON c.parent_court_id = t.court_id
)
SELECT repeat('    ', depth) || court_name AS hierarchy, court_type, depth
FROM tree
ORDER BY path;

\echo
\echo '=== R15. Appeal journey of each appealed case: court chain District -> High -> Supreme ==='
-- Techniques: string_agg with ORDER BY, ordered aggregation over a sequence of events
SELECT c.case_number,
       (SELECT court_name FROM court WHERE court_id = c.court_id) || '  >  ' ||
       string_agg((SELECT court_name FROM court WHERE court_id = a.to_court_id) || ' [' || a.appeal_status || ']',
                  '  >  ' ORDER BY a.filed_on)                            AS journey,
       c.case_status
FROM legal_case c JOIN appeal a USING (case_id)
GROUP BY c.case_id
ORDER BY c.case_number;

\echo
\echo '=== R16. Petitioners with repeat litigation (HAVING + array_agg) ==='
SELECT u.full_name AS petitioner, COUNT(*) AS cases,
       array_agg(c.case_type ORDER BY c.filing_date) AS case_types,
       MIN(c.filing_date) AS first_filed, MAX(c.filing_date) AS last_filed
FROM legal_case c JOIN app_user u ON u.user_id = c.petitioner_id
GROUP BY u.full_name
HAVING COUNT(*) >= 4
ORDER BY cases DESC, petitioner;

\echo
\echo '=== R17. Lawyers who have never lost a decided case (NOT EXISTS, relational "for all") ==='
SELECT u.full_name, l.specialisation,
       (SELECT COUNT(*) FROM represents r JOIN verdict v USING (case_id) WHERE r.lawyer_id = l.lawyer_id
          AND verdict_winner(v.verdict_type) IS NOT NULL) AS decided_cases
FROM lawyer l JOIN app_user u ON u.user_id = l.lawyer_id
WHERE EXISTS (SELECT 1 FROM represents r JOIN verdict v USING (case_id)
              WHERE r.lawyer_id = l.lawyer_id AND verdict_winner(v.verdict_type) IS NOT NULL)
  AND NOT EXISTS (SELECT 1 FROM represents r JOIN verdict v USING (case_id)
                  WHERE r.lawyer_id = l.lawyer_id
                    AND verdict_winner(v.verdict_type) IS NOT NULL
                    AND verdict_winner(v.verdict_type) <> r.side)
ORDER BY decided_cases DESC;

\echo
\echo '=== R18. Revenue collected per quarter by payment type (date_trunc + pivot) ==='
SELECT to_char(date_trunc('quarter', paid_at AT TIME ZONE court_tz()), 'YYYY "Q"Q')   AS quarter,
       SUM(amount) FILTER (WHERE payment_type = 'COURT_FEE')   AS court_fees,
       SUM(amount) FILTER (WHERE payment_type = 'LAWYER_FEE')  AS lawyer_fees,
       SUM(amount)                                             AS total,
       ROUND(100.0 * (SUM(amount) - LAG(SUM(amount)) OVER (ORDER BY date_trunc('quarter', paid_at AT TIME ZONE court_tz())))
             / NULLIF(LAG(SUM(amount)) OVER (ORDER BY date_trunc('quarter', paid_at AT TIME ZONE court_tz())), 0), 1) AS qoq_growth_pct
FROM payment
WHERE status = 'PAID'
GROUP BY date_trunc('quarter', paid_at AT TIME ZONE court_tz())
ORDER BY 1;

\echo
\echo '=== R19. Busiest hour of the day per court (DISTINCT ON) ==='
-- Techniques: DISTINCT ON (PostgreSQL shortcut for "first row per group", cf. ROW_NUMBER in R03)
SELECT DISTINCT ON (ct.court_name)
       ct.court_name,
       EXTRACT(HOUR FROM h.scheduled_start AT TIME ZONE court_tz()) AS hour_ist,
       COUNT(*) AS hearings
FROM hearing h JOIN courtroom cr USING (courtroom_id) JOIN court ct ON ct.court_id = cr.court_id
WHERE h.status IN ('COMPLETED','SCHEDULED')
GROUP BY ct.court_name, 2
ORDER BY ct.court_name, hearings DESC, hour_ist;

\echo
\echo '=== R20. Case lifecycle funnel: how far do cases get? (cohort by filing year) ==='
WITH stages AS (
    SELECT c.case_id, EXTRACT(YEAR FROM c.filing_date) AS cohort,
           EXISTS (SELECT 1 FROM hearing h WHERE h.case_id = c.case_id AND h.status = 'COMPLETED') AS heard,
           EXISTS (SELECT 1 FROM verdict v WHERE v.case_id = c.case_id)                          AS decided,
           EXISTS (SELECT 1 FROM appeal a  WHERE a.case_id = c.case_id)                          AS appealed
    FROM legal_case c
)
SELECT cohort, COUNT(*) AS filed,
       COUNT(*) FILTER (WHERE heard)    AS reached_hearing,
       COUNT(*) FILTER (WHERE decided)  AS reached_verdict,
       COUNT(*) FILTER (WHERE appealed) AS appealed,
       ROUND(100.0 * COUNT(*) FILTER (WHERE decided) / COUNT(*), 1) AS verdict_pct
FROM stages GROUP BY cohort ORDER BY cohort;
