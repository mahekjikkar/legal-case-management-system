/* =============================================================================
   Legal Case Management System - build everything
   -----------------------------------------------------------------------------
   From the repository root:
       createdb legal_cms
       psql -d legal_cms -f run_all.sql

   Then optionally:
       psql -d legal_cms -f tests/test_business_rules.sql   (51 automated tests)
       psql -d legal_cms -f sql/06_transactions.sql          (transaction demos)
       psql -d legal_cms -f sql/09_analytics.sql             (20 reports)
   ============================================================================= */
\set ON_ERROR_STOP on
\set QUIET on
SET client_min_messages = warning;

-- Convenience for everyone who connects to this database later:
-- tables resolve without the lcms. prefix, and times display in IST.
ALTER DATABASE :"DBNAME" SET search_path TO lcms, public;
ALTER DATABASE :"DBNAME" SET timezone TO 'Asia/Kolkata';
SET timezone TO 'Asia/Kolkata';

\echo '[1/8] schema'
\ir sql/01_schema.sql
\echo '[2/8] constraints'
\ir sql/02_constraints.sql
\echo '[3/8] triggers'
\ir sql/03_triggers.sql
\echo '[4/8] functions & procedures'
\ir sql/04_functions_procedures.sql
\echo '[5/8] seed data (generated through the business logic - takes a few seconds)'
\ir sql/05_seed_data.sql
\echo '[6/8] views'
\ir sql/07_views.sql
\echo '[7/8] materialized views'
\ir sql/08_materialized_views.sql
\echo '[8/8] indexes'
\ir sql/10_indexes.sql

\echo
\echo 'Build complete. Try:'
\echo '  SELECT * FROM lcms.v_pending_hearings ORDER BY starts_at_ist LIMIT 10;'
\echo '  SELECT * FROM lcms.get_case_timeline(1);'
