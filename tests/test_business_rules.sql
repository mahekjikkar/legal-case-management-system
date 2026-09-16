/* =============================================================================
   AUTOMATED TESTS FOR CONSTRAINTS, TRIGGERS AND PROCEDURES
   -----------------------------------------------------------------------------
   Run AFTER the database is built:
       psql -d legal_cms -f tests/test_business_rules.sql

   - Creates its OWN fixture data (new courts, judges, lawyers, cases), so the
     results don't depend on the random seed data.
   - Everything runs inside BEGIN ... ROLLBACK: the database is unchanged afterwards.
   - Each test either expects an error (and checks the message) or asserts a
     condition. The final SELECT prints PASS/FAIL for every test.
   ============================================================================= */
\set ON_ERROR_STOP on
SET client_min_messages = warning;
BEGIN;
SET LOCAL search_path TO lcms, public;

CREATE TEMP TABLE test_result (
    test_no  SERIAL,
    name     TEXT,
    result   TEXT,
    detail   TEXT
) ON COMMIT DROP;

-- Run a statement that SHOULD fail; PASS if the error message contains p_expect.
-- The EXCEPTION block acts as a savepoint, so the failed statement leaves no trace.
CREATE FUNCTION pg_temp.expect_error(p_name TEXT, p_sql TEXT, p_expect TEXT) RETURNS VOID
LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        EXECUTE p_sql;
        INSERT INTO test_result (name, result, detail) VALUES (p_name, 'FAIL', 'statement succeeded but should have failed');
        RETURN;
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM ILIKE '%' || p_expect || '%' THEN
            INSERT INTO test_result (name, result, detail) VALUES (p_name, 'PASS', SQLERRM);
        ELSE
            INSERT INTO test_result (name, result, detail) VALUES (p_name, 'FAIL', 'unexpected error: ' || SQLERRM);
        END IF;
    END;
END;
$$;

CREATE FUNCTION pg_temp.expect_true(p_name TEXT, p_condition BOOLEAN, p_detail TEXT DEFAULT NULL) RETURNS VOID
LANGUAGE sql AS $$
    INSERT INTO test_result (name, result, detail)
    VALUES (p_name, CASE WHEN p_condition THEN 'PASS' ELSE 'FAIL' END, p_detail);
$$;

DO $$
DECLARE
    -- fixture ids
    hc INT; dc INT; dc2 INT; r1 INT; r2 INT;
    j1 INT := 9001; j2 INT := 9002; j_other INT := 9003;
    l1 INT := 9101; l2 INT := 9102; l3 INT := 9103; l4 INT := 9104; l5 INT := 9105;
    pet INT := 9201;
    case_a INT; case_b INT; case_c INT; case_d INT; case_e INT; case_old INT; case_w INT;
    h_a INT; h_past INT; h_past_b INT; h_c INT; h_tmp INT;
    fee INT; ap INT;
    d1 DATE := next_court_day(CURRENT_DATE, 2);          -- a working day in the near future
    t10 TIMESTAMPTZ; t11 TIMESTAMPTZ;
    v_int INT; v_txt TEXT;
