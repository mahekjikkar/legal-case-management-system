"""Question -> SQL -> checked -> executed -> chart, with one self-repair attempt.

If the generated SQL is rejected by the guard or fails in the database, the
error message is sent back to the model once so it can fix its own query
(e.g. a misspelt column). That single retry fixes most first-try mistakes
without letting a bad question loop forever.
"""
from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Callable

from .executor import QueryError, QueryResult, QueryTimeout
from .guard import UnsafeSQLError, check_sql
from .llm import LLMAnswer, LLMClient, LLMError, build_messages, parse_answer
from .schema_context import SchemaContext

Runner = Callable[[str], QueryResult]


@dataclass
class Attempt:
    sql: str | None
    error: str | None


@dataclass
class AskResult:
    ok: bool
    question: str
    sql: str | None = None
    explanation: str = ""
    columns: list[str] = field(default_factory=list)
    column_types: list[str] = field(default_factory=list)
    rows: list[list] = field(default_factory=list)
    truncated: bool = False
    chart: dict = field(default_factory=lambda: {"type": "none"})
    error: str | None = None
    attempts: list[Attempt] = field(default_factory=list)
    elapsed_ms: int = 0


def choose_chart(suggested: dict, columns: list[str], kinds: list[str], n_rows: int) -> dict:
    """Keep the model's chart only if it fits the actual result; otherwise pick one."""
    if n_rows < 2 or len(columns) < 2:
        return {"type": "none"}
    ctype = (suggested or {}).get("type")
    x = (suggested or {}).get("x")
    ys = [y for y in (suggested or {}).get("y") or [] if y in columns]
    if ctype in ("bar", "line", "pie") and x in columns and ys:
        ys = [y for y in ys if kinds[columns.index(y)] == "number"]
        if ys and not (ctype == "pie" and n_rows > 8):
            return {"type": ctype, "x": x, "y": ys[:3]}
    # Fallback: first non-numeric column as labels, first numeric column as values.
    label = next((c for c, k in zip(columns, kinds) if k in ("text", "date")), None)
    value = next((c for c, k in zip(columns, kinds) if k == "number"), None)
    if not label or not value:
        return {"type": "none"}
    return {"type": "line" if kinds[columns.index(label)] == "date" else "bar", "x": label, "y": [value]}


class QueryAssistant:
    def __init__(self, llm: LLMClient, schema: SchemaContext, runner: Runner, max_attempts: int = 2):
        self.llm = llm
        self.schema = schema
        self.runner = runner
        self.max_attempts = max(1, max_attempts)

    def ask(self, question: str) -> AskResult:
        t0 = time.monotonic()
        result = AskResult(ok=False, question=question)
        history: list[tuple[str, str]] = []

        for _ in range(self.max_attempts):
            try:
                reply = self.llm.complete(build_messages(self.schema.prompt_text, question, history))
                answer: LLMAnswer = parse_answer(reply)
            except LLMError as e:
                result.error = str(e)
                break

            result.explanation = answer.explanation
            if answer.sql is None:      # the model says the data can't answer this
                result.error = answer.explanation or "This question can't be answered from the available data."
                result.attempts.append(Attempt(None, result.error))
                break

            result.sql = answer.sql
            try:
                checked = check_sql(answer.sql, self.schema.relations)
                data = self.runner(checked.sql)
            except (UnsafeSQLError, QueryError) as e:
                result.attempts.append(Attempt(answer.sql, str(e)))
                result.error = str(e)
                if isinstance(e, QueryTimeout):
                    feedback = (f"That query was stopped: {e} Write a simpler, cheaper query "
                                "(use the summary views, filter earlier, avoid cross joins).")
                else:
                    feedback = (f"That query was rejected: {e} Fix it and reply with the corrected "
                                "JSON object only.")
                history.append((reply, feedback))
                continue

            result.attempts.append(Attempt(checked.sql, None))
            result.ok, result.error, result.sql = True, None, checked.sql
            result.columns, result.column_types = data.columns, data.column_types
            result.rows, result.truncated = data.rows, data.truncated
            result.chart = choose_chart(answer.chart, data.columns, data.column_types, len(data.rows))
            break

        result.elapsed_ms = int((time.monotonic() - t0) * 1000)
        return result
