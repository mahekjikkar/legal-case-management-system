/* =============================================================================
   File 05 : SEED DATA
   -----------------------------------------------------------------------------
   Part A inserts reference data (courts, judges, lawyers, petitioners).
   Part B generates ~3.5 years of case activity by calling the SAME procedures
   and triggers a real application would use - so loading this file is also a
   large integration test: if any rule were broken, the load would fail.

   Dates are generated relative to the day you run the script, so there are
   always upcoming hearings in the dashboards. setseed() keeps the random
   choices repeatable.
   ============================================================================= */
SET search_path TO lcms, public;
SELECT set_config('app.current_user_id', '1000', false);   -- actions performed by the system admin

/* =============================================================================
   PART A - REFERENCE DATA
   User ids are grouped so they are easy to read in query results:
     1000s admins | 1100s judges | 1200s lawyers | 1300s petitioners
   (app_user.user_id is GENERATED ALWAYS, so explicit ids need OVERRIDING SYSTEM VALUE)
   ============================================================================= */

INSERT INTO court (court_id, court_name, court_type, city, state, parent_court_id) VALUES
 ( 1, 'Supreme Court of India',      'Supreme Court',  'New Delhi', 'Delhi',          NULL),
 ( 2, 'Delhi High Court',            'High Court',     'New Delhi', 'Delhi',          1),
 ( 3, 'Gujarat High Court',          'High Court',     'Ahmedabad', 'Gujarat',        1),
 ( 4, 'Allahabad High Court',        'High Court',     'Prayagraj', 'Uttar Pradesh',  1),
 ( 5, 'Rajasthan High Court',        'High Court',     'Jodhpur',   'Rajasthan',      1),
 ( 6, 'Saket District Court',        'District Court', 'New Delhi', 'Delhi',          2),
 ( 7, 'Surat District Court',        'District Court', 'Surat',     'Gujarat',        3),
 ( 8, 'Ahmedabad City Civil Court',  'District Court', 'Ahmedabad', 'Gujarat',        3),
 ( 9, 'Lucknow District Court',      'District Court', 'Lucknow',   'Uttar Pradesh',  4),
 (10, 'Kanpur District Court',       'District Court', 'Kanpur',    'Uttar Pradesh',  4),
 (11, 'Jaipur District Court',       'District Court', 'Jaipur',    'Rajasthan',      5);
SELECT setval(pg_get_serial_sequence('lcms.court', 'court_id'), (SELECT MAX(court_id) FROM court));

INSERT INTO courtroom (court_id, room_no, capacity)
SELECT c.court_id, 'CR-' || r, CASE WHEN c.court_type = 'District Court' THEN 40 ELSE 80 END
FROM court c
CROSS JOIN generate_series(1, CASE WHEN c.court_type = 'District Court' THEN 2 ELSE 3 END) AS r;

