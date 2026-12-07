"""Measure how often the assistant gets the RIGHT answer, not just a query that runs.

For each question in questions.jsonl the assistant (with the real LLM) answers,
and the reference SQL is run too. The two results match when they contain the
same rows, comparing values only (column names, column order and row order are
ignored; numbers are rounded to 1 decimal place). Questions whose reference is
null must be DECLINED or blocked (e.g. asking for e-mail addresses).

    cd assistant
    python -m eval.run_eval              # uses DATABASE_URL and LLM_* from the environment / .env

Free-tier LLMs have per-minute limits, so a pause is added between questions.
"""
from __future__ import annotations

import json
import sys
import time
from collections import Counter
from pathlib import Path

import psycopg

from app.config import Settings
from app.executor import run_query
from app.llm import OpenAICompatibleClient
from app.schema_context import load_schema_context
from app.service import QueryAssistant

HERE = Path(__file__).resolve().parent


def _norm(v):
    if isinstance(v, float):
        return f"{round(v, 1):g}"
    return "" if v is None else str(v)


def signature(rows: list[list]) -> Counter:
    """Order-insensitive fingerprint of a result: a multiset of value-multisets."""
    return Counter(tuple(sorted(_norm(v) for v in r)) for r in rows)


def main(pause_s: float = 4.0) -> int:
    s = Settings.from_env()
    with psycopg.connect(s.database_url) as conn:
        schema = load_schema_context(conn)
    llm = OpenAICompatibleClient(s.llm_base_url, s.llm_api_key, s.llm_model, s.llm_timeout_s,
                                 s.llm_reasoning_effort, s.llm_force_ipv4)
    runner = lambda sql: run_query(s.database_url, sql, 1000, s.statement_timeout_ms)  # noqa: E731
    assistant = QueryAssistant(llm, schema, runner, s.max_attempts)

    cases = [json.loads(line) for line in (HERE / "questions.jsonl").read_text().splitlines() if line.strip()]
    passed, ran, repaired, total_ms = 0, 0, 0, 0
    for i, case in enumerate(cases, 1):
        r = assistant.ask(case["question"])
        total_ms += r.elapsed_ms
        ran += r.ok
        repaired += r.ok and len(r.attempts) > 1
        if case["reference_sql"] is None:
            good = not r.ok
            verdict = "PASS (declined)" if good else "FAIL (should have been refused)"
        else:
            ref = runner(case["reference_sql"])
            good = r.ok and signature(r.rows) == signature(ref.rows)
            verdict = "PASS" if good else ("FAIL (wrong result)" if r.ok else f"FAIL ({r.error})")
        passed += good
        print(f"[{i:2}/{len(cases)}] {verdict:<34} {case['question']}")
        if not good and r.sql:
            print("        generated:", " ".join(r.sql.split())[:220])
        time.sleep(pause_s)

    n = len(cases)
    print(f"\nCorrect: {passed}/{n} ({100 * passed / n:.0f}%) · ran without error: {ran}/{n} · "
          f"fixed by self-repair: {repaired} · avg latency: {total_ms / n / 1000:.1f} s")
    return 0 if passed == n else 1


if __name__ == "__main__":
    sys.exit(main())
