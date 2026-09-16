/* =============================================================================
   File 07 : VIEWS  (live, always up to date - computed at query time)
   -----------------------------------------------------------------------------
   Views hide the joins so that the registry, judges and lawyers can each run a
   one-line query. They always show current data, which is what operational
   screens (today's hearings, my cases) need.

   Explanation of when each is used: docs/06_views.md
   ============================================================================= */
SET search_path TO lcms, public;

-- Which side does a verdict favour?  (used by dashboards and analytics)
CREATE OR REPLACE FUNCTION verdict_winner(p_verdict_type TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN p_verdict_type IN ('CONVICTED','IN_FAVOUR_OF_PETITIONER')             THEN 'PETITIONER'
        WHEN p_verdict_type IN ('ACQUITTED','IN_FAVOUR_OF_RESPONDENT','DISMISSED') THEN 'RESPONDENT'
        ELSE NULL                                                                   -- SETTLED = no winner
    END;
$$;

/* -----------------------------------------------------------------------------
   1. v_active_cases - the registry's main list of running matters
   Replaces v1's stored next_hearing_date with a value derived from hearing.
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_active_cases AS
SELECT
    c.case_id,
    c.case_number,
    c.title,
    c.case_type,
    c.case_status,
    c.priority,
    c.filing_date,
    CURRENT_DATE - c.filing_date                       AS days_pending,
    ct.court_name,
    uj.full_name                                       AS judge_name,
    up.full_name                                       AS petitioner_name,
    c.respondent_name,
    lw.lawyers,
    hs.hearings_held,
    hs.adjournments,
    hs.last_hearing_date,
    hs.next_hearing_at,
    COALESCE(pay.outstanding_amount, 0)                AS outstanding_amount
FROM legal_case c
JOIN court    ct ON ct.court_id = c.court_id
JOIN app_user up ON up.user_id  = c.petitioner_id
LEFT JOIN app_user uj ON uj.user_id = c.judge_id
LEFT JOIN LATERAL (                                    -- lawyers as one readable string
    SELECT string_agg(ul.full_name || ' (' || lower(r.side) || ')', ', ' ORDER BY r.side, ul.full_name) AS lawyers
    FROM represents r JOIN app_user ul ON ul.user_id = r.lawyer_id
    WHERE r.case_id = c.case_id
) lw ON TRUE
LEFT JOIN LATERAL (                                    -- hearing statistics, with FILTER
    SELECT COUNT(*) FILTER (WHERE h.status = 'COMPLETED')                          AS hearings_held,
           COUNT(*) FILTER (WHERE h.status = 'ADJOURNED')                          AS adjournments,
           MAX(h.scheduled_start) FILTER (WHERE h.status = 'COMPLETED')::DATE     AS last_hearing_date,
           MIN(h.scheduled_start) FILTER (WHERE h.status = 'SCHEDULED'
                                            AND h.scheduled_start > now())       AS next_hearing_at
    FROM hearing h WHERE h.case_id = c.case_id
) hs ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(p.amount) AS outstanding_amount
    FROM payment p WHERE p.case_id = c.case_id AND p.status IN ('PENDING','FAILED')
) pay ON TRUE
WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD');

/* -----------------------------------------------------------------------------
   2. v_pending_hearings - every upcoming hearing with everything needed to attend it
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_pending_hearings AS
SELECT
    h.hearing_id,
    h.scheduled_start AT TIME ZONE court_tz()          AS starts_at_ist,
    h.scheduled_end   AT TIME ZONE court_tz()          AS ends_at_ist,
    (h.scheduled_start AT TIME ZONE court_tz())::DATE - CURRENT_DATE AS days_from_today,
    c.case_number,
    c.case_type,
    c.priority,
    h.hearing_no,
    h.purpose,
    ct.court_name,
    cr.room_no,
    uj.full_name                                       AS judge_name,
    (SELECT string_agg(u.full_name, ', ' ORDER BY u.full_name)
     FROM represents r JOIN app_user u ON u.user_id = r.lawyer_id
     WHERE r.case_id = h.case_id)                      AS lawyers
FROM hearing h
JOIN legal_case c  ON c.case_id       = h.case_id
JOIN courtroom  cr ON cr.courtroom_id = h.courtroom_id
JOIN court      ct ON ct.court_id     = cr.court_id
JOIN app_user   uj ON uj.user_id      = h.judge_id
WHERE h.status = 'SCHEDULED'
  AND h.scheduled_start >= now();

/* -----------------------------------------------------------------------------
   3. v_daily_cause_list - the "cause list" every Indian court publishes each day:
   hearings per courtroom in serial order. Filter by date and court.
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_daily_cause_list AS
SELECT
    (h.scheduled_start AT TIME ZONE court_tz())::DATE  AS hearing_date,
    ct.court_name,
    cr.room_no,
    ROW_NUMBER() OVER (PARTITION BY cr.courtroom_id, (h.scheduled_start AT TIME ZONE court_tz())::DATE
                       ORDER BY h.scheduled_start)     AS serial_no,
    to_char(h.scheduled_start AT TIME ZONE court_tz(), 'HH24:MI') AS time_ist,
    c.case_number,
    up.full_name || ' vs ' || c.respondent_name        AS parties,
    h.purpose,
    uj.full_name                                       AS bench,
    h.status
FROM hearing h
JOIN legal_case c  ON c.case_id       = h.case_id
JOIN courtroom  cr ON cr.courtroom_id = h.courtroom_id
JOIN court      ct ON ct.court_id     = cr.court_id
JOIN app_user   uj ON uj.user_id      = h.judge_id
JOIN app_user   up ON up.user_id      = c.petitioner_id
WHERE h.status <> 'CANCELLED';

/* -----------------------------------------------------------------------------
   4. v_court_workload - is any court overloaded?
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_court_workload AS
SELECT
    ct.court_id,
    ct.court_name,
    ct.court_type,
    ct.city,
    (SELECT COUNT(*) FROM judge j WHERE j.court_id = ct.court_id)                        AS judges,
    COUNT(c.case_id) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD'))  AS open_cases,
    COUNT(c.case_id) FILTER (WHERE c.case_status IN ('CLOSED','UNDER_APPEAL'))          AS disposed_cases,
    ROUND(COUNT(c.case_id) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD'))::NUMERIC
          / NULLIF((SELECT COUNT(*) FROM judge j WHERE j.court_id = ct.court_id), 0), 1) AS open_cases_per_judge,
    ROUND(AVG(CURRENT_DATE - c.filing_date)
          FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')))            AS avg_open_case_age_days,
    (SELECT COUNT(*) FROM hearing h JOIN courtroom cr USING (courtroom_id)
     WHERE cr.court_id = ct.court_id AND h.status = 'SCHEDULED'
       AND h.scheduled_start BETWEEN now() AND now() + INTERVAL '30 days')              AS hearings_next_30_days
FROM court ct
LEFT JOIN legal_case c ON c.court_id = ct.court_id
GROUP BY ct.court_id;

/* -----------------------------------------------------------------------------
   5. v_lawyer_dashboard - "my practice at a glance" for each advocate
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_lawyer_dashboard AS
SELECT
    l.lawyer_id,
    u.full_name                                                       AS lawyer_name,
    l.specialisation,
    l.experience_years,
    COUNT(DISTINCT r.case_id)                                         AS total_cases,
    COUNT(DISTINCT r.case_id) FILTER (WHERE c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) AS active_cases,
    COUNT(DISTINCT v.case_id)                                         AS decided_cases,
    COUNT(DISTINCT v.case_id) FILTER (WHERE verdict_winner(v.verdict_type) = r.side)            AS cases_won,
    ROUND(100.0 * COUNT(DISTINCT v.case_id) FILTER (WHERE verdict_winner(v.verdict_type) = r.side)
          / NULLIF(COUNT(DISTINCT v.case_id) FILTER (WHERE verdict_winner(v.verdict_type) IS NOT NULL), 0), 1)
                                                                      AS win_rate_pct,
    (SELECT COUNT(*) FROM represents r2 JOIN hearing h ON h.case_id = r2.case_id
     WHERE r2.lawyer_id = l.lawyer_id AND h.status = 'SCHEDULED'
       AND h.scheduled_start BETWEEN now() AND now() + INTERVAL '7 days')                     AS hearings_next_7_days,
    (SELECT MIN(h.scheduled_start) FROM represents r2 JOIN hearing h ON h.case_id = r2.case_id
     WHERE r2.lawyer_id = l.lawyer_id AND h.status = 'SCHEDULED' AND h.scheduled_start > now()) AS next_hearing_at,
    (SELECT COALESCE(SUM(p.amount), 0) FROM payment p
     WHERE p.lawyer_id = l.lawyer_id AND p.status = 'PAID')                                    AS fees_received
FROM lawyer l
JOIN app_user u        ON u.user_id  = l.lawyer_id
LEFT JOIN represents r ON r.lawyer_id = l.lawyer_id
LEFT JOIN legal_case c ON c.case_id   = r.case_id
LEFT JOIN verdict v    ON v.case_id   = r.case_id
GROUP BY l.lawyer_id, u.full_name;

/* -----------------------------------------------------------------------------
   6. v_case_financials - money per case (accounts department)
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_case_financials AS
SELECT
    c.case_id,
    c.case_number,
    c.case_status,
    COALESCE(SUM(p.amount) FILTER (WHERE p.status = 'PAID'), 0)                          AS total_paid,
    COALESCE(SUM(p.amount) FILTER (WHERE p.status IN ('PENDING','FAILED')), 0)            AS total_outstanding,
    COALESCE(SUM(p.amount) FILTER (WHERE p.status = 'REFUNDED'), 0)                      AS total_refunded,
    COUNT(p.payment_id) FILTER (WHERE p.status = 'PENDING' AND p.due_date < CURRENT_DATE) AS overdue_invoices,
    MAX(p.paid_at)                                                                        AS last_payment_at
FROM legal_case c
LEFT JOIN payment p ON p.case_id = c.case_id
GROUP BY c.case_id;

/* -----------------------------------------------------------------------------
   7. v_lawyer_public_directory - SECURITY example
   Exposes only non-sensitive columns. Grant SELECT on the view (not the table)
   to a read-only role, and phone/fees stay private.
   ----------------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_lawyer_public_directory WITH (security_barrier) AS
SELECT u.full_name, l.specialisation, l.experience_years, l.bar_council_no
FROM lawyer l JOIN app_user u ON u.user_id = l.lawyer_id
WHERE u.is_active;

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

-- Quick look
\echo '--- v_active_cases (top 5 oldest) ---'
SELECT case_number, case_type, priority, days_pending, judge_name, hearings_held, adjournments, next_hearing_at::DATE
FROM v_active_cases ORDER BY days_pending DESC LIMIT 5;

\echo '--- v_pending_hearings (next 5) ---'
SELECT starts_at_ist, case_number, court_name, room_no, judge_name FROM v_pending_hearings ORDER BY starts_at_ist LIMIT 5;

\echo '--- v_court_workload ---'
SELECT court_name, judges, open_cases, disposed_cases, open_cases_per_judge, avg_open_case_age_days, hearings_next_30_days
FROM v_court_workload ORDER BY open_cases DESC;

\echo '--- v_lawyer_dashboard (top 5 by active cases) ---'
SELECT lawyer_name, specialisation, active_cases, decided_cases, cases_won, win_rate_pct, hearings_next_7_days
FROM v_lawyer_dashboard ORDER BY active_cases DESC, lawyer_name LIMIT 5;
