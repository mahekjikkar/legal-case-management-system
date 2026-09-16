/* =============================================================================
   File 10 : INDEXES
   -----------------------------------------------------------------------------
   Indexes ALREADY created automatically by earlier files (don't duplicate them):
     * every PRIMARY KEY and UNIQUE constraint      (B-tree)
     * excl_judge_no_double_booking / excl_courtroom_no_double_booking (GiST)
     * uq_one_open_appeal_per_case, uq_document_active_path (partial unique)

   PostgreSQL does NOT index foreign-key columns automatically. Joins such as
   "hearings of this case" or "cases of this lawyer" therefore scan the whole
   table until we add the indexes below.

   Each index answers a specific query pattern used by the views, procedures
   and reports. Measured before/after in 11_performance_lab.sql;
   numbers in docs/09_indexing_and_performance.md.
   ============================================================================= */
SET search_path TO lcms, public;

/* ---------------- legal_case -------------------------------------------------- */
-- "Open cases of court X, oldest first" (pendency report, v_active_cases, R10).
-- Composite (court_id, filing_date) + PARTIAL (only open cases): the index is
-- small because most cases are closed, and it returns rows already sorted.
CREATE INDEX IF NOT EXISTS idx_case_open_by_court_filing
    ON legal_case (court_id, filing_date)
    WHERE case_status IN ('FILED','IN_PROGRESS','ON_HOLD');

-- FK columns used in joins / lookups
CREATE INDEX IF NOT EXISTS idx_case_judge_status ON legal_case (judge_id, case_status);   -- judge workload, auto-assignment
CREATE INDEX IF NOT EXISTS idx_case_petitioner   ON legal_case (petitioner_id);          -- "all cases of this client"
CREATE INDEX IF NOT EXISTS idx_case_filing_date  ON legal_case (filing_date);            -- date-range reports

/* ---------------- represents -------------------------------------------------- */
-- PK is (case_id, lawyer_id): great for "lawyers of a case", useless for
-- "cases of a lawyer" because lawyer_id is the SECOND column. Column order matters.
CREATE INDEX IF NOT EXISTS idx_represents_lawyer ON represents (lawyer_id, case_id);

/* ---------------- hearing ----------------------------------------------------- */
-- Case page: hearings of one case in date order. INCLUDE makes it a covering
-- index -> index-only scan, no table visit for status.
CREATE INDEX IF NOT EXISTS idx_hearing_case_start
    ON hearing (case_id, scheduled_start) INCLUDE (status);

-- Cause list / court diary: hearings in a courtroom on a given day.
CREATE INDEX IF NOT EXISTS idx_hearing_room_start ON hearing (courtroom_id, scheduled_start);

-- Judge diary between two dates.
CREATE INDEX IF NOT EXISTS idx_hearing_judge_start ON hearing (judge_id, scheduled_start);

-- "What is coming up?" - only SCHEDULED rows (a small fraction of all hearings).
CREATE INDEX IF NOT EXISTS idx_hearing_upcoming
    ON hearing (scheduled_start) WHERE status = 'SCHEDULED';

/* ---------------- document / payment / appeal / history ---------------------- */
CREATE INDEX IF NOT EXISTS idx_document_case ON document (case_id) WHERE NOT is_deleted;

CREATE INDEX IF NOT EXISTS idx_payment_case ON payment (case_id);
CREATE INDEX IF NOT EXISTS idx_payment_lawyer ON payment (lawyer_id) WHERE lawyer_id IS NOT NULL;
-- Collections work-queue: overdue invoices only.
CREATE INDEX IF NOT EXISTS idx_payment_pending_due ON payment (due_date) WHERE status = 'PENDING';

CREATE INDEX IF NOT EXISTS idx_appeal_case    ON appeal (case_id);
CREATE INDEX IF NOT EXISTS idx_verdict_hearing ON verdict (hearing_id);
CREATE INDEX IF NOT EXISTS idx_case_history_case ON case_history (case_id, changed_at);

/* ---------------- people -------------------------------------------------------- */
CREATE INDEX IF NOT EXISTS idx_judge_court ON judge (court_id);
-- Expression index for case-insensitive prefix search: WHERE lower(full_name) LIKE 'riya%'
-- text_pattern_ops lets LIKE 'abc%' use the index regardless of database collation.
CREATE INDEX IF NOT EXISTS idx_app_user_name_lower ON app_user (lower(full_name) text_pattern_ops);

/* ---------------- audit_log ----------------------------------------------------- */
-- BRIN (Block Range INdex): audit rows are appended in time order, so each disk
-- block covers a narrow time range. BRIN stores only min/max per block range ->
-- a few hundred KB instead of tens of MB for a B-tree, perfect for append-only logs.
CREATE INDEX IF NOT EXISTS brin_audit_log_changed_at ON audit_log USING brin (changed_at);
-- "History of this row": B-tree on (table_name, row_pk).
CREATE INDEX IF NOT EXISTS idx_audit_log_row ON audit_log (table_name, row_pk);

ANALYZE;   -- refresh planner statistics so the new indexes are considered correctly
