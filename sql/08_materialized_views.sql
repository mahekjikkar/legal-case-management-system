/* =============================================================================
   File 08 : MATERIALIZED VIEWS  (stored snapshots for heavy analytics)
   -----------------------------------------------------------------------------
   A normal view re-runs its query every time. A MATERIALIZED view runs it once,
   stores the result like a table, and is refreshed on a schedule (e.g. nightly).

   Use them when:  the query is expensive (scans years of hearings),
                   the data may be a few hours old (monthly trends, performance),
                   many people read the same numbers (management dashboards).

   Each has a UNIQUE index -> allows REFRESH MATERIALIZED VIEW CONCURRENTLY,
   which rebuilds without blocking readers.
   Explanation: docs/07_materialized_views.md
   ============================================================================= */
SET search_path TO lcms, public;

DROP MATERIALIZED VIEW IF EXISTS mv_monthly_case_stats;
DROP MATERIALIZED VIEW IF EXISTS mv_judge_performance;
DROP MATERIALIZED VIEW IF EXISTS mv_lawyer_performance;
DROP MATERIALIZED VIEW IF EXISTS mv_court_backlog_trend;

/* -----------------------------------------------------------------------------
   1. mv_monthly_case_stats - filings vs disposals per month, court and case type
   ----------------------------------------------------------------------------- */
