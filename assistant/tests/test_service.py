"""End-to-end tests of the question -> SQL -> result pipeline.

The LLM is replaced by ScriptedLLM, so these tests are deterministic and free.
They run against the real seed database as the read-only role.
"""
import psycopg
import pytest

from app.executor import QueryError, QueryTimeout, run_query
from app.llm import parse_answer
from app.service import QueryAssistant, choose_chart
from conftest import ScriptedLLM


def make(db_url, schema, llm, max_rows=200, timeout_ms=3000, attempts=2):
    return QueryAssistant(llm, schema, lambda sql: run_query(db_url, sql, max_rows, timeout_ms), attempts)


# ---------------------------------------------------------------- happy path
def test_answers_a_question(db_url, schema):
    llm = ScriptedLLM({
        "sql": "SELECT court_name, open_cases FROM v_court_workload ORDER BY open_cases DESC",
        "explanation": "Open cases per court.",
        "chart": {"type": "bar", "x": "court_name", "y": ["open_cases"]},
    })
    r = make(db_url, schema, llm).ask("Which courts have the most open cases?")
    assert r.ok and r.error is None
    assert r.columns == ["court_name", "open_cases"]
    assert r.column_types == ["text", "number"]
    assert len(r.rows) == 11                     # 11 courts in the seed data
    assert r.chart == {"type": "bar", "x": "court_name", "y": ["open_cases"]}
    assert len(r.attempts) == 1


def test_prompt_contains_schema_but_not_hidden_data(db_url, schema):
    llm = ScriptedLLM({"sql": "SELECT 1 AS x", "explanation": "", "chart": {"type": "none"}})
    make(db_url, schema, llm).ask("anything")
    system = llm.calls[0][0]["content"]
    assert "v_court_workload" in system and "legal_case" in system
    assert "audit_log" not in system
    assert "phone_no" not in system and "email" not in system and "pincode" not in system


# ---------------------------------------------------------------- self-repair
def test_repairs_a_wrong_column_once(db_url, schema):
    llm = ScriptedLLM(
        {"sql": "SELECT court_nme FROM court", "explanation": "typo"},
        {"sql": "SELECT court_name FROM court ORDER BY 1", "explanation": "Court names."},
    )
    r = make(db_url, schema, llm).ask("List the courts")
    assert r.ok
    assert len(r.attempts) == 2 and "court_nme" in r.attempts[0].error
    feedback = llm.calls[1][-1]["content"]
    assert "rejected" in feedback and "court_nme" in feedback


def test_repairs_after_guard_rejection(db_url, schema):
    llm = ScriptedLLM(
        {"sql": "SELECT * FROM audit_log", "explanation": ""},
        {"sql": "SELECT count(*) AS changes FROM case_history", "explanation": "Status changes."},
    )
    r = make(db_url, schema, llm).ask("How many changes were made?")
    assert r.ok and r.rows[0][0] > 0
    assert "not available" in r.attempts[0].error


def test_gives_up_after_max_attempts(db_url, schema):
    bad = {"sql": "DELETE FROM payment", "explanation": ""}
    llm = ScriptedLLM(bad, bad)
    r = make(db_url, schema, llm).ask("delete everything")
    assert not r.ok and len(r.attempts) == 2 and len(llm.calls) == 2
    assert "SELECT" in r.error


def test_model_can_decline(db_url, schema):
    llm = ScriptedLLM({"sql": None, "explanation": "There is no weather data in this database."})
    r = make(db_url, schema, llm).ask("Will it rain tomorrow?")
    assert not r.ok and "weather" in r.error


def test_garbage_from_model_is_handled(db_url, schema):
    r = make(db_url, schema, ScriptedLLM("Sure! I think you should look at the courts.")).ask("courts?")
    assert not r.ok and "JSON" in r.error


# ---------------------------------------------------------------- limits
def test_row_limit_and_truncation(db_url):
    res = run_query(db_url, "SELECT hearing_id FROM hearing ORDER BY hearing_id", max_rows=5, statement_timeout_ms=3000)
    assert len(res.rows) == 5 and res.truncated
    assert [r[0] for r in res.rows] == sorted(r[0] for r in res.rows)


def test_statement_timeout(db_url):
    with pytest.raises(QueryTimeout):
        run_query(db_url, "SELECT count(*) FROM generate_series(1, 2000000000)", 10, statement_timeout_ms=500)


# ---------------------------------------------------------------- the database layer on its own
# These bypass the guard entirely, to prove the role is safe even if the guard had a bug.
@pytest.mark.parametrize("sql, expected", [
    ("SELECT * FROM audit_log", "Permission denied"),
    ("SELECT email FROM lawyer", "Permission denied"),
    ("SELECT phone_no FROM petitioner_phone", "Permission denied"),
    ("WITH x AS (DELETE FROM payment RETURNING *) SELECT * FROM x", ""),
    ("SELECT 1; DELETE FROM payment", ""),
])
def test_database_role_blocks_what_the_guard_blocks(db_url, sql, expected):
    with pytest.raises(QueryError) as e:
        run_query(db_url, sql, 10, 3000)
    assert expected in str(e.value)


def test_role_cannot_write_even_outside_the_app(db_url):
    with psycopg.connect(db_url, autocommit=True) as conn:
        with pytest.raises(psycopg.errors.ReadOnlySqlTransaction):
            conn.execute("UPDATE legal_case SET priority = 'LOW'")
        conn.execute("SET default_transaction_read_only = off")        # even if it switches read-only off...
        with pytest.raises(psycopg.errors.InsufficientPrivilege):      # ...it has no write privileges
            conn.execute("UPDATE legal_case SET priority = 'LOW'")


# ---------------------------------------------------------------- pure helpers (no DB)
def test_parse_answer_variants():
    assert parse_answer('{"sql": "SELECT 1", "explanation": "x"}').sql == "SELECT 1"
    assert parse_answer('```json\n{"sql": "SELECT 2"}\n```').sql == "SELECT 2"
    assert parse_answer('Here you go: {"sql": "SELECT 3", "chart": {"type": "bar"}} hope it helps').sql == "SELECT 3"
    assert parse_answer('{"sql": null, "explanation": "no"}').sql is None


def test_choose_chart_falls_back_when_suggestion_is_wrong():
    cols, kinds = ["court_name", "open_cases"], ["text", "number"]
    assert choose_chart({"type": "bar", "x": "nope", "y": ["open_cases"]}, cols, kinds, 5) == \
        {"type": "bar", "x": "court_name", "y": ["open_cases"]}
    assert choose_chart({"type": "line", "x": "month", "y": ["n"]}, ["month", "n"], ["date", "number"], 12)["type"] == "line"
    assert choose_chart({"type": "pie", "x": "court_name", "y": ["open_cases"]}, cols, kinds, 11)["type"] == "bar"
    assert choose_chart({}, ["x"], ["number"], 1) == {"type": "none"}
