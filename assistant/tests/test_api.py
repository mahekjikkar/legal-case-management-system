"""HTTP layer: validation, rate limiting, error handling. No database or LLM needed."""
from fastapi.testclient import TestClient

from app.config import Settings
from app.executor import QueryResult
from app.main import create_app
from app.schema_context import SchemaContext
from conftest import ScriptedLLM

SCHEMA = SchemaContext(relations=frozenset({"court"}), prompt_text="court (table): court_id integer, court_name text")
GOOD = {"sql": "SELECT court_name, 1 AS n FROM court", "explanation": "Courts.", "chart": {"type": "none"}}


def fake_runner(sql):
    return QueryResult(columns=["court_name", "n"], column_types=["text", "number"],
                       rows=[["A", 1], ["B", 1]], truncated=False)


def client(llm, per_minute=10):
    s = Settings(database_url="", llm_base_url="", llm_api_key="", llm_model="", rate_limit_per_minute=per_minute)
    return TestClient(create_app(s, llm=llm, runner=fake_runner, schema=SCHEMA))


def test_ask_ok():
    r = client(ScriptedLLM(GOOD)).post("/api/ask", json={"question": "list courts"})
    assert r.status_code == 200
    body = r.json()
    assert body["ok"] and body["rows"] == [["A", 1], ["B", 1]] and body["sql"].startswith("SELECT")


def test_rejects_long_and_short_questions():
    c = client(ScriptedLLM())
    assert c.post("/api/ask", json={"question": "x" * 301}).status_code == 400
    assert c.post("/api/ask", json={"question": "a"}).status_code == 422


def test_rate_limit():
    c = client(ScriptedLLM(GOOD, GOOD, GOOD), per_minute=2)
    assert c.post("/api/ask", json={"question": "list courts"}).status_code == 200
    assert c.post("/api/ask", json={"question": "list courts"}).status_code == 200
    r = c.post("/api/ask", json={"question": "list courts"})
    assert r.status_code == 429


def test_unconfigured_server_returns_503_not_500():
    s = Settings(database_url="postgresql://nobody@127.0.0.1:1/none", llm_base_url="", llm_api_key="", llm_model="")
    c = TestClient(create_app(s))
    assert c.get("/api/health").json() == {"status": "ok"}
    assert c.post("/api/ask", json={"question": "list courts"}).status_code == 503


def test_serves_ui():
    c = client(ScriptedLLM())
    assert "Ask the court database" in c.get("/").text
    assert c.get("/api/examples").json()["questions"]
