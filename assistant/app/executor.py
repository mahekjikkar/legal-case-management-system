"""Runs a checked query as the read-only role, safely and with limits.

- The connection is opened READ ONLY, on top of the role's own default.
- statement_timeout is set per transaction, below the role's ceiling.
- The query runs through a server-side cursor (DECLARE ... CURSOR FOR), which
  PostgreSQL only accepts for a single SELECT/VALUES without data-modifying
  CTEs: one more independent check that nothing but a read can run.
- Only max_rows + 1 rows are fetched, so a huge result can't exhaust memory;
  the extra row tells us the result was truncated.
- The transaction is always rolled back.
"""
from __future__ import annotations

import datetime as dt
import uuid
from dataclasses import dataclass
from decimal import Decimal

import psycopg
from psycopg import errors


class QueryError(RuntimeError):
    """The database rejected or aborted the query. Message is safe to show."""


class QueryTimeout(QueryError):
    pass


@dataclass
class QueryResult:
    columns: list[str]
    column_types: list[str]     # "number" | "date" | "text" | "bool"
    rows: list[list]
    truncated: bool


def _json_value(v):
    if v is None or isinstance(v, (bool, int, float, str)):
        return v
    if isinstance(v, Decimal):
        return float(v)
    if isinstance(v, (dt.datetime, dt.date, dt.time)):
        return v.isoformat()
    if isinstance(v, dt.timedelta):
        return str(v)
    return str(v)


def _kind(values: list) -> str:
    sample = [v for v in values if v is not None]
    if not sample:
        return "text"
    if all(isinstance(v, bool) for v in sample):
        return "bool"
    if all(isinstance(v, (int, float, Decimal)) and not isinstance(v, bool) for v in sample):
        return "number"
    if all(isinstance(v, (dt.date, dt.datetime)) for v in sample):
        return "date"
    return "text"


def run_query(database_url: str, sql: str, max_rows: int, statement_timeout_ms: int) -> QueryResult:
    try:
        conn = psycopg.connect(database_url, connect_timeout=10, application_name="lcms-assistant")
    except psycopg.OperationalError:
        raise QueryError("Could not connect to the database.") from None
    try:
        conn.read_only = True
        with conn.transaction(force_rollback=True):
            conn.execute("SELECT set_config('statement_timeout', %s, true)", (str(statement_timeout_ms),))
            with conn.cursor(name=f"q_{uuid.uuid4().hex[:12]}") as cur:
                cur.execute(sql)
                raw = cur.fetchmany(max_rows + 1)
                columns = [d.name for d in (cur.description or [])]
    except errors.QueryCanceled:
        raise QueryTimeout(f"The query took longer than {statement_timeout_ms / 1000:g} s and was stopped.") from None
    except errors.InsufficientPrivilege as e:
        raise QueryError(f"Permission denied: {e.diag.message_primary}. That data is not available to the assistant.") from None
    except psycopg.Error as e:
        msg = e.diag.message_primary or type(e).__name__
        hint = f" Hint: {e.diag.message_hint}" if e.diag.message_hint else ""
        raise QueryError(f"{msg}.{hint}") from None
    finally:
        conn.close()

    truncated = len(raw) > max_rows
    raw = raw[:max_rows]
    kinds = [_kind([r[i] for r in raw]) for i in range(len(columns))]
    rows = [[_json_value(v) for v in r] for r in raw]
    return QueryResult(columns=columns, column_types=kinds, rows=rows, truncated=truncated)
