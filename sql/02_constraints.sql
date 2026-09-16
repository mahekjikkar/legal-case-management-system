/* =============================================================================
   File 02 : CONSTRAINTS
   -----------------------------------------------------------------------------
   Every constraint is NAMED. When a rule is broken PostgreSQL reports the name,
   e.g.  violates check constraint "chk_case_closure_consistency"
   so the error itself tells you which business rule failed.

   Naming convention:  pk_ primary key | fk_ foreign key | uq_ unique
                       chk_ check      | excl_ exclusion
   ============================================================================= */
SET search_path TO lcms, public;

/* ---------------------------- PEOPLE --------------------------------------- */
ALTER TABLE app_user
    ADD CONSTRAINT chk_user_name_not_blank CHECK (btrim(full_name) <> '');

ALTER TABLE judge
    ADD CONSTRAINT uq_judge_email     UNIQUE (email),
    ADD CONSTRAINT chk_judge_email    CHECK (email ~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$');

ALTER TABLE lawyer
    ADD CONSTRAINT uq_lawyer_bar_council_no UNIQUE (bar_council_no),
    ADD CONSTRAINT uq_lawyer_email          UNIQUE (email),
    ADD CONSTRAINT chk_lawyer_email         CHECK (email ~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$'),
    ADD CONSTRAINT chk_lawyer_phone         CHECK (phone_no ~ '^[6-9][0-9]{9}$'),        -- Indian mobile format
    ADD CONSTRAINT chk_lawyer_experience    CHECK (experience_years BETWEEN 0 AND 70),
    ADD CONSTRAINT chk_lawyer_specialisation CHECK (specialisation IN (
        'Civil Law','Criminal Law','Family Law','Corporate Law','Property Law',
        'Intellectual Property Law','Tax Law','Labour Law','Constitutional Law','Consumer Law'));

ALTER TABLE petitioner
    ADD CONSTRAINT chk_petitioner_pincode CHECK (pincode ~ '^[1-9][0-9]{5}$');         -- Indian PIN codes never start with 0

ALTER TABLE petitioner_email
    ADD CONSTRAINT chk_petitioner_email_format CHECK (email ~* '^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$'),
    -- Store emails in lower case so 'A@x.com' and 'a@x.com' can't both exist.
    ADD CONSTRAINT chk_petitioner_email_lower  CHECK (email = lower(email));

ALTER TABLE petitioner_phone
    ADD CONSTRAINT chk_petitioner_phone CHECK (phone_no ~ '^[6-9][0-9]{9}$');

/* ---------------------------- COURTS --------------------------------------- */
ALTER TABLE court
    ADD CONSTRAINT uq_court_name_city     UNIQUE (court_name, city),
    ADD CONSTRAINT chk_court_type         CHECK (court_type IN ('Supreme Court','High Court','District Court')),
    ADD CONSTRAINT chk_court_not_own_parent CHECK (parent_court_id <> court_id),
    -- Only the Supreme Court sits at the top of the hierarchy.
    ADD CONSTRAINT chk_court_parent_required
        CHECK ((court_type = 'Supreme Court') = (parent_court_id IS NULL));

ALTER TABLE courtroom
    ADD CONSTRAINT uq_courtroom_per_court UNIQUE (court_id, room_no),
    ADD CONSTRAINT chk_courtroom_capacity CHECK (capacity BETWEEN 1 AND 500);

/* ---------------------------- CASES ---------------------------------------- */
ALTER TABLE legal_case
    ADD CONSTRAINT uq_case_number   UNIQUE (case_number),
    ADD CONSTRAINT chk_case_title_not_blank CHECK (btrim(title) <> ''),
    ADD CONSTRAINT chk_case_type    CHECK (case_type IN (
        'Civil','Criminal','Family','Property','Contract','Corporate','Consumer','Labour','Tax','Constitutional')),
    ADD CONSTRAINT chk_case_status  CHECK (case_status IN ('FILED','IN_PROGRESS','ON_HOLD','CLOSED','UNDER_APPEAL')),
    ADD CONSTRAINT chk_case_priority CHECK (priority IN ('LOW','NORMAL','HIGH','URGENT')),
    ADD CONSTRAINT chk_case_closure_reason CHECK (closure_reason IN (
        'VERDICT','WITHDRAWN','SETTLED','DISMISSED_IN_DEFAULT','APPEAL_DECIDED')),
    -- A case cannot be closed before it was filed.
    ADD CONSTRAINT chk_case_closed_after_filed CHECK (closed_date >= filing_date),
    -- Filing date must be sensible. (CURRENT_DATE only moves forward, so this
    -- check can never become false later for an existing row.)
    ADD CONSTRAINT chk_case_filing_date CHECK (filing_date BETWEEN DATE '1950-01-01' AND CURRENT_DATE),
    -- THE key consistency rule: open cases have no closed_date/closure_reason,
    -- closed (or under-appeal) cases must have both. Makes "half-closed" rows impossible.
    ADD CONSTRAINT chk_case_closure_consistency CHECK (
        (case_status IN ('FILED','IN_PROGRESS','ON_HOLD')) = (closed_date IS NULL)
        AND (closed_date IS NULL) = (closure_reason IS NULL));

ALTER TABLE case_status_transition
    ADD CONSTRAINT chk_transition_from CHECK (from_status IN ('FILED','IN_PROGRESS','ON_HOLD','CLOSED','UNDER_APPEAL')),
    ADD CONSTRAINT chk_transition_to   CHECK (to_status   IN ('FILED','IN_PROGRESS','ON_HOLD','CLOSED','UNDER_APPEAL')),
    ADD CONSTRAINT chk_transition_change CHECK (from_status <> to_status);

ALTER TABLE represents
    ADD CONSTRAINT chk_represents_side CHECK (side IN ('PETITIONER','RESPONDENT'));
    -- The PRIMARY KEY (case_id, lawyer_id) already stops one lawyer appearing
    -- for BOTH sides of the same case (a conflict of interest).

/* ---------------------------- HEARINGS ------------------------------------- */
ALTER TABLE hearing
    ADD CONSTRAINT uq_hearing_no_per_case UNIQUE (case_id, hearing_no),
    -- Needed so verdict can use a composite FK (hearing_id, case_id).
    ADD CONSTRAINT uq_hearing_id_case     UNIQUE (hearing_id, case_id),
    ADD CONSTRAINT chk_hearing_no_positive CHECK (hearing_no > 0),
    ADD CONSTRAINT chk_hearing_status     CHECK (status IN ('SCHEDULED','COMPLETED','ADJOURNED','CANCELLED')),
    ADD CONSTRAINT chk_hearing_time_order CHECK (scheduled_end > scheduled_start),
    ADD CONSTRAINT chk_hearing_max_length CHECK (scheduled_end - scheduled_start <= INTERVAL '8 hours'),

    /* EXCLUSION CONSTRAINTS - the strongest rule in the project.
       "No two ACTIVE hearings may have the same judge AND overlapping time ranges."
       tstzrange(start, end, '[)') = half-open range, so 10:00-11:00 and
       11:00-12:00 do NOT overlap (back-to-back hearings are allowed).
       Unlike a trigger, an exclusion constraint is enforced by an index, so it
       stays correct even when two users book at the same instant. */
    ADD CONSTRAINT excl_judge_no_double_booking EXCLUDE USING gist (
        judge_id WITH =,
        tstzrange(scheduled_start, scheduled_end, '[)') WITH &&
    ) WHERE (status IN ('SCHEDULED','COMPLETED')),

    ADD CONSTRAINT excl_courtroom_no_double_booking EXCLUDE USING gist (
        courtroom_id WITH =,
        tstzrange(scheduled_start, scheduled_end, '[)') WITH &&
    ) WHERE (status IN ('SCHEDULED','COMPLETED'));

/* ---------------------------- VERDICT & APPEAL ----------------------------- */
ALTER TABLE verdict
    -- One final verdict per case. (In v1 hearing outcomes like "Requested more
    -- time" were stored as verdicts; those now live in hearing.outcome_notes.)
    ADD CONSTRAINT uq_verdict_per_case UNIQUE (case_id),
    ADD CONSTRAINT fk_verdict_case     FOREIGN KEY (case_id) REFERENCES legal_case(case_id),
    -- Composite FK: the hearing must exist AND belong to the same case.
    ADD CONSTRAINT fk_verdict_hearing_same_case
        FOREIGN KEY (hearing_id, case_id) REFERENCES hearing(hearing_id, case_id),
    ADD CONSTRAINT chk_verdict_type CHECK (verdict_type IN (
        'CONVICTED','ACQUITTED','IN_FAVOUR_OF_PETITIONER','IN_FAVOUR_OF_RESPONDENT',
        'DISMISSED','SETTLED'));

ALTER TABLE appeal
    ADD CONSTRAINT chk_appeal_courts_differ CHECK (from_court_id <> to_court_id),
    ADD CONSTRAINT chk_appeal_status CHECK (appeal_status IN ('FILED','ADMITTED','ALLOWED','DISMISSED','WITHDRAWN')),
    ADD CONSTRAINT chk_appeal_decided_after_filed CHECK (decided_on >= filed_on),
    ADD CONSTRAINT chk_appeal_dates_not_future CHECK (filed_on <= CURRENT_DATE AND decided_on <= CURRENT_DATE),
    -- Final statuses must have a decision date; open appeals must not.
    ADD CONSTRAINT chk_appeal_decision_consistency CHECK (
        (appeal_status IN ('ALLOWED','DISMISSED','WITHDRAWN')) = (decided_on IS NOT NULL));

-- Partial UNIQUE index: at most ONE open appeal per case at any time.
-- (A normal UNIQUE(case_id) would wrongly block a second appeal to the Supreme
--  Court after the High Court appeal is decided.)
CREATE UNIQUE INDEX uq_one_open_appeal_per_case
    ON appeal (case_id) WHERE appeal_status IN ('FILED','ADMITTED');

/* ---------------------------- DOCUMENTS ------------------------------------ */
ALTER TABLE document
    ADD CONSTRAINT chk_document_type CHECK (doc_type IN (
        'Petition','Evidence','Affidavit','Written Statement','Vakalatnama',
        'Court Order','Judgment Copy','Appeal Memo','Other')),
    ADD CONSTRAINT chk_document_size CHECK (file_size_bytes BETWEEN 1 AND 104857600),  -- 100 MB
    ADD CONSTRAINT chk_document_path CHECK (file_path ~ '^/.+\.(pdf|jpg|jpeg|png|docx)$');

-- The same file path may not be attached twice (ignoring soft-deleted rows).
CREATE UNIQUE INDEX uq_document_active_path ON document (file_path) WHERE NOT is_deleted;

/* ---------------------------- PAYMENTS ------------------------------------- */
ALTER TABLE payment
    ADD CONSTRAINT uq_payment_transaction_ref UNIQUE (transaction_ref),
    ADD CONSTRAINT chk_payment_type   CHECK (payment_type IN ('COURT_FEE','LAWYER_FEE','FINE','OTHER')),
    ADD CONSTRAINT chk_payment_amount CHECK (amount > 0 AND amount < 100000000),
    ADD CONSTRAINT chk_payment_currency CHECK (currency ~ '^[A-Z]{3}$'),
    ADD CONSTRAINT chk_payment_status CHECK (status IN ('PENDING','PAID','FAILED','REFUNDED')),
    ADD CONSTRAINT chk_payment_method CHECK (payment_method IN ('UPI','CARD','NET_BANKING','CHEQUE','CASH','DD')),
    -- Money that was received must have a timestamp; unpaid money must not.
    ADD CONSTRAINT chk_payment_paid_at CHECK ((status IN ('PAID','REFUNDED')) = (paid_at IS NOT NULL)),
    -- A PAID record needs proof: a method and a transaction reference.
    ADD CONSTRAINT chk_payment_paid_proof CHECK (
        status NOT IN ('PAID','REFUNDED') OR (payment_method IS NOT NULL AND transaction_ref IS NOT NULL)),
    -- lawyer_id is required for LAWYER_FEE and forbidden otherwise.
    ADD CONSTRAINT chk_payment_lawyer_fee CHECK ((payment_type = 'LAWYER_FEE') = (lawyer_id IS NOT NULL)),
    -- Composite FK to represents: you can only pay a lawyer who is ON this case.
    -- (MATCH SIMPLE: when lawyer_id is NULL the FK is simply not checked.)
    ADD CONSTRAINT fk_payment_lawyer_on_case
        FOREIGN KEY (case_id, lawyer_id) REFERENCES represents(case_id, lawyer_id);

/* ---------------------------- HISTORY & AUDIT ------------------------------ */
ALTER TABLE case_history
    ADD CONSTRAINT chk_history_real_change CHECK (old_status IS DISTINCT FROM new_status);

ALTER TABLE audit_log
    ADD CONSTRAINT chk_audit_operation CHECK (operation IN ('I','U','D'));

/* ---------------------------- STATE MACHINE DATA --------------------------- */
INSERT INTO case_status_transition (from_status, to_status) VALUES
    ('FILED',        'IN_PROGRESS'),   -- first hearing held
    ('FILED',        'ON_HOLD'),       -- e.g. stay order from a higher court
    ('FILED',        'CLOSED'),        -- withdrawn / settled before any hearing
    ('IN_PROGRESS',  'ON_HOLD'),
    ('IN_PROGRESS',  'CLOSED'),        -- verdict, settlement, withdrawal
    ('ON_HOLD',      'IN_PROGRESS'),
    ('ON_HOLD',      'CLOSED'),
    ('CLOSED',       'UNDER_APPEAL'),  -- appeal filed against the verdict
    ('UNDER_APPEAL', 'CLOSED');        -- appeal decided or withdrawn
