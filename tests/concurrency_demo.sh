#!/usr/bin/env bash
# Race-condition demo: two sessions book the same judge at the same moment.
#   Usage:  bash tests/concurrency_demo.sh [database_name]      (default: legal_cms)
# Part 1 uses the real hearing table (EXCLUSION constraint)  -> second booking rejected.
# Part 2 uses a scratch table with a naive "check, then insert" -> double booking happens.
# All test rows are removed at the end.
set -euo pipefail
DB="${1:-legal_cms}"

read -r C1 C2 J R1 R2 < <(psql -X -At -d "$DB" -c "
  SELECT c1.case_id, c2.case_id, c1.judge_id, cr1.courtroom_id, cr2.courtroom_id
  FROM lcms.legal_case c1
  JOIN lcms.legal_case c2 ON c2.judge_id = c1.judge_id AND c2.case_id > c1.case_id
  JOIN lcms.courtroom cr1 ON cr1.court_id = c1.court_id
  JOIN lcms.courtroom cr2 ON cr2.court_id = c1.court_id AND cr2.courtroom_id <> cr1.courtroom_id
  WHERE c1.case_status = 'IN_PROGRESS' AND c2.case_status = 'IN_PROGRESS'
    AND NOT EXISTS (SELECT 1 FROM lcms.represents a JOIN lcms.represents b USING (lawyer_id)
                    WHERE a.case_id = c1.case_id AND b.case_id = c2.case_id)
  LIMIT 1" | tr '|' ' ')
T="lcms.court_time(lcms.next_court_day(current_date, 30), '12:00')"
echo "Judge $J, cases $C1 and $C2, rooms $R1 and $R2"
echo
echo "=== Part 1: EXCLUSION constraint ==="
psql -X -q -d "$DB" <<EOF &
BEGIN;
INSERT INTO lcms.hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end)
VALUES ($C1, NULL, $R1, $J, $T, $T + interval '1 hour');
\echo 'A: inserted, NOT committed yet - holding for 3 seconds'
SELECT pg_sleep(3);
COMMIT;
\echo 'A: committed'
EOF
sleep 1
psql -X -q -d "$DB" <<EOF || true
\echo 'B: inserting same judge, same time, different room... (will wait for A)'
INSERT INTO lcms.hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end)
VALUES ($C2, NULL, $R2, $J, $T, $T + interval '1 hour');
EOF
wait
psql -X -q -d "$DB" -c "DELETE FROM lcms.hearing WHERE case_id = $C1 AND scheduled_start = $T"

echo
echo "=== Part 2: naive check-then-insert (no constraint) ==="
psql -X -q -d "$DB" -c "DROP TABLE IF EXISTS public.naive_booking; CREATE TABLE public.naive_booking (judge_id int, s timestamptz, e timestamptz);"
for S in A B; do
psql -X -q -At -d "$DB" <<EOF &
BEGIN;
SELECT '$S: conflicts found = ' || count(*) FROM public.naive_booking
WHERE judge_id = 1 AND tstzrange(s, e) && tstzrange('2026-10-01 10:00+05:30', '2026-10-01 11:00+05:30');
SELECT pg_sleep(1);
INSERT INTO public.naive_booking VALUES (1, '2026-10-01 10:00+05:30', '2026-10-01 11:00+05:30');
COMMIT;
EOF
done
wait
psql -X -At -d "$DB" -c "SELECT 'Bookings for judge 1 in the same slot: ' || count(*) FROM public.naive_booking"
psql -X -q -d "$DB" -c "DROP TABLE public.naive_booking"
