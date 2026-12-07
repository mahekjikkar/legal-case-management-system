"""FastAPI app: serves the UI and the /api/ask endpoint.

Run locally:   uvicorn app.main:app --reload      (from the assistant/ folder)
"""
from __future__ import annotations

import json
import logging
import threading
import time
from collections import defaultdict, deque
from dataclasses import asdict
from pathlib import Path

import psycopg
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

from .config import Settings
from .executor import run_query
from .llm import LLMClient, OpenAICompatibleClient
from .schema_context import SchemaContext, load_schema_context
from .service import QueryAssistant, Runner

STATIC_DIR = Path(__file__).resolve().parent.parent / "static"

EXAMPLE_QUESTIONS = [
    "Which courts have the worst backlog right now?",
    "How many cases were filed and disposed each month in 2025?",
    "Which judges have the highest adjournment rate?",
    "How much was collected in court fees and lawyer fees by case type?",
    "Which lawyers have the best win rate in criminal cases?",
    "How many hearings are scheduled in the next 7 days, by court?",
    "What share of verdicts went to the petitioner versus the respondent?",
    "Which appeals were allowed, and from which court?",
]

log = logging.getLogger("lcms.assistant")
logging.basicConfig(level=logging.INFO, format="%(message)s")


class AskRequest(BaseModel):
    question: str = Field(..., min_length=3)


class RateLimiter:
    """Sliding one-minute window per client IP. In memory: fine for one instance."""

    def __init__(self, per_minute: int):
        self.per_minute = per_minute
        self._hits: dict[str, deque] = defaultdict(deque)
        self._lock = threading.Lock()

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        with self._lock:
            q = self._hits[key]
            while q and now - q[0] > 60:
                q.popleft()
            if len(q) >= self.per_minute:
                return False
            q.append(now)
            return True


def _client_ip(request: Request) -> str:
    fwd = request.headers.get("x-forwarded-for")
    if fwd:
        return fwd.split(",")[0].strip()
    return request.client.host if request.client else "unknown"


def create_app(
    settings: Settings | None = None,
    llm: LLMClient | None = None,
    runner: Runner | None = None,
    schema: SchemaContext | None = None,
) -> FastAPI:
    settings = settings or Settings.from_env()
    app = FastAPI(title="Legal CMS Query Assistant", docs_url="/api/docs", redoc_url=None)
    limiter = RateLimiter(settings.rate_limit_per_minute)
    state: dict = {"assistant": None, "schema": schema}
    init_lock = threading.Lock()

    def get_assistant() -> QueryAssistant:
        # Built lazily so the server still starts (and /api/health answers)
        # if the database or LLM settings are not ready yet.
        if state["assistant"] is None:
            with init_lock:
                if state["assistant"] is None:
                    sch = state["schema"]
                    if sch is None:
                        with psycopg.connect(settings.database_url, connect_timeout=10) as conn:
                            sch = load_schema_context(conn)
                    client = llm or OpenAICompatibleClient(
                        settings.llm_base_url, settings.llm_api_key, settings.llm_model, settings.llm_timeout_s,
                        settings.llm_reasoning_effort, settings.llm_force_ipv4)
                    run = runner or (lambda sql: run_query(
                        settings.database_url, sql, settings.max_rows, settings.statement_timeout_ms))
                    state["schema"] = sch
                    state["assistant"] = QueryAssistant(client, sch, run, settings.max_attempts)
        return state["assistant"]

    @app.get("/api/health")
    def health():
        return {"status": "ok"}

    @app.get("/api/examples")
    def examples():
        return {"questions": EXAMPLE_QUESTIONS}

    @app.post("/api/ask")
    def ask(body: AskRequest, request: Request):
        question = " ".join(body.question.split())
        if len(question) > settings.max_question_chars:
            raise HTTPException(400, f"Please keep questions under {settings.max_question_chars} characters.")
        if not limiter.allow(_client_ip(request)):
            raise HTTPException(429, "Too many questions. Please wait a minute and try again.")
        try:
            assistant = get_assistant()
        except Exception as e:      # configuration or connection problem
            log.error(json.dumps({"event": "init_failed", "error": type(e).__name__, "detail": str(e)[:200]}))
            raise HTTPException(503, "The assistant is not configured yet (database or LLM settings).") from None

        result = assistant.ask(question)
        log.info(json.dumps({
            "event": "ask", "ok": result.ok, "question": question, "sql": result.sql,
            "attempts": len(result.attempts), "rows": len(result.rows),
            "error": result.error, "ms": result.elapsed_ms,
        }))
        return JSONResponse(asdict(result))

    @app.get("/")
    def index():
        return FileResponse(STATIC_DIR / "index.html")

    app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")
    return app


app = create_app()
