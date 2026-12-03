import json
import os
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

# Integration tests connect AS THE READ-ONLY ROLE, e.g.
#   TEST_DATABASE_URL=postgresql://lcms_assistant:<password>@localhost/legal_cms
DB_URL = os.environ.get("TEST_DATABASE_URL")
needs_db = pytest.mark.skipif(not DB_URL, reason="TEST_DATABASE_URL not set")


class ScriptedLLM:
    """Stands in for the real model: returns pre-written replies in order."""

    def __init__(self, *replies):
        self.replies = [r if isinstance(r, str) else json.dumps(r) for r in replies]
        self.calls: list[list[dict]] = []

    def complete(self, messages):
        self.calls.append(messages)
        if not self.replies:
            raise AssertionError("LLM called more times than expected")
        return self.replies.pop(0)


@pytest.fixture
def db_url():
    if not DB_URL:
        pytest.skip("TEST_DATABASE_URL not set")
    return DB_URL


@pytest.fixture
def schema(db_url):
    import psycopg
    from app.schema_context import load_schema_context
    with psycopg.connect(db_url) as conn:
        return load_schema_context(conn)