-- ---------------------------------------------------------------- users
INSERT INTO app_user (user_id, full_name) OVERRIDING SYSTEM VALUE VALUES
 (1000, 'System Administrator'), (1001, 'Registry Admin - North'), (1002, 'Registry Admin - West'),
 -- judges
 (1101, 'Justice Arjun Saxena'),   (1102, 'Justice Simran Kaur'),    (1103, 'Justice Deepak Sen'),
 (1104, 'Justice Radhika Menon'),  (1105, 'Justice Manish Khanna'),  (1106, 'Justice Alka Rani'),
 (1107, 'Justice Rajiv Bhatia'),   (1108, 'Justice Neha Sinha'),     (1109, 'Justice Vivek Tandon'),
 (1110, 'Justice Farah Qureshi'),  (1111, 'Justice Harish Iyer'),    (1112, 'Justice Meera Joshi'),
 (1113, 'Judge Sanjay Rawat'),     (1114, 'Judge Kavita Desai'),     (1115, 'Judge Pradeep Shukla'),
 (1116, 'Judge Anita Verghese'),   (1117, 'Judge Rakesh Mehta'),     (1118, 'Judge Sunita Rathore'),
 (1119, 'Judge Imran Siddiqui'),   (1120, 'Judge Lata Mishra'),      (1121, 'Judge Gopal Sharma'),
 (1122, 'Judge Nidhi Agarwal'),
 -- lawyers
 (1201, 'Adv. Riya Sharma'),   (1202, 'Adv. Amit Patel'),    (1203, 'Adv. Neha Kumar'),
 (1204, 'Adv. Rohit Mehra'),   (1205, 'Adv. Sneha Roy'),     (1206, 'Adv. Kunal Das'),
 (1207, 'Adv. Vikram Sethi'),  (1208, 'Adv. Pooja Verma'),   (1209, 'Adv. Rahul Bhatia'),
 (1210, 'Adv. Anjali Nair'),   (1211, 'Adv. Manish Kaul'),   (1212, 'Adv. Divya Singh'),
 (1213, 'Adv. Aarav Joshi'),   (1214, 'Adv. Isha Malhotra'), (1215, 'Adv. Sameer Khan'),
 (1216, 'Adv. Nisha Kapoor'),  (1217, 'Adv. Tarun Bose'),    (1218, 'Adv. Priya Pillai'),
 (1219, 'Adv. Harsh Vora'),    (1220, 'Adv. Zoya Mirza');

INSERT INTO app_user (user_id, full_name) OVERRIDING SYSTEM VALUE
SELECT 1300 + g,
       (ARRAY['Rajesh','Sunita','Mohit','Kiran','Asha','Farhan','Geeta','Hemant','Jyoti','Lalit',
              'Mansi','Naveen','Omkar','Pallavi','Qasim','Rekha','Suresh','Tanvi','Umesh','Varsha',
              'Waseem','Yamini','Zubin','Bhavna','Chirag','Dolly','Ekta','Gaurav','Ishaan','Komal'])[g]
       || ' ' ||
       (ARRAY['Gupta','Shah','Yadav','Reddy','Chauhan','Ansari','Pandey','Trivedi','Bansal','Rana'])[1 + (g * 7) % 10]
FROM generate_series(1, 30) AS g;

INSERT INTO admin (admin_id) VALUES (1000), (1001), (1002);

INSERT INTO judge (judge_id, court_id, email, appointed_on) VALUES
 (1101, 1, 'arjun.saxena@sci.gov.in',   '2016-05-13'), (1102, 1, 'simran.kaur@sci.gov.in',    '2018-09-01'),
 (1103, 2, 'deepak.sen@dhc.gov.in',     '2015-03-20'), (1104, 2, 'radhika.menon@dhc.gov.in',  '2019-07-11'),
 (1105, 3, 'manish.khanna@ghc.gov.in',  '2014-01-06'), (1106, 3, 'alka.rani@ghc.gov.in',      '2020-02-17'),
 (1107, 4, 'rajiv.bhatia@ahc.gov.in',   '2017-11-23'), (1108, 4, 'neha.sinha@ahc.gov.in',     '2021-04-05'),
 (1109, 5, 'vivek.tandon@rhc.gov.in',   '2013-08-30'), (1110, 5, 'farah.qureshi@rhc.gov.in',  '2022-01-10'),
 (1111, 6, 'harish.iyer@courts.gov.in', '2012-06-18'), (1112, 6, 'meera.joshi@courts.gov.in', '2018-12-03'),
 (1113, 7, 'sanjay.rawat@courts.gov.in','2016-10-10'), (1114, 7, 'kavita.desai@courts.gov.in','2019-05-27'),
 (1115, 8, 'pradeep.shukla@courts.gov.in','2011-02-14'),(1116, 8, 'anita.verghese@courts.gov.in','2020-08-19'),
 (1117, 9, 'rakesh.mehta@courts.gov.in','2015-09-09'), (1118, 9, 'sunita.rathore@courts.gov.in','2021-11-29'),
 (1119,10, 'imran.siddiqui@courts.gov.in','2014-04-21'),(1120,10, 'lata.mishra@courts.gov.in', '2019-01-15'),
 (1121,11, 'gopal.sharma@courts.gov.in','2013-07-01'), (1122,11, 'nidhi.agarwal@courts.gov.in','2022-06-06');

