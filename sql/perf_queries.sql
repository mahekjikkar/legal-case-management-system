/* Benchmark queries for 11_performance_lab.sql (included twice: BEFORE / AFTER indexes).
   Variables :lawyer_id :court_id :room_id :cause_date :case_id are set by the lab. */

\echo
\echo ':phase Q1. Lawyer dashboard - my hearings in the next 30 days'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT h.scheduled_start, c.case_number, h.courtroom_id
FROM represents r
JOIN hearing h    ON h.case_id = r.case_id
JOIN legal_case c ON c.case_id = r.case_id
WHERE r.lawyer_id = :lawyer_id
  AND h.status = 'SCHEDULED'
  AND h.scheduled_start BETWEEN now() AND now() + INTERVAL '30 days'
ORDER BY h.scheduled_start;

\echo
\echo ':phase Q2. Pendency list - 50 oldest open cases of one court'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT case_number, filing_date, case_status
FROM legal_case
WHERE court_id = :court_id AND case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
ORDER BY filing_date
LIMIT 50;

\echo
\echo ':phase Q3a. Cause list - one courtroom, one day (BETWEEN on timestamps)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT hearing_id, case_id, scheduled_start
FROM hearing
WHERE courtroom_id = :room_id
  AND scheduled_start >= (:'cause_date'::DATE + TIME '00:00') AT TIME ZONE 'Asia/Kolkata'
  AND scheduled_start <  (:'cause_date'::DATE + TIME '24:00') AT TIME ZONE 'Asia/Kolkata'
ORDER BY scheduled_start;

\echo
\echo ':phase Q3b. Same cause list written with the range operator && -> can use the EXCLUSION constraint GiST index'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT hearing_id, case_id, scheduled_start
FROM hearing
WHERE courtroom_id = :room_id
  AND status IN ('SCHEDULED','COMPLETED')
  AND tstzrange(scheduled_start, scheduled_end, '[)')
      && tstzrange((:'cause_date'::DATE + TIME '00:00') AT TIME ZONE 'Asia/Kolkata',
                   (:'cause_date'::DATE + TIME '24:00') AT TIME ZONE 'Asia/Kolkata', '[)')
ORDER BY scheduled_start;

\echo
\echo ':phase Q4. Case page - hearings of one case in date order'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT hearing_no, scheduled_start, status
FROM hearing
WHERE case_id = :case_id
ORDER BY scheduled_start;

\echo
\echo ':phase Q5. Case page - documents of one case'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT doc_type, file_path FROM document WHERE case_id = :case_id AND NOT is_deleted;

\echo
\echo ':phase Q6. Collections queue - 100 most overdue unpaid invoices'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT payment_id, case_id, amount, due_date
FROM payment
WHERE status = 'PENDING' AND due_date < CURRENT_DATE
ORDER BY due_date
LIMIT 100;

\echo
\echo ':phase Q7. Search people by name prefix (case-insensitive)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT user_id, full_name FROM app_user WHERE lower(full_name) LIKE 'geeta rana 5%';

\echo
\echo ':phase Q8a. Cases filed in March 2025 - NON-sargable (function on the column)'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT COUNT(*) FROM legal_case
WHERE EXTRACT(YEAR FROM filing_date) = 2025 AND EXTRACT(MONTH FROM filing_date) = 3;

\echo
\echo ':phase Q8b. Same question - sargable range predicate'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT COUNT(*) FROM legal_case
WHERE filing_date >= DATE '2025-03-01' AND filing_date < DATE '2025-04-01';

\echo
\echo ':phase Q9. Audit trail - everything changed in one hour'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT COUNT(*) FROM audit_log
WHERE changed_at >= TIMESTAMPTZ '2024-06-01 10:00+05:30' AND changed_at < TIMESTAMPTZ '2024-06-01 11:00+05:30';

\echo
\echo ':phase Q10. Judge workload - open cases per judge in one court'
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT j.judge_id, COUNT(c.case_id) AS open_cases
FROM judge j
LEFT JOIN legal_case c ON c.judge_id = j.judge_id AND c.case_status IN ('FILED','IN_PROGRESS','ON_HOLD')
WHERE j.court_id = :court_id
GROUP BY j.judge_id;
