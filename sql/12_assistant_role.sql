/* =============================================================================
   File 12 : READ-ONLY ROLE FOR THE NATURAL-LANGUAGE QUERY ASSISTANT
   -----------------------------------------------------------------------------
   The query assistant (assistant/) turns English questions into SQL with an LLM.
   LLM output is untrusted input, so the database is the LAST line of defence:
   even if a malicious or buggy query got past the application's SQL checks,
   this role cannot change data, cannot read contact details or the audit log,
   and cannot run for more than a few seconds.

   Run AFTER run_all.sql:
       psql -d legal_cms -v assistant_password='choose-a-password' -f sql/12_assistant_role.sql

   Safe to re-run.  Explained in docs/11_query_assistant.md.
   ============================================================================= */
\set ON_ERROR_STOP on
\if :{?assistant_password}
\else
    \echo 'Pass a password:  -v assistant_password=...'
    \quit
\endif

SET search_path TO lcms, public;

-- 1. The role: can log in, nothing else.
SELECT format('CREATE ROLE lcms_assistant LOGIN PASSWORD %L', :'assistant_password')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lcms_assistant') \gexec
SELECT format('ALTER ROLE lcms_assistant LOGIN PASSWORD %L', :'assistant_password') \gexec

ALTER ROLE lcms_assistant NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 10;

-- 2. Session defaults applied every time it connects.
ALTER ROLE lcms_assistant SET default_transaction_read_only = on;   -- writes fail even if granted
ALTER ROLE lcms_assistant SET statement_timeout = '5s';             -- no runaway queries
ALTER ROLE lcms_assistant SET idle_in_transaction_session_timeout = '10s';
ALTER ROLE lcms_assistant SET search_path = lcms, public;
ALTER ROLE lcms_assistant SET timezone = 'Asia/Kolkata';

-- 3. Start from nothing, then grant only what reporting needs.
REVOKE ALL ON ALL TABLES IN SCHEMA lcms FROM lcms_assistant;
REVOKE CREATE ON SCHEMA public FROM lcms_assistant;
GRANT USAGE ON SCHEMA lcms TO lcms_assistant;

-- Operational tables (no personal contact data in these)
GRANT SELECT ON court, courtroom, legal_case, case_status_transition, represents,
                hearing, verdict, appeal, document, payment, case_history
TO lcms_assistant;

-- People tables: COLUMN-level grants. Names and professional details are
-- visible; e-mail, phone and PIN code are not.
GRANT SELECT (user_id, full_name, is_active)                          ON app_user   TO lcms_assistant;
GRANT SELECT (judge_id, court_id, appointed_on)                       ON judge      TO lcms_assistant;
GRANT SELECT (lawyer_id, bar_council_no, specialisation, experience_years) ON lawyer TO lcms_assistant;
GRANT SELECT (petitioner_id, city, state)                             ON petitioner TO lcms_assistant;

-- Reporting views and materialized views
GRANT SELECT ON v_active_cases, v_pending_hearings, v_daily_cause_list, v_court_workload,
                v_lawyer_dashboard, v_case_financials, v_lawyer_public_directory,
                mv_monthly_case_stats, mv_judge_performance, mv_lawyer_performance,
                mv_court_backlog_trend
TO lcms_assistant;

-- Deliberately NOT granted: audit_log (old/new row images), petitioner_email,
-- petitioner_phone, admin, manages.

\echo 'lcms_assistant ready: read-only, 5 s statement timeout, no contact data, no audit log.'