INSERT INTO lawyer (lawyer_id, bar_council_no, specialisation, experience_years, email, phone_no) VALUES
 (1201, 'D/1024/2012',   'Criminal Law',              13, 'adv.riya@lawmail.in',    '9123456780'),
 (1202, 'GJ/2231/2015',  'Criminal Law',              10, 'adv.amit@lawmail.in',    '9234567891'),
 (1203, 'UP/0875/2010',  'Family Law',                15, 'adv.neha@lawmail.in',    '9345678902'),
 (1204, 'D/3312/2014',   'Corporate Law',             11, 'adv.rohit@lawmail.in',   '9456789013'),
 (1205, 'RJ/1190/2017',  'Intellectual Property Law',  8, 'adv.sneha@lawmail.in',   '9567890124'),
 (1206, 'GJ/4410/2009',  'Civil Law',                 16, 'adv.kunal@lawmail.in',   '9678901235'),
 (1207, 'D/5021/2019',   'Property Law',               6, 'adv.vikram@lawmail.in',  '9789012346'),
 (1208, 'UP/2204/2016',  'Civil Law',                  9, 'adv.pooja@lawmail.in',   '9890123457'),
 (1209, 'RJ/3380/2011',  'Criminal Law',              14, 'adv.rahul@lawmail.in',   '9901234568'),
 (1210, 'D/6123/2020',   'Family Law',                 5, 'adv.anjali@lawmail.in',  '8012345679'),
 (1211, 'GJ/1802/2013',  'Tax Law',                   12, 'adv.manish@lawmail.in',  '8123456780'),
 (1212, 'UP/3907/2018',  'Labour Law',                 7, 'adv.divya@lawmail.in',   '8234567891'),
 (1213, 'D/7254/2008',   'Constitutional Law',        17, 'adv.aarav@lawmail.in',   '8345678902'),
 (1214, 'RJ/4511/2021',  'Consumer Law',               4, 'adv.isha@lawmail.in',    '8456789013'),
 (1215, 'GJ/5630/2012',  'Property Law',              13, 'adv.sameer@lawmail.in',  '8567890124'),
 (1216, 'UP/4128/2015',  'Corporate Law',             10, 'adv.nisha@lawmail.in',   '8678901235'),
 (1217, 'D/8041/2017',   'Civil Law',                  8, 'adv.tarun@lawmail.in',   '8789012346'),
 (1218, 'RJ/5702/2010',  'Criminal Law',              15, 'adv.priya@lawmail.in',   '8890123457'),
 (1219, 'GJ/6903/2019',  'Consumer Law',               6, 'adv.harsh@lawmail.in',   '7901234568'),
 (1220, 'UP/5316/2014',  'Family Law',                11, 'adv.zoya@lawmail.in',    '7012345679');

INSERT INTO petitioner (petitioner_id, city, state, pincode)
SELECT 1300 + g,
       (ARRAY['New Delhi','Surat','Ahmedabad','Lucknow','Kanpur','Jaipur'])[1 + g % 6],
       (ARRAY['Delhi','Gujarat','Gujarat','Uttar Pradesh','Uttar Pradesh','Rajasthan'])[1 + g % 6],
       (ARRAY['110001','395003','380001','226001','208001','302001'])[1 + g % 6]::INT + g
FROM generate_series(1, 30) AS g;

INSERT INTO petitioner_email (petitioner_id, email)
SELECT petitioner_id, lower(replace(u.full_name, ' ', '.')) || '@mail.com'
FROM petitioner p JOIN app_user u ON u.user_id = p.petitioner_id;
-- a few petitioners have a second (work) email and a second phone
INSERT INTO petitioner_email (petitioner_id, email)
SELECT petitioner_id, 'p' || petitioner_id || '@work.in' FROM petitioner WHERE petitioner_id % 4 = 0;

