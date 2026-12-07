"""Settings, read from environment variables (see .env.example)."""
from __future__ import annotations

import os
from dataclasses import dataclass


def load_dotenv(path: str = ".env") -> None:
    """Minimal .env reader for local runs. Real environment variables win."""
    if not os.path.exists(path):
        return
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def _int(name: str, default: int) -> int:
    return int(os.environ.get(name, default))


@dataclass(frozen=True)
class Settings:
    # Connection string for the READ-ONLY lcms_assistant role (sql/12_assistant_role.sql).
    database_url: str
    # Any OpenAI-compatible chat-completions endpoint (Gemini, Groq, OpenRouter, Ollama, ...).
    llm_base_url: str
    llm_api_key: str
    llm_model: str
    llm_timeout_s: int = 90
    # Optional: "low" / "minimal" makes thinking models (e.g. Gemini 3) answer much faster.
    llm_reasoning_effort: str = ""
    # Use IPv4 only for LLM calls (fixes slow/failed connects on networks with broken IPv6).
    llm_force_ipv4: bool = False
    max_rows: int = 200            # rows returned to the browser
    statement_timeout_ms: int = 3000
    max_attempts: int = 2          # first try + one self-repair
    max_question_chars: int = 300
    rate_limit_per_minute: int = 10

    @classmethod
    def from_env(cls) -> "Settings":
        load_dotenv()
        return cls(
            database_url=os.environ.get("DATABASE_URL", ""),
            llm_base_url=os.environ.get("LLM_BASE_URL", "").rstrip("/"),
            llm_api_key=os.environ.get("LLM_API_KEY", ""),
            llm_model=os.environ.get("LLM_MODEL", ""),
            llm_timeout_s=_int("LLM_TIMEOUT_S", 90),
            llm_reasoning_effort=os.environ.get("LLM_REASONING_EFFORT", "").strip(),
            llm_force_ipv4=os.environ.get("LLM_FORCE_IPV4", "").strip().lower() in ("1", "true", "yes"),
            max_rows=_int("MAX_ROWS", 200),
            statement_timeout_ms=_int("STATEMENT_TIMEOUT_MS", 3000),
            max_attempts=_int("MAX_ATTEMPTS", 2),
            max_question_chars=_int("MAX_QUESTION_CHARS", 300),
            rate_limit_per_minute=_int("RATE_LIMIT_PER_MINUTE", 10),
        )