BEGIN
    PERFORM set_config('app.current_user_id', '1000', true);
    t10 := court_time(d1, TIME '10:00');
    t11 := court_time(d1, TIME '11:00');

    /* ------------------------------------------------------------ fixtures */
    INSERT INTO court (court_name, court_type, city, state, parent_court_id)
    VALUES ('Test High Court', 'High Court', 'Testpur', 'Test State', 1) RETURNING court_id INTO hc;
    INSERT INTO court (court_name, court_type, city, state, parent_court_id)
    VALUES ('Test District Court', 'District Court', 'Testpur', 'Test State', hc) RETURNING court_id INTO dc;
    INSERT INTO court (court_name, court_type, city, state, parent_court_id)
    VALUES ('Other District Court', 'District Court', 'Otherpur', 'Test State', hc) RETURNING court_id INTO dc2;
    INSERT INTO courtroom (court_id, room_no) VALUES (dc, 'T-1') RETURNING courtroom_id INTO r1;
    INSERT INTO courtroom (court_id, room_no) VALUES (dc, 'T-2') RETURNING courtroom_id INTO r2;

    INSERT INTO app_user (user_id, full_name) OVERRIDING SYSTEM VALUE VALUES
        (j1, 'Test Judge One'), (j2, 'Test Judge Two'), (j_other, 'Judge Elsewhere'),
        (l1, 'Lawyer One'), (l2, 'Lawyer Two'), (l3, 'Lawyer Three'), (l4, 'Lawyer Four'), (l5, 'Lawyer Five'),
        (pet, 'Test Petitioner');
    INSERT INTO judge (judge_id, court_id, email) VALUES
        (j1, dc, 'j1@test.in'), (j2, dc, 'j2@test.in'), (j_other, dc2, 'j3@test.in');
    INSERT INTO lawyer (lawyer_id, bar_council_no, specialisation, experience_years, email, phone_no)
    SELECT id, 'TST/' || id, 'Civil Law', 5, 'l' || id || '@test.in', '9' || lpad(id::TEXT, 9, '0')
    FROM unnest(ARRAY[l1, l2, l3, l4, l5]) AS id;
    INSERT INTO petitioner (petitioner_id, city, state, pincode) VALUES (pet, 'Testpur', 'Test State', '400001');

    SELECT case_id INTO case_a FROM register_case('Test A', 'Civil', pet, 'Resp A', dc, l1, p_judge_id => j1, p_filing_date => CURRENT_DATE - 200);
    SELECT case_id INTO case_b FROM register_case('Test B', 'Civil', pet, 'Resp B', dc, l2, p_judge_id => j1, p_filing_date => CURRENT_DATE - 200);
    SELECT case_id INTO case_c FROM register_case('Test C', 'Civil', pet, 'Resp C', dc, l3, p_judge_id => j2, p_filing_date => CURRENT_DATE - 200);
    SELECT case_id INTO case_d FROM register_case('Test D', 'Civil', pet, 'Resp D', dc, l1, p_judge_id => j2, p_filing_date => CURRENT_DATE - 200);

    /* ======================================================= 1. CONSTRAINTS */
    PERFORM pg_temp.expect_error('C01 lawyer phone format',
        format($q$UPDATE lcms.lawyer SET phone_no = '12345' WHERE lawyer_id = %s$q$, l1), 'chk_lawyer_phone');

    PERFORM pg_temp.expect_error('C02 closed case needs closed_date + reason',
        format($q$UPDATE lcms.legal_case SET case_status = 'CLOSED' WHERE case_id = %s$q$, case_a), 'chk_case_closure_consistency');

    PERFORM pg_temp.expect_error('C03 payment amount must be positive',
        format($q$INSERT INTO lcms.payment (case_id, payer_id, payment_type, amount) VALUES (%s, %s, 'FINE', -10)$q$, case_a, pet),
        'chk_payment_amount');

    PERFORM pg_temp.expect_error('C04 lawyer fee only to a lawyer on the case',
        format($q$INSERT INTO lcms.payment (case_id, payer_id, lawyer_id, payment_type, amount) VALUES (%s, %s, %s, 'LAWYER_FEE', 1000)$q$, case_a, pet, l5),
        'fk_payment_lawyer_on_case');

    PERFORM pg_temp.expect_error('C05 hearing must end after it starts',
        format($q$INSERT INTO lcms.hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end)
                  VALUES (%s, 99, %s, %s, %L, %L)$q$, case_a, r1, j1, t11, t10), 'chk_hearing_time_order');

    PERFORM pg_temp.expect_error('C06 one lawyer cannot appear for both sides',
        format($q$INSERT INTO lcms.represents (case_id, lawyer_id, side) VALUES (%s, %s, 'RESPONDENT')$q$, case_a, l1),
        'represents_pkey');

    /* ============================================= 2. SCHEDULING RULES */
    PERFORM pg_temp.expect_error('S01 no hearings on Sunday',
        format($q$SELECT lcms.schedule_hearing(%s, %L)$q$, case_a,
               court_time(CURRENT_DATE + (7 - EXTRACT(ISODOW FROM CURRENT_DATE)::INT) + 7, TIME '10:00')), 'Sunday');

    PERFORM pg_temp.expect_error('S02 only within court hours',
        format($q$SELECT lcms.schedule_hearing(%s, %L)$q$, case_a, court_time(d1, TIME '19:00')), 'court hours');

    PERFORM pg_temp.expect_error('S03 cannot schedule in the past',
        format($q$SELECT lcms.schedule_hearing(%s, %L)$q$, case_a, court_time(CURRENT_DATE - 3, TIME '10:00')), 'past');

    h_a := schedule_hearing(case_a, t10, INTERVAL '1 hour', r1, 'Test hearing');
    SELECT case_status INTO v_txt FROM legal_case WHERE case_id = case_a;
    PERFORM pg_temp.expect_true('S04 first hearing moves case FILED -> IN_PROGRESS', v_txt = 'IN_PROGRESS', v_txt);

    SELECT hearing_no INTO v_int FROM hearing WHERE hearing_id = h_a;
    PERFORM pg_temp.expect_true('S05 hearing_no auto-numbered per case', v_int = 1, 'hearing_no=' || v_int);

    -- case_b has the same judge (j1): same time in another room must fail
    PERFORM pg_temp.expect_error('S06 judge double-booking (procedure pre-check)',
        format($q$SELECT lcms.schedule_hearing(%s, %L, '1 hour', %s)$q$, case_b, t10, r2), 'already hearing');

    PERFORM pg_temp.expect_error('S07 judge double-booking (exclusion constraint, direct INSERT)',
        format($q$INSERT INTO lcms.hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end)
                  VALUES (%s, NULL, %s, %s, %L, %L)$q$, case_b, r2, j1, t10 + INTERVAL '30 minutes', t11 + INTERVAL '30 minutes'),
        'excl_judge_no_double_booking');

    PERFORM pg_temp.expect_true('S08 back-to-back hearings are allowed ([) ranges)',
        schedule_hearing(case_b, t11, INTERVAL '1 hour', r1) IS NOT NULL);

    -- case_c: different judge (j2) and lawyer, but same room r1 at 10:00
    PERFORM pg_temp.expect_error('S09 courtroom double-booking',
        format($q$SELECT lcms.schedule_hearing(%s, %L, '1 hour', %s)$q$, case_c, t10, r1), 'excl_courtroom_no_double_booking');

    -- case_d: judge j2, room r2 both free, but lawyer l1 is in case_a at 10:00
    PERFORM pg_temp.expect_error('S10 lawyer double-booking',
        format($q$SELECT lcms.schedule_hearing(%s, %L, '1 hour', %s)$q$, case_d, t10, r2), 'Lawyer');

    -- case_c (judge j2, lawyer l3) at 11:00 in room 2; case_d (judge j2) at 15:00 in room 2
    h_c   := schedule_hearing(case_c, court_time(d1, TIME '11:00'), INTERVAL '1 hour', r2);
    h_tmp := schedule_hearing(case_d, court_time(d1, TIME '15:00'), INTERVAL '1 hour', r2);
    -- lawyer l2 already appears in case_b at 11:00 -> cannot be added to case_c (also 11:00)
    PERFORM pg_temp.expect_error('S11 lawyer cannot join a case whose hearing clashes with their diary',
        format($q$INSERT INTO lcms.represents (case_id, lawyer_id, side) VALUES (%s, %s, 'RESPONDENT')$q$, case_c, l2), 'clashes');

    PERFORM pg_temp.expect_error('S12 judge from another court cannot take the case',
        format($q$UPDATE lcms.legal_case SET judge_id = %s WHERE case_id = %s$q$, j_other, case_a), 'sits in court');

    /* ============================================= 3. STATUS MACHINE */
    PERFORM pg_temp.expect_error('M01 illegal transition IN_PROGRESS -> FILED',
        format($q$UPDATE lcms.legal_case SET case_status = 'FILED' WHERE case_id = %s$q$, case_a), 'Illegal status change');

    SELECT COUNT(*) INTO v_int FROM case_history WHERE case_id = case_a;
    PERFORM pg_temp.expect_true('M02 case_history captured registration + IN_PROGRESS', v_int = 2, v_int || ' rows');

    /* ============================================= 4. VERDICT */
    -- historical hearing ~150 days ago on case_a (direct insert = data import)
    INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end, status)
    VALUES (case_a, NULL, r1, j1, court_time(next_court_day(CURRENT_DATE - 150), '10:00'),
            court_time(next_court_day(CURRENT_DATE - 150), '11:00'), 'COMPLETED')
    RETURNING hearing_id INTO h_past;

    PERFORM pg_temp.expect_error('V01 verdict needs the court fee paid',
        format($q$SELECT lcms.record_verdict(%s, 'IN_FAVOUR_OF_PETITIONER')$q$, h_past), 'unpaid court fee');

    SELECT payment_id INTO fee FROM payment WHERE case_id = case_a AND payment_type = 'COURT_FEE';
    CALL record_payment(fee, 'UPI', 'TEST-TXN-A');

    PERFORM pg_temp.expect_error('V02 verdict cannot be given at a future hearing',
        format($q$SELECT lcms.record_verdict(%s, 'IN_FAVOUR_OF_PETITIONER')$q$, h_a), 'not taken place');

    PERFORM record_verdict(h_past, 'IN_FAVOUR_OF_PETITIONER', 'test');
    SELECT case_status || '/' || closure_reason INTO v_txt FROM legal_case WHERE case_id = case_a;
    PERFORM pg_temp.expect_true('V03 verdict auto-closes the case', v_txt = 'CLOSED/VERDICT', v_txt);

    SELECT status INTO v_txt FROM hearing WHERE hearing_id = h_a;
    PERFORM pg_temp.expect_true('V04 verdict auto-cancels remaining scheduled hearings', v_txt = 'CANCELLED', v_txt);

    PERFORM pg_temp.expect_error('V05 verdict is immutable',
        format($q$UPDATE lcms.verdict SET verdict_type = 'DISMISSED' WHERE case_id = %s$q$, case_a), 'not allowed');

    PERFORM pg_temp.expect_error('V06 no hearings on a closed case',
        format($q$SELECT lcms.schedule_hearing(%s, %L)$q$, case_a, court_time(next_court_day(d1, 3), '15:00')), 'CLOSED');

    PERFORM pg_temp.expect_error('D01 closed case rejects new evidence',
        format($q$INSERT INTO lcms.document (case_id, doc_type, file_path, file_size_bytes) VALUES (%s, 'Evidence', '/t/e.pdf', 100)$q$, case_a),
        'only Judgment Copy');
    INSERT INTO document (case_id, doc_type, file_path, file_size_bytes) VALUES (case_a, 'Judgment Copy', '/t/judgment.pdf', 100);
    PERFORM pg_temp.expect_true('D02 closed case accepts a Judgment Copy', TRUE);

    PERFORM pg_temp.expect_error('D03 documents cannot be hard-deleted',
        format($q$DELETE FROM lcms.document WHERE case_id = %s$q$, case_a), 'cannot be deleted');

    /* ============================================= 5. APPEALS */
    PERFORM pg_temp.expect_error('A01 appeal must go to a HIGHER court',
        format($q$SELECT lcms.file_appeal(%s, %s)$q$, case_a, dc2), 'not a higher court');

    PERFORM pg_temp.expect_error('A02 appeal outside 90-day limitation (verdict was ~150 days ago)',
        format($q$SELECT lcms.file_appeal(%s, %s)$q$, case_a, hc), 'limitation');

    -- case_b: verdict ~40 days ago, then a valid appeal
    INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end, status)
    VALUES (case_b, NULL, r2, j1, court_time(next_court_day(CURRENT_DATE - 40), '12:00'),
            court_time(next_court_day(CURRENT_DATE - 40), '13:00'), 'COMPLETED')
    RETURNING hearing_id INTO h_past_b;
    SELECT payment_id INTO fee FROM payment WHERE case_id = case_b AND payment_type = 'COURT_FEE';
    CALL record_payment(fee, 'CARD', 'TEST-TXN-B');
    PERFORM record_verdict(h_past_b, 'IN_FAVOUR_OF_RESPONDENT');

    PERFORM pg_temp.expect_error('A03 only a lawyer on the case may file the appeal',
        format($q$SELECT lcms.file_appeal(%s, %s, %s)$q$, case_b, hc, l5), 'does not represent');

    ap := file_appeal(case_b, hc, l2, 'test grounds');
    SELECT case_status INTO v_txt FROM legal_case WHERE case_id = case_b;
    PERFORM pg_temp.expect_true('A04 filing an appeal sets case UNDER_APPEAL', v_txt = 'UNDER_APPEAL', v_txt);

    PERFORM pg_temp.expect_error('A05 no second appeal while one is open',
        format($q$SELECT lcms.file_appeal(%s, 1)$q$, case_b), 'decided case');

    PERFORM pg_temp.expect_error('A06 appeal state machine (FILED -> ALLOWED not allowed)',
        format($q$CALL lcms.decide_appeal(%s, 'ALLOWED')$q$, ap), 'Illegal appeal status');

    CALL decide_appeal(ap, 'ADMITTED');
    CALL decide_appeal(ap, 'DISMISSED');
    SELECT case_status || '/' || closure_reason INTO v_txt FROM legal_case WHERE case_id = case_b;
    PERFORM pg_temp.expect_true('A07 decided appeal re-closes the case', v_txt = 'CLOSED/APPEAL_DECIDED', v_txt);

    PERFORM pg_temp.expect_true('A08 second appeal (High Court -> Supreme Court) is allowed',
        file_appeal(case_b, 1, l2) IS NOT NULL);

    /* ============================================= 6. TRANSACTIONS / PROCEDURES */
    -- case_c (judge j2) has a hearing at d1 11:00. Book judge j1 at the same time on a new case.
    SELECT case_id INTO case_e FROM register_case('Test E', 'Civil', pet, 'Resp E', dc, l4, p_judge_id => j1, p_filing_date => CURRENT_DATE - 10);
    PERFORM schedule_hearing(case_e, court_time(d1, TIME '11:00'), INTERVAL '1 hour', r1);

    PERFORM pg_temp.expect_error('T01 transfer_case aborts when new judge is busy',
        format($q$CALL lcms.transfer_case(%s, %s, 'test')$q$, case_c, j1), 'aborted');
    SELECT judge_id INTO v_int FROM legal_case WHERE case_id = case_c;
    PERFORM pg_temp.expect_true('T02 ...and the case judge change was rolled back too (atomicity)', v_int = j2, 'judge=' || v_int);

    -- adjourn_hearing: judge j2 is busy at 15:00 (case_d) -> original hearing must stay SCHEDULED
    PERFORM pg_temp.expect_error('T03 adjourn to a busy slot fails',
        format($q$CALL lcms.adjourn_hearing(%s, %L, 'test')$q$, h_c, court_time(d1, TIME '15:00')), 'already hearing');
    SELECT status INTO v_txt FROM hearing WHERE hearing_id = h_c;
    PERFORM pg_temp.expect_true('T04 ...and the hearing was NOT left ADJOURNED', v_txt = 'SCHEDULED', v_txt);

    CALL adjourn_hearing(h_c, court_time(next_court_day(d1, 5), TIME '12:00'), 'Witness absent', v_int);
    PERFORM pg_temp.expect_true('T05 successful adjournment books a new hearing',
        (SELECT status FROM hearing WHERE hearing_id = h_c) = 'ADJOURNED' AND v_int IS NOT NULL);

    CALL close_case(case_d, 'WITHDRAWN', 'Parties compromised');
    PERFORM pg_temp.expect_true('T06 close_case cancels future hearings',
        NOT EXISTS (SELECT 1 FROM hearing WHERE case_id = case_d AND status = 'SCHEDULED'));

    PERFORM pg_temp.expect_error('T07 close_case refuses VERDICT reason',
        format($q$CALL lcms.close_case(%s, 'VERDICT')$q$, case_e), 'record_verdict');

    PERFORM pg_temp.expect_error('T08 paying the same invoice twice',
        format($q$CALL lcms.record_payment(%s, 'UPI', 'DUP-1')$q$, fee), 'not PENDING');

    /* ============================================= 7. AUDIT & PROTECTION */
    SELECT COUNT(*) INTO v_int FROM audit_log WHERE table_name = 'legal_case' AND row_pk = case_a::TEXT;
    PERFORM pg_temp.expect_true('X01 audit_log recorded changes to case A', v_int >= 3, v_int || ' rows');

    PERFORM pg_temp.expect_true('X02 audit_log captured the acting app user',
        EXISTS (SELECT 1 FROM audit_log WHERE row_pk = case_a::TEXT AND app_user_id = 1000));

    PERFORM pg_temp.expect_error('X03 audit_log is append-only',
        $q$DELETE FROM lcms.audit_log WHERE audit_id = (SELECT MIN(audit_id) FROM lcms.audit_log)$q$, 'append-only');

    PERFORM pg_temp.expect_error('X04 payments cannot be deleted',
        format($q$DELETE FROM lcms.payment WHERE payment_id = %s$q$, fee), 'never deleted');

    PERFORM pg_temp.expect_error('X05 payment status PAID -> PENDING not allowed',
        format($q$UPDATE lcms.payment SET status = 'PENDING', paid_at = NULL WHERE payment_id = %s$q$, fee), 'Illegal payment status');

    PERFORM pg_temp.expect_error('X06 a case with hearings cannot be deleted',
        format($q$DELETE FROM lcms.legal_case WHERE case_id = %s$q$, case_e), 'cannot be deleted');
END;
$$;

SELECT test_no, result, name, left(detail, 90) AS detail FROM test_result ORDER BY test_no;

SELECT COUNT(*) FILTER (WHERE result = 'PASS') AS passed,
       COUNT(*) FILTER (WHERE result = 'FAIL') AS failed,
       COUNT(*) AS total
FROM test_result;

ROLLBACK;   -- leave the database exactly as it was