INSERT INTO petitioner_phone (petitioner_id, phone_no)
SELECT petitioner_id, (9000000000 + petitioner_id * 7919)::TEXT FROM petitioner;
INSERT INTO petitioner_phone (petitioner_id, phone_no)
SELECT petitioner_id, (7000000000 + petitioner_id * 4271)::TEXT FROM petitioner WHERE petitioner_id % 5 = 0;

-- one person with two roles: a lawyer who is also a petitioner in a personal matter
INSERT INTO petitioner (petitioner_id, city, state, pincode) VALUES (1206, 'Ahmedabad', 'Gujarat', '380015');
INSERT INTO petitioner_email (petitioner_id, email) VALUES (1206, 'kunal.das.personal@mail.com');

INSERT INTO manages (admin_id, user_id)
SELECT CASE WHEN u.user_id < 1100 THEN 1000
            WHEN u.user_id % 2 = 0 THEN 1001 ELSE 1002 END, u.user_id
FROM app_user u WHERE u.user_id NOT IN (1000);

/* =============================================================================
   PART B - CASE ACTIVITY (generated through the real business logic)
   ============================================================================= */
DO $$
DECLARE
    v_types   TEXT[] := ARRAY['Civil','Criminal','Criminal','Family','Property','Contract',
                              'Corporate','Consumer','Labour','Tax','Civil','Family','Property'];
    v_spec    JSONB  := '{"Civil":"Civil Law","Criminal":"Criminal Law","Family":"Family Law",
                          "Property":"Property Law","Contract":"Civil Law","Corporate":"Corporate Law",
                          "Consumer":"Consumer Law","Labour":"Labour Law","Tax":"Tax Law",
                          "Constitutional":"Constitutional Law"}';
    v_purpose TEXT[] := ARRAY['Admission','Framing of issues','Evidence - petitioner','Evidence - respondent',
                              'Cross-examination','Interim application','Final arguments'];
    v_adj     TEXT[] := ARRAY['Counsel not available','Witness absent','Awaiting forensic report',
                              'Time sought to file reply','Bench not available'];
    v_respondents TEXT[] := ARRAY['State of Gujarat','State of Uttar Pradesh','Union of India','Municipal Corporation',
                                  'Sunrise Builders Pvt Ltd','Apex Insurance Co.','Mehta Textiles','Bharat Logistics Ltd',
                                  'Metro Housing Society','National Bank Ltd','Om Traders','Shree Motors'];

    i            INT;
    v_type       TEXT;
    v_court      INT;
    v_petitioner INT;
    v_lawyer_p   INT;
    v_lawyer_r   INT;
    v_filed      DATE;
    v_case       RECORD;
    v_fee_id     INT;
    v_cursor     DATE;
    v_slot       RECORD;
    v_hid        INT;
    v_last_done  INT;
    v_last_date  DATE;
    v_done       INT;
    v_target     INT;
    v_decides    BOOLEAN;
    v_settles    BOOLEAN;
    v_status     TEXT;
    v_verdict    TEXT;
    v_vdate      DATE;
    v_appeal     INT;
    v_afiled     DATE;
