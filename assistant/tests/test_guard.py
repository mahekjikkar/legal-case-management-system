"""Unit tests for the SQL guard. No database or LLM needed."""
import pytest

from app.guard import UnsafeSQLError, check_sql

ALLOWED = frozenset({
    "app_user", "appeal", "case_history", "court", "courtroom", "document", "hearing", "judge",
    "lawyer", "legal_case", "payment", "petitioner", "represents", "verdict",
    "v_court_workload", "v_active_cases", "v_lawyer_dashboard", "mv_monthly_case_stats",
})


@pytest.mark.parametrize("sql", [
    "SELECT court_name, open_cases FROM v_court_workload ORDER BY open_cases DESC LIMIT 5",
    "select count(*) from legal_case where case_status in ('FILED','IN_PROGRESS','ON_HOLD');",
    "SELECT * FROM lcms.legal_case LIMIT 3",
    # CTE + window function + FILTER
    """WITH monthly AS (
         SELECT date_trunc('month', filing_date)::date AS m, count(*) AS n FROM legal_case GROUP BY 1)
       SELECT m, n, sum(n) OVER (ORDER BY m) AS running_total FROM monthly ORDER BY m""",
    "SELECT court_id, count(*) FILTER (WHERE case_status = 'CLOSED') AS closed FROM legal_case GROUP BY court_id",
    "SELECT verdict_winner(verdict_type) AS side, count(*) FROM verdict GROUP BY 1",
    "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY amount) FROM payment",
    "SELECT case_type FROM legal_case UNION SELECT 'Other'",
    "SELECT age(now(), filing_date::timestamp) FROM legal_case LIMIT 1",
    "SELECT d::date FROM generate_series(DATE '2025-01-01', DATE '2025-12-01', INTERVAL '1 month') AS g(d)",
    "SELECT u.full_name FROM judge j JOIN app_user u ON u.user_id = j.judge_id",
])
def test_allows_read_queries(sql):
    checked = check_sql(sql, ALLOWED)
    assert not checked.sql.endswith(";")


@pytest.mark.parametrize("sql, fragment", [
    ("INSERT INTO court VALUES (99)", "SELECT"),
    ("UPDATE legal_case SET case_status = 'CLOSED'", "SELECT"),
    ("DELETE FROM payment", "SELECT"),
    ("DROP TABLE legal_case", "SELECT"),
    ("TRUNCATE hearing", "SELECT"),
    ("SELECT 1; DROP TABLE legal_case", "one SQL statement"),
    ("SELECT 1; SELECT 2", "one SQL statement"),
    ("WITH gone AS (DELETE FROM payment RETURNING *) SELECT * FROM gone", "DELETE"),
    ("SELECT * INTO stolen FROM legal_case", "INTO"),
    ("SELECT * FROM legal_case FOR UPDATE", "LOCK"),
    ("SET statement_timeout = 0", "SELECT"),
    ("COPY legal_case TO '/tmp/x'", "SELECT"),
    ("CALL register_case('x')", "SELECT"),
    ("DO $$ BEGIN DELETE FROM payment; END $$", "SELECT"),
    ("EXPLAIN ANALYZE DELETE FROM payment", "SELECT"),
    ("GRANT ALL ON legal_case TO public", "SELECT"),
])
def test_rejects_writes_and_commands(sql, fragment):
    with pytest.raises(UnsafeSQLError) as e:
        check_sql(sql, ALLOWED)
    assert fragment.lower() in str(e.value).lower()


@pytest.mark.parametrize("sql", [
    "SELECT * FROM audit_log",                      # deliberately hidden
    "SELECT * FROM petitioner_email",
    "SELECT * FROM pg_catalog.pg_user",
    "SELECT * FROM pg_shadow",
    "SELECT * FROM information_schema.tables",
    "SELECT * FROM public.secrets",
    "SELECT * FROM otherdb.lcms.legal_case",
    "SELECT * FROM legal_case WHERE case_id IN (SELECT row_pk::int FROM audit_log)",
])
def test_rejects_unknown_or_hidden_relations(sql):
    with pytest.raises(UnsafeSQLError):
        check_sql(sql, ALLOWED)


@pytest.mark.parametrize("sql", [
    "SELECT pg_sleep(30)",
    "SELECT PG_SLEEP (30)",
    "SELECT set_config('statement_timeout', '0', false)",
    "SELECT current_setting('server_version')",
    "SELECT lo_import('/etc/passwd')",
    "SELECT pg_read_file('/etc/passwd')",
    "SELECT dblink('host=evil', 'select 1')",
    "SELECT nextval('legal_case_case_id_seq')",
    "SELECT * FROM legal_case WHERE pg_terminate_backend(1234)",
    "SELECT register_case('a','b')",                # project function that writes
    "SELECT some_unknown_function(1)",
])
def test_rejects_dangerous_or_unknown_functions(sql):
    with pytest.raises(UnsafeSQLError):
        check_sql(sql, ALLOWED)


def test_cte_names_are_allowed_but_cannot_shadow_into_hidden_tables():
    check_sql("WITH audit_log AS (SELECT 1 AS x) SELECT x FROM audit_log", ALLOWED)  # harmless: it's the CTE
    with pytest.raises(UnsafeSQLError):
        check_sql("WITH a AS (SELECT * FROM audit_log) SELECT * FROM a", ALLOWED)
    with pytest.raises(UnsafeSQLError):   # schema-qualified name is the real table, not the CTE
        check_sql("WITH audit_log AS (SELECT 1 AS x) SELECT * FROM lcms.audit_log", ALLOWED)


@pytest.mark.parametrize("sql", ["", "   ", ";", "SELEC * FRM legal_case", "x" * 6000])
def test_rejects_empty_garbage_and_huge(sql):
    with pytest.raises(UnsafeSQLError):
        check_sql(sql, ALLOWED)
