/* =============================================================================
   File 11 : PERFORMANCE LAB  (EXPLAIN ANALYZE before vs after indexing)
   -----------------------------------------------------------------------------
   Run in a SEPARATE, empty database (it rebuilds the schema and loads ~4M rows):

       createdb legal_cms_perf
       psql -d legal_cms_perf -f sql/11_performance_lab.sql > perf_results.txt

   Takes a few minutes. Steps:
     1. build schema (files 01-04, no indexes from 10)
     2. bulk-generate data (triggers switched off - see note)
     3. run 8 benchmark queries          -> BEFORE
     4. create indexes (file 10)
     5. run the same 8 queries           -> AFTER
     6. report index sizes

   Explanation of every plan: docs/09_indexing_and_performance.md
   ============================================================================= */
\set ON_ERROR_STOP on
\ir 01_schema.sql
\ir 02_constraints.sql
\ir 03_triggers.sql
\ir 04_functions_procedures.sql
SET search_path TO lcms, public;
SET client_min_messages = warning;
\timing on

/* =============================================================================
   BULK DATA
   Row-by-row trigger validation is right for live data but slow for millions of
   synthetic rows, so USER triggers are disabled during the load. Constraints -
   PK, FK, CHECK and the EXCLUDE no-double-booking rules - are still enforced,
   so the generator must (and does) produce valid, non-overlapping data.
   ============================================================================= */
ALTER TABLE legal_case DISABLE TRIGGER USER;
ALTER TABLE hearing    DISABLE TRIGGER USER;
ALTER TABLE represents DISABLE TRIGGER USER;
ALTER TABLE document   DISABLE TRIGGER USER;
ALTER TABLE payment    DISABLE TRIGGER USER;

-- Scale knobs
\set n_courts 60
\set rooms_per_court 4
\set cases_per_court 4000
\set n_lawyers 3000
\set n_petitioners 100000
\set n_hearings 1000000

-- Courts: 1 Supreme, 5 High, 60 District
INSERT INTO court (court_id, court_name, court_type, city, state, parent_court_id)
VALUES (1, 'Supreme Court', 'Supreme Court', 'New Delhi', 'Delhi', NULL);
INSERT INTO court (court_id, court_name, court_type, city, state, parent_court_id)
SELECT 1 + g, 'High Court ' || g, 'High Court', 'City ' || g, 'State ' || g, 1 FROM generate_series(1, 5) g;
INSERT INTO court (court_id, court_name, court_type, city, state, parent_court_id)
SELECT 6 + g, 'District Court ' || g, 'District Court', 'District ' || g, 'State ' || (1 + g % 5), 2 + g % 5
FROM generate_series(1, :n_courts) g;                                       -- court_id 7..66

-- Courtrooms: room k of court c gets id (c-7)*4 + k  (1..240)
INSERT INTO courtroom (courtroom_id, court_id, room_no)
SELECT (c - 7) * :rooms_per_court + k, c, 'CR-' || k
FROM generate_series(7, 6 + :n_courts) c, generate_series(1, :rooms_per_court) k;

-- Users: judges 10001.., lawyers 20001.., petitioners 100001..
INSERT INTO app_user (user_id, full_name) OVERRIDING SYSTEM VALUE
SELECT 10000 + g, 'Judge ' || g FROM generate_series(1, :n_courts * :rooms_per_court) g
UNION ALL
SELECT 20000 + g, 'Advocate ' || g FROM generate_series(1, :n_lawyers) g
UNION ALL
SELECT 100000 + g, (ARRAY['Rajesh','Sunita','Mohit','Kiran','Asha','Farhan','Geeta','Hemant'])[1 + g % 8]
                   || ' ' || (ARRAY['Gupta','Shah','Yadav','Reddy','Rana'])[1 + (g / 8) % 5] || ' ' || g
FROM generate_series(1, :n_petitioners) g;

-- One judge per courtroom: judge 10000+r sits in the court of room r
INSERT INTO judge (judge_id, court_id, email)
SELECT 10000 + r, 7 + (r - 1) / :rooms_per_court, 'judge' || r || '@courts.gov.in'
FROM generate_series(1, :n_courts * :rooms_per_court) r;

INSERT INTO lawyer (lawyer_id, bar_council_no, specialisation, experience_years, email, phone_no)
SELECT 20000 + g, 'BAR/' || g,
       (ARRAY['Civil Law','Criminal Law','Family Law','Property Law','Corporate Law'])[1 + g % 5],
       g % 40, 'adv' || g || '@law.in', (9000000000 + g)::TEXT
FROM generate_series(1, :n_lawyers) g;