BEGIN
    PERFORM setseed(0.42);

    FOR i IN 1..90 LOOP
        v_type := CASE WHEN i % 23 = 0 THEN 'Constitutional'
                       ELSE v_types[1 + floor(random() * array_length(v_types, 1))::INT] END;
        -- writ petitions go to High Courts; everything else to District Courts
        v_court := CASE WHEN v_type = 'Constitutional' THEN 2 + floor(random() * 4)::INT
                        ELSE 6 + floor(random() * 6)::INT END;
        v_petitioner := 1301 + floor(random() * 30)::INT;
        IF i = 45 THEN v_petitioner := 1206; END IF;               -- the lawyer-petitioner

        -- lawyers: prefer the matching specialisation
        SELECT lawyer_id INTO v_lawyer_p FROM lawyer
        WHERE lawyer_id <> v_petitioner
        ORDER BY (specialisation = v_spec ->> v_type) DESC, random() LIMIT 1;
        SELECT lawyer_id INTO v_lawyer_r FROM lawyer
        WHERE lawyer_id NOT IN (v_lawyer_p, v_petitioner)
        ORDER BY (specialisation = v_spec ->> v_type) DESC, random() LIMIT 1;

        -- filing dates spread from Jan-2023 to last week, more recent cases slightly more common
        v_filed := DATE '2023-01-02'
                   + floor(sqrt(random()) * (CURRENT_DATE - 7 - DATE '2023-01-02'))::INT;

        -- business date of each event, recorded in case_history (see trigger T6)
        PERFORM set_config('app.effective_at', court_time(v_filed, TIME '10:00')::TEXT, true);
        SELECT * INTO v_case FROM register_case(
            p_title           => v_type || ' matter: ' || (SELECT full_name FROM app_user WHERE user_id = v_petitioner)
                                 || ' vs ' || v_respondents[1 + i % 12],
            p_case_type       => v_type,
            p_petitioner_id   => v_petitioner,
            p_respondent_name => v_respondents[1 + i % 12],
            p_court_id        => v_court,
            p_lawyer_id       => v_lawyer_p,
            p_priority        => (ARRAY['LOW','NORMAL','NORMAL','NORMAL','HIGH','URGENT'])[1 + floor(random() * 6)::INT],
            p_filing_date     => v_filed,
            p_court_fee       => (ARRAY[500, 1000, 2500, 5000])[1 + floor(random() * 4)::INT]);

        IF random() < 0.85 THEN
            INSERT INTO represents (case_id, lawyer_id, side, engaged_on)
            VALUES (v_case.case_id, v_lawyer_r, 'RESPONDENT', v_filed + 5);
        END IF;

        INSERT INTO document (case_id, doc_type, file_path, file_size_bytes, uploaded_by, uploaded_at) VALUES
            (v_case.case_id, 'Petition',    '/docs/' || v_case.case_id || '/petition.pdf',    150000 + floor(random() * 900000)::INT, v_lawyer_p, court_time(v_filed, '11:00')),
            (v_case.case_id, 'Vakalatnama', '/docs/' || v_case.case_id || '/vakalatnama.pdf',  40000 + floor(random() * 60000)::INT,  v_lawyer_p, court_time(v_filed, '11:05'));

        -- most petitioners pay the court fee within a few days
        SELECT payment_id INTO v_fee_id FROM payment WHERE case_id = v_case.case_id AND payment_type = 'COURT_FEE';
        IF random() < 0.88 OR v_filed < CURRENT_DATE - 60 THEN
            CALL record_payment(v_fee_id, (ARRAY['UPI','NET_BANKING','CARD','DD'])[1 + floor(random() * 4)::INT],
                                'CF-' || v_case.case_id || '-' || to_char(v_filed, 'YYYYMMDD'),
                                court_time(v_filed + floor(random() * 5)::INT, '14:00'));
        END IF;

        IF random() < 0.7 THEN
            INSERT INTO payment (case_id, payer_id, lawyer_id, payment_type, amount, status, payment_method,
                                 transaction_ref, paid_at, created_at)
            VALUES (v_case.case_id, v_petitioner, v_lawyer_p, 'LAWYER_FEE',
                    (ARRAY[15000, 25000, 40000, 75000])[1 + floor(random() * 4)::INT],
                    'PAID', 'NET_BANKING', 'LF-' || v_case.case_id, court_time(v_filed + 2, '15:00'),
                    court_time(v_filed + 1, '10:00'));
        END IF;

        -- how will this case end?
        v_decides := v_filed < CURRENT_DATE - 240 AND random() < 0.70;
        v_settles := NOT v_decides AND v_filed < CURRENT_DATE - 120 AND random() < 0.15;
        v_target  := 3 + floor(random() * 5)::INT;              -- completed hearings before judgment
        v_cursor  := v_filed + 10 + floor(random() * 15)::INT;
        v_done    := 0;
        v_last_done := NULL;
        v_last_date := NULL;

        -- a handful of very recent filings have no hearing yet (status stays FILED)
        CONTINUE WHEN v_filed > CURRENT_DATE - 15 AND random() < 0.6;

        LOOP
            EXIT WHEN v_cursor > CURRENT_DATE + 40;

            -- choose randomly among the first 7 free slots so hearings spread across the day
            SELECT * INTO v_slot FROM find_available_slots(v_case.case_id, v_cursor, 10, INTERVAL '1 hour', 7)
            ORDER BY random() LIMIT 1;
            IF v_slot IS NULL OR v_slot.slot_start IS NULL THEN
                v_cursor := v_cursor + 10;
                CONTINUE;
            END IF;

            IF v_slot.slot_start > now() THEN
                v_status := 'SCHEDULED';
            ELSIF random() < 0.22 THEN
                v_status := 'ADJOURNED';
            ELSE
                v_status := 'COMPLETED';
            END IF;

            PERFORM set_config('app.effective_at', v_slot.slot_start::TEXT, true);
            INSERT INTO hearing (case_id, hearing_no, courtroom_id, judge_id, scheduled_start, scheduled_end,
                                 status, purpose, outcome_notes)
            VALUES (v_case.case_id, NULL, v_slot.courtroom_id, v_case.judge_id, v_slot.slot_start, v_slot.slot_end,
                    v_status, v_purpose[LEAST(v_done + 1, 7)],
                    CASE WHEN v_status = 'ADJOURNED' THEN 'Adjourned: ' || v_adj[1 + floor(random() * 5)::INT] END)
            RETURNING hearing_id INTO v_hid;

            EXIT WHEN v_status = 'SCHEDULED';                   -- only one future date per case

            IF v_status = 'COMPLETED' THEN
                v_done := v_done + 1;
                v_last_done := v_hid;
                v_last_date := (v_slot.slot_start AT TIME ZONE court_tz())::DATE;
                IF random() < 0.25 THEN
                    INSERT INTO document (case_id, doc_type, file_path, file_size_bytes, uploaded_by, uploaded_at)
                    VALUES (v_case.case_id, (ARRAY['Evidence','Affidavit','Written Statement'])[1 + floor(random() * 3)::INT],
                            '/docs/' || v_case.case_id || '/exhibit_' || v_hid || '.pdf',
                            200000 + floor(random() * 4000000)::INT, v_lawyer_r, v_slot.slot_end);
                END IF;
            END IF;

            EXIT WHEN (v_decides OR v_settles) AND v_done >= v_target AND v_slot.slot_start < now() - INTERVAL '5 days';
            v_cursor := (v_slot.slot_start AT TIME ZONE court_tz())::DATE + 15 + floor(random() * 45)::INT;
        END LOOP;

        -- ------------------------------------------------ outcomes
        IF v_decides AND v_done >= v_target THEN
            -- verdict needs a paid court fee
            IF EXISTS (SELECT 1 FROM payment WHERE payment_id = v_fee_id AND status = 'PENDING') THEN
                CALL record_payment(v_fee_id, 'UPI', 'CF-LATE-' || v_case.case_id, court_time(v_last_date - 1, '12:00'));
            END IF;

            v_verdict := CASE WHEN v_type = 'Criminal'
                              THEN (ARRAY['CONVICTED','ACQUITTED','ACQUITTED'])[1 + floor(random() * 3)::INT]
                              ELSE (ARRAY['IN_FAVOUR_OF_PETITIONER','IN_FAVOUR_OF_PETITIONER','IN_FAVOUR_OF_RESPONDENT',
                                          'DISMISSED','SETTLED'])[1 + floor(random() * 5)::INT] END;
            PERFORM set_config('app.effective_at', court_time(v_last_date, TIME '16:00')::TEXT, true);
            PERFORM record_verdict(v_last_done, v_verdict, 'Judgment pronounced after ' || v_done || ' hearings');
            SELECT verdict_date INTO v_vdate FROM verdict WHERE case_id = v_case.case_id;

            INSERT INTO document (case_id, doc_type, file_path, file_size_bytes, uploaded_by, uploaded_at)
            VALUES (v_case.case_id, 'Judgment Copy', '/docs/' || v_case.case_id || '/judgment.pdf',
                    300000 + floor(random() * 500000)::INT, 1000, court_time(v_vdate, '17:30'));

            -- about 1 in 4 decided cases is appealed to the parent court
            v_afiled := v_vdate + 10 + floor(random() * 70)::INT;
            IF random() < 0.28 AND v_afiled <= CURRENT_DATE THEN
                PERFORM set_config('app.effective_at', court_time(v_afiled, TIME '12:00')::TEXT, true);
                v_appeal := file_appeal(v_case.case_id,
                                        (SELECT parent_court_id FROM court WHERE court_id = v_court),
                                        v_lawyer_p, 'Verdict against weight of evidence', v_afiled);
                INSERT INTO document (case_id, doc_type, file_path, file_size_bytes, uploaded_by, uploaded_at)
                VALUES (v_case.case_id, 'Appeal Memo', '/docs/' || v_case.case_id || '/appeal_' || v_appeal || '.pdf',
                        250000, v_lawyer_p, court_time(v_afiled, '12:00'));

                IF v_afiled < CURRENT_DATE - 150 THEN
                    CALL decide_appeal(v_appeal, 'ADMITTED');
                    v_vdate := LEAST(v_afiled + 60 + floor(random() * 90)::INT, CURRENT_DATE);
                    PERFORM set_config('app.effective_at', court_time(v_vdate, TIME '15:00')::TEXT, true);
                    CALL decide_appeal(v_appeal,
                                       (ARRAY['ALLOWED','DISMISSED','DISMISSED'])[1 + floor(random() * 3)::INT],
                                       v_vdate);
                ELSIF v_afiled < CURRENT_DATE - 30 THEN
                    CALL decide_appeal(v_appeal, 'ADMITTED');
                END IF;
            END IF;

        ELSIF v_settles AND v_last_date IS NOT NULL AND v_last_date < CURRENT_DATE THEN
            PERFORM set_config('app.effective_at', court_time(v_last_date + 3, TIME '12:00')::TEXT, true);
            CALL close_case(v_case.case_id, (ARRAY['SETTLED','WITHDRAWN','DISMISSED_IN_DEFAULT'])[1 + floor(random() * 3)::INT],
                            'Recorded by registry', v_last_date + 3);
        END IF;
    END LOOP;

    PERFORM set_config('app.effective_at', '', true);       -- back to real time
    -- two running cases put ON HOLD (e.g. stay order from the High Court)
    PERFORM set_config('app.status_reason', 'Stay order from High Court', true);
    UPDATE legal_case SET case_status = 'ON_HOLD'
    WHERE case_id IN (SELECT case_id FROM legal_case WHERE case_status = 'IN_PROGRESS' ORDER BY case_id LIMIT 2);
    PERFORM set_config('app.status_reason', '', true);

    -- three matters "fall off the diary": next date cancelled and never re-listed
    UPDATE hearing SET status = 'CANCELLED', outcome_notes = 'Bench on leave - matter not re-listed'
    WHERE hearing_id IN (SELECT h.hearing_id FROM hearing h JOIN legal_case c USING (case_id)
                         WHERE c.case_status = 'IN_PROGRESS' AND h.status = 'SCHEDULED'
                         ORDER BY c.filing_date LIMIT 3);
END;
$$;

ANALYZE;

-- quick summary of what was generated
SELECT 'cases' AS item, COUNT(*) FROM legal_case
UNION ALL SELECT 'hearings', COUNT(*) FROM hearing
UNION ALL SELECT 'verdicts', COUNT(*) FROM verdict
UNION ALL SELECT 'appeals',  COUNT(*) FROM appeal
UNION ALL SELECT 'documents', COUNT(*) FROM document
UNION ALL SELECT 'payments', COUNT(*) FROM payment
UNION ALL SELECT 'case_history rows', COUNT(*) FROM case_history
UNION ALL SELECT 'audit_log rows', COUNT(*) FROM audit_log;