CREATE MATERIALIZED VIEW mv_monthly_case_stats AS
WITH months AS (
    SELECT generate_series(date_trunc('month', (SELECT MIN(filing_date) FROM legal_case)),
                           date_trunc('month', CURRENT_DATE), INTERVAL '1 month')::DATE AS month
),
filed AS (
    SELECT date_trunc('month', filing_date)::DATE AS month, court_id, case_type, COUNT(*) AS filed
    FROM legal_case GROUP BY 1, 2, 3
),
disposed AS (
    -- first time each case was closed (appeals re-close; don't double count)
    SELECT date_trunc('month', first_closed)::DATE AS month, court_id, case_type,
           COUNT(*) AS disposed, AVG(first_closed - filing_date) AS avg_days_to_dispose
    FROM (
        SELECT c.case_id, c.court_id, c.case_type, c.filing_date,
               MIN(h.changed_at)::DATE AS first_closed
        FROM legal_case c
        JOIN case_history h ON h.case_id = c.case_id AND h.new_status = 'CLOSED'
        GROUP BY c.case_id
    ) x
    GROUP BY 1, 2, 3
)
SELECT m.month, k.court_id, k.case_type,
       COALESCE(f.filed, 0)             AS cases_filed,
       COALESCE(d.disposed, 0)          AS cases_disposed,
       ROUND(d.avg_days_to_dispose)     AS avg_days_to_dispose
FROM months m
CROSS JOIN (SELECT DISTINCT court_id, case_type FROM legal_case) k
LEFT JOIN filed    f ON f.month = m.month AND f.court_id = k.court_id AND f.case_type = k.case_type
LEFT JOIN disposed d ON d.month = m.month AND d.court_id = k.court_id AND d.case_type = k.case_type
WHERE f.filed IS NOT NULL OR d.disposed IS NOT NULL;

CREATE UNIQUE INDEX uq_mv_monthly_case_stats ON mv_monthly_case_stats (month, court_id, case_type);

/* -----------------------------------------------------------------------------
   2. mv_judge_performance - disposal speed, adjournment rate, appeal reversal rate
   ----------------------------------------------------------------------------- */
CREATE MATERIALIZED VIEW mv_judge_performance AS
SELECT
    j.judge_id,
    u.full_name                                                            AS judge_name,
    ct.court_name,
    COUNT(DISTINCT c.case_id)                                              AS cases_assigned,
    COUNT(DISTINCT c.case_id) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS pending_cases,
    COUNT(DISTINCT v.verdict_id)                                           AS verdicts_delivered,
    ROUND(AVG(v.verdict_date - c.filing_date))                             AS avg_days_to_verdict,
    hs.hearings_conducted,
    hs.adjourned_hearings,
    ROUND(100.0 * hs.adjourned_hearings / NULLIF(hs.hearings_conducted + hs.adjourned_hearings, 0), 1) AS adjournment_rate_pct,
    COUNT(DISTINCT a.appeal_id) FILTER (WHERE a.appeal_status IN ('ALLOWED','DISMISSED'))              AS appeals_decided,
    COUNT(DISTINCT a.appeal_id) FILTER (WHERE a.appeal_status = 'ALLOWED')                             AS verdicts_reversed,
    ROUND(100.0 * COUNT(DISTINCT a.appeal_id) FILTER (WHERE a.appeal_status = 'ALLOWED')
          / NULLIF(COUNT(DISTINCT a.appeal_id) FILTER (WHERE a.appeal_status IN ('ALLOWED','DISMISSED')), 0), 1)
                                                                           AS reversal_rate_pct,
    now()                                                                  AS refreshed_at
FROM judge j
JOIN app_user u ON u.user_id = j.judge_id
JOIN court ct   ON ct.court_id = j.court_id
LEFT JOIN legal_case c ON c.judge_id = j.judge_id
LEFT JOIN verdict v    ON v.case_id = c.case_id
LEFT JOIN appeal a     ON a.case_id = c.case_id AND a.from_court_id = c.court_id
LEFT JOIN LATERAL (
    SELECT COUNT(*) FILTER (WHERE h.status = 'COMPLETED') AS hearings_conducted,
           COUNT(*) FILTER (WHERE h.status = 'ADJOURNED') AS adjourned_hearings
    FROM hearing h WHERE h.judge_id = j.judge_id
) hs ON TRUE
GROUP BY j.judge_id, u.full_name, ct.court_name, hs.hearings_conducted, hs.adjourned_hearings;

CREATE UNIQUE INDEX uq_mv_judge_performance ON mv_judge_performance (judge_id);

/* -----------------------------------------------------------------------------
   3. mv_lawyer_performance - win rate by specialisation and case type
   ----------------------------------------------------------------------------- */
CREATE MATERIALIZED VIEW mv_lawyer_performance AS
SELECT
    l.lawyer_id,
    u.full_name                                                          AS lawyer_name,
    l.specialisation,
    c.case_type,
    COUNT(*)                                                             AS cases,
    COUNT(v.verdict_id)                                                  AS decided,
    COUNT(*) FILTER (WHERE verdict_winner(v.verdict_type) = r.side)      AS won,
    COUNT(*) FILTER (WHERE verdict_winner(v.verdict_type) IS NOT NULL
                       AND verdict_winner(v.verdict_type) <> r.side)     AS lost,
    ROUND(AVG(v.verdict_date - c.filing_date))                           AS avg_days_to_verdict
FROM represents r
JOIN lawyer l     ON l.lawyer_id = r.lawyer_id
JOIN app_user u   ON u.user_id   = l.lawyer_id
JOIN legal_case c ON c.case_id   = r.case_id
LEFT JOIN verdict v ON v.case_id = c.case_id
GROUP BY l.lawyer_id, u.full_name, l.specialisation, c.case_type;

CREATE UNIQUE INDEX uq_mv_lawyer_performance ON mv_lawyer_performance (lawyer_id, case_type);

/* -----------------------------------------------------------------------------
   4. mv_court_backlog_trend - open cases at the END of every month, per court
   (a "point-in-time" question that is very expensive to answer live)
   ----------------------------------------------------------------------------- */
CREATE MATERIALIZED VIEW mv_court_backlog_trend AS
WITH month_ends AS (
    SELECT (generate_series(date_trunc('month', DATE '2023-01-01'),
                            date_trunc('month', CURRENT_DATE), INTERVAL '1 month')
            + INTERVAL '1 month' - INTERVAL '1 day')::DATE AS month_end
),
first_close AS (
    SELECT case_id, MIN(changed_at)::DATE AS closed_on
    FROM case_history WHERE new_status = 'CLOSED' GROUP BY case_id
)
SELECT me.month_end, c.court_id,
       COUNT(*) AS open_cases_at_month_end
FROM month_ends me
JOIN legal_case c       ON c.filing_date <= me.month_end
LEFT JOIN first_close f ON f.case_id = c.case_id
WHERE f.closed_on IS NULL OR f.closed_on > me.month_end
GROUP BY me.month_end, c.court_id;

CREATE UNIQUE INDEX uq_mv_court_backlog_trend ON mv_court_backlog_trend (month_end, court_id);

/* -----------------------------------------------------------------------------
   REFRESH PROCEDURE
   CONCURRENTLY: readers keep seeing the old snapshot while the new one is built.
   COMMIT after each view: this PROCEDURE controls its own transactions, so a
   failure in the last view doesn't throw away the first three refreshes, and
   locks are released early. (Must be called outside BEGIN...COMMIT.)
   Schedule nightly with cron / pg_cron:
       SELECT cron.schedule('refresh-lcms', '30 1 * * *', 'CALL lcms.refresh_analytics()');
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE PROCEDURE refresh_analytics()
LANGUAGE plpgsql AS $$
DECLARE
    v_mv    TEXT;
    v_start TIMESTAMPTZ;
BEGIN
    FOREACH v_mv IN ARRAY ARRAY['mv_monthly_case_stats','mv_judge_performance',
                                'mv_lawyer_performance','mv_court_backlog_trend'] LOOP
        v_start := clock_timestamp();
        EXECUTE format('REFRESH MATERIALIZED VIEW CONCURRENTLY lcms.%I', v_mv);
        COMMIT;
        RAISE NOTICE 'refreshed % in % ms', v_mv,
                     round(EXTRACT(EPOCH FROM clock_timestamp() - v_start) * 1000, 1);
    END LOOP;
END;
$$;

/* -----------------------------------------------------------------------------
   Pin search_path on every function/procedure in the schema.
   Without this, triggers and functions only work when the CALLER's search_path
   happens to include lcms (found by a two-session test that connected with
   default settings: "function court_tz() does not exist"). Pinning also blocks
   search_path hijacking, a known PostgreSQL security issue.
   Safe to re-run; later files repeat it for the functions they add.
   ----------------------------------------------------------------------------- */
DO $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT p.oid::regprocedure AS sig, p.prokind
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'lcms'
               -- procedures that COMMIT cannot have a SET clause (PostgreSQL rule);
               -- refresh_analytics() schema-qualifies its objects instead
               AND p.proname <> 'refresh_analytics' LOOP
        EXECUTE format('ALTER %s %s SET search_path = lcms, public',
                       CASE r.prokind WHEN 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, r.sig);
    END LOOP;
END $$;

\echo '--- mv_judge_performance (top 6 by verdicts) ---'
SELECT judge_name, court_name, pending_cases, verdicts_delivered, avg_days_to_verdict,
       adjournment_rate_pct, appeals_decided, reversal_rate_pct
FROM mv_judge_performance ORDER BY verdicts_delivered DESC LIMIT 6;

\echo '--- mv_court_backlog_trend (last 4 month-ends, all courts) ---'
SELECT month_end, SUM(open_cases_at_month_end) AS open_cases_all_courts
FROM mv_court_backlog_trend GROUP BY month_end ORDER BY month_end DESC LIMIT 4;