INSERT INTO petitioner (petitioner_id, city, state, pincode)
SELECT 100000 + g, 'City', 'State', (110000 + g % 800000)::TEXT FROM generate_series(1, :n_petitioners) g;

-- Cases: case i belongs to court 7 + (i % 60), judge = one of that court's 4 judges
INSERT INTO legal_case (case_id, case_number, title, case_type, case_status, priority, filing_date,
                        closed_date, closure_reason, petitioner_id, respondent_name, court_id, judge_id)
SELECT i,
       'PERF/' || i,
       'Case ' || i,
       (ARRAY['Civil','Criminal','Family','Property','Contract','Corporate'])[1 + i % 6],
       st,
       (ARRAY['LOW','NORMAL','NORMAL','HIGH'])[1 + i % 4],
       fd,
       CASE WHEN st IN ('CLOSED','UNDER_APPEAL') THEN LEAST(fd + 30 + i % 700, CURRENT_DATE) END,
       CASE WHEN st IN ('CLOSED','UNDER_APPEAL') THEN 'VERDICT' END,
       100001 + (i * 7919) % :n_petitioners,
       'Respondent ' || i,
       7 + i % :n_courts,
       10000 + (i % :n_courts) * :rooms_per_court + 1 + (i / :n_courts) % :rooms_per_court
FROM (
    SELECT i,
           DATE '2020-01-01' + (i * 2654435761 % (CURRENT_DATE - DATE '2020-01-01'))::INT AS fd,
           CASE WHEN i % 100 < 65 THEN 'CLOSED' WHEN i % 100 < 70 THEN 'UNDER_APPEAL'
                WHEN i % 100 < 95 THEN 'IN_PROGRESS' WHEN i % 100 < 98 THEN 'FILED' ELSE 'ON_HOLD' END AS st
    FROM generate_series(1, :n_courts * :cases_per_court) i
) x;

-- Two lawyers per case (always different)
INSERT INTO represents (case_id, lawyer_id, side)
SELECT i, 20001 + (i * 31) % :n_lawyers, 'PETITIONER' FROM generate_series(1, :n_courts * :cases_per_court) i
UNION ALL
SELECT i, 20001 + ((i * 31) % :n_lawyers + 1 + i % (:n_lawyers - 1)) % :n_lawyers, 'RESPONDENT'
FROM generate_series(1, :n_courts * :cases_per_court) i;

-- Working days (no Sundays) used as the hearing calendar
CREATE TEMP TABLE work_day AS
SELECT ROW_NUMBER() OVER (ORDER BY d) - 1 AS n, d::DATE AS d
FROM generate_series(DATE '2023-01-02', DATE '2027-12-31', INTERVAL '1 day') d
WHERE EXTRACT(ISODOW FROM d) <> 7;

/* Hearings without double-booking, by construction:
   hearing i -> room r = i % 240 (and that room's own judge)
             -> slot   s = 2 * (i / 240)   (unique per room)
             -> day = s / 7, hour = 10 + s % 7
   The case is picked from the cases of the room's court.                      */
INSERT INTO hearing (hearing_id, case_id, hearing_no, courtroom_id, judge_id,
                     scheduled_start, scheduled_end, status)
SELECT i + 1,
       case_id,
       i + 1,
       r + 1,
       10001 + r,
       ts,
       ts + INTERVAL '1 hour',
       CASE WHEN ts > now() THEN 'SCHEDULED' WHEN i % 5 = 0 THEN 'ADJOURNED' ELSE 'COMPLETED' END
FROM (
    SELECT i,
           i % 240 AS r,
           -- a case of this room's court: case ids of court c are c-7 (mod 60)
           -- court index c = r/4; cases of court c are c + 60k; choosing k = 4m + r%4 also makes
           -- the case's assigned judge equal to this room's judge (see the case INSERT above)
           (i % 240) / 4 + 60 * (4 * (1 + (i::BIGINT * 7919) % 999) + (i % 240) % 4) AS case_id,
           ((w.d + (TIME '10:00' + (s % 7) * INTERVAL '1 hour')) AT TIME ZONE 'Asia/Kolkata') AS ts
    FROM (SELECT i, 2 * (i / 240) AS s FROM generate_series(0, :n_hearings - 1) i) g
    JOIN work_day w ON w.n = g.s / 7
) x;

INSERT INTO document (case_id, doc_type, file_path, file_size_bytes, uploaded_at)
SELECT i, (ARRAY['Petition','Evidence'])[k], '/perf/' || i || '/' || k || '.pdf', 100000 + i % 900000,
       TIMESTAMPTZ '2020-01-01' + (i * 37 % 2000) * INTERVAL '1 day'
FROM generate_series(1, :n_courts * :cases_per_court) i, generate_series(1, 2) k;

INSERT INTO payment (case_id, payer_id, payment_type, amount, status, payment_method, transaction_ref, paid_at, due_date)
SELECT i, 100001 + (i * 7919) % :n_petitioners, 'COURT_FEE', 500 + i % 5000,
       CASE WHEN i % 10 = 0 THEN 'PENDING' ELSE 'PAID' END,
       CASE WHEN i % 10 = 0 THEN NULL ELSE 'UPI' END,
       CASE WHEN i % 10 = 0 THEN NULL ELSE 'PERF-' || i END,
       CASE WHEN i % 10 = 0 THEN NULL ELSE TIMESTAMPTZ '2020-01-15' + (i % 2000) * INTERVAL '1 day' END,
       DATE '2020-01-15' + i % 2400
FROM generate_series(1, :n_courts * :cases_per_court) i;

-- Append-only audit trail: 1.5M rows in time order (ideal for BRIN)
INSERT INTO audit_log (table_name, operation, row_pk, new_data, changed_at)
SELECT (ARRAY['legal_case','hearing','payment'])[1 + g % 3], 'U', (g % 240000)::TEXT, '{"k":1}'::JSONB,
       TIMESTAMPTZ '2023-01-01' + g * INTERVAL '1 minute'
FROM generate_series(1, 1500000) g;

ALTER TABLE legal_case ENABLE TRIGGER USER;
ALTER TABLE hearing    ENABLE TRIGGER USER;
ALTER TABLE represents ENABLE TRIGGER USER;
ALTER TABLE document   ENABLE TRIGGER USER;
ALTER TABLE payment    ENABLE TRIGGER USER;

VACUUM ANALYZE;

SELECT relname AS table_name, n_live_tup AS rows, pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables WHERE schemaname = 'lcms' ORDER BY n_live_tup DESC;

-- Parameters for the benchmark queries
SELECT 20077 AS lawyer_id, 23 AS court_id, 57 AS room_id,
       (SELECT d FROM work_day WHERE d > CURRENT_DATE ORDER BY d LIMIT 1) + 0 AS cause_date,
       (SELECT case_id FROM hearing WHERE case_id > 100000 GROUP BY case_id ORDER BY COUNT(*) DESC, case_id LIMIT 1) AS case_id
\gset

SET jit = off;   -- keep timings about the plan, not JIT compilation (see doc)

/* =============================================================================
   BENCHMARK QUERIES  (run twice: BEFORE and AFTER indexes)
   ============================================================================= */
\echo
\echo '################################  BEFORE INDEXES  ################################'
\set phase BEFORE
\ir perf_queries.sql

\echo
\echo '################################  CREATING INDEXES  ##############################'
\ir 10_indexes.sql

\echo
\echo '################################  AFTER INDEXES  #################################'
\set phase AFTER
\ir perf_queries.sql

\echo
\echo '=== Index sizes: B-tree vs BRIN on the same 1.5M-row audit_log.changed_at column ==='
CREATE INDEX btree_audit_log_changed_at_compare ON audit_log (changed_at);
SELECT indexrelname AS index_name, pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE schemaname = 'lcms'
  AND indexrelname IN ('brin_audit_log_changed_at', 'btree_audit_log_changed_at_compare',
                       'idx_case_open_by_court_filing', 'idx_case_filing_date',
                       'idx_hearing_upcoming', 'idx_hearing_room_start')
ORDER BY pg_relation_size(indexrelid) DESC;
DROP INDEX btree_audit_log_changed_at_compare;

\echo
\echo '=== Write cost of indexes: insert the same 200,000 rows into a table without / with 4 secondary indexes ==='
CREATE TEMP TABLE hearing_src   AS SELECT * FROM hearing ORDER BY hearing_id DESC LIMIT 200000;
CREATE TEMP TABLE hearing_noidx AS SELECT * FROM hearing LIMIT 0;
CREATE TEMP TABLE hearing_idx   AS SELECT * FROM hearing LIMIT 0;
CREATE INDEX ON hearing_idx (case_id, scheduled_start) INCLUDE (status);
CREATE INDEX ON hearing_idx (courtroom_id, scheduled_start);
CREATE INDEX ON hearing_idx (judge_id, scheduled_start);
CREATE INDEX ON hearing_idx (scheduled_start) WHERE status = 'SCHEDULED';
\echo 'without secondary indexes:'
INSERT INTO hearing_noidx SELECT * FROM hearing_src;
\echo 'with 4 secondary indexes:'
INSERT INTO hearing_idx   SELECT * FROM hearing_src;
