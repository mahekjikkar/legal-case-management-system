"""SQL guardrail: decide whether LLM-generated SQL is safe to run.

This is the FIRST line of defence. The database role (sql/12_assistant_role.sql)
is the last one: read-only transactions, SELECT-only grants, column-level
privacy and a statement timeout. Both layers must agree before anything runs,
so a gap in one is covered by the other.

Rules enforced here:
  1. exactly one statement, and it must be a query (SELECT / WITH / UNION ...)
  2. no data-changing or session-changing syntax anywhere in the tree
     (INSERT/UPDATE/DELETE in a CTE, SELECT INTO, FOR UPDATE, SET, COPY, ...)
  3. only relations the assistant role is allowed to read (plus CTE names);
     nothing from pg_catalog, information_schema or other schemas
  4. only known functions: standard SQL functions sqlglot recognises, plus a
     short allow-list of PostgreSQL / project functions. Anything unknown
     (pg_sleep, set_config, lo_import, dblink, ...) is rejected.
"""
from __future__ import annotations

import re
from dataclasses import dataclass

import sqlglot
from sqlglot import exp
from sqlglot.errors import ParseError

MAX_SQL_CHARS = 5000

# Node types that must never appear anywhere in the query tree.
_FORBIDDEN_NAMES = [
    "Insert", "Update", "Delete", "Merge", "Create", "Drop", "Alter", "TruncateTable",
    "Command", "Copy", "Set", "Into", "Lock", "Grant", "Revoke", "Transaction",
    "Commit", "Rollback", "Use", "Pragma", "LoadData", "Analyze", "Cache", "Uncache",
]
FORBIDDEN_NODES = tuple(getattr(exp, n) for n in _FORBIDDEN_NAMES if hasattr(exp, n))

# Functions sqlglot does not model as a typed expression ("Anonymous") are
# rejected unless listed here.
ALLOWED_UNTYPED_FUNCTIONS = frozenset({
    # project helpers (read-only, see sql/07_views.sql and 04_functions_procedures.sql)
    "verdict_winner", "get_case_timeline",
    # PostgreSQL date/time and text helpers that sqlglot keeps untyped
    "age", "date_part", "justify_days", "justify_interval", "make_date", "to_date",
    "to_timestamp", "initcap", "split_part", "width_bucket", "nullif", "generate_series",
    "percent_rank", "cume_dist", "array_to_string", "regexp_replace", "btrim",
    "format", "length", "position", "translate", "date_bin",
})

# Belt and braces: names that are never allowed even if a future sqlglot
# version starts modelling them as typed functions.
_DENY_RE = re.compile(
    r"\b(pg_\w+|lo_\w+|dblink\w*|set_config|current_setting|txid_\w+|query_to_xml\w*|"
    r"copy|vacuum|nextval|setval|currval|binary_upgrade_\w+)\s*\(",
    re.IGNORECASE,
)

ALLOWED_SCHEMAS = frozenset({"", "lcms"})


class UnsafeSQLError(ValueError):
    """The SQL was rejected; the message is safe to show and to feed back to the LLM."""


@dataclass(frozen=True)
class CheckedSQL:
    sql: str                    # the text that will be executed
    tables: tuple[str, ...]     # relations it reads (for logging)


def _cte_names(tree: exp.Expression) -> set[str]:
    return {cte.alias_or_name.lower() for cte in tree.find_all(exp.CTE)}


def check_sql(sql: str, allowed_relations: frozenset[str] | set[str]) -> CheckedSQL:
    if not sql or not sql.strip():
        raise UnsafeSQLError("Empty query.")
    text = sql.strip().rstrip(";").strip()
    if len(text) > MAX_SQL_CHARS:
        raise UnsafeSQLError(f"Query is longer than {MAX_SQL_CHARS} characters.")

    m = _DENY_RE.search(text)
    if m:
        raise UnsafeSQLError(f"Function '{m.group(1)}' is not allowed.")

    try:
        statements = [s for s in sqlglot.parse(text, read="postgres") if s is not None]
    except ParseError as e:
        raise UnsafeSQLError(f"Could not parse the query: {str(e).splitlines()[0]}") from None

    if len(statements) != 1:
        raise UnsafeSQLError("Exactly one SQL statement is allowed.")
    tree = statements[0]
    if not isinstance(tree, exp.Query):
        raise UnsafeSQLError("Only SELECT queries are allowed.")

    for node in tree.walk():
        if isinstance(node, FORBIDDEN_NODES):
            raise UnsafeSQLError(f"'{node.key.upper()}' is not allowed; the assistant is read-only.")

    real = {r.lower() for r in allowed_relations}
    ctes = _cte_names(tree)
    tables: list[str] = []
    for table in tree.find_all(exp.Table):
        if isinstance(table.this, exp.Func):        # table function, e.g. generate_series(...)
            continue                                # checked with the other functions below
        name = table.name.lower()
        schema = (table.db or "").lower()
        if table.catalog or schema not in ALLOWED_SCHEMAS:
            raise UnsafeSQLError(f"Relation '{table.sql()}' is outside the lcms schema.")
        # A schema-qualified name always means the real relation, never a CTE.
        visible = real if schema else real | ctes
        if name not in visible:
            raise UnsafeSQLError(f"Relation '{name}' does not exist or is not available to the assistant.")
        tables.append(name)

    for func in tree.find_all(exp.Func):
        if isinstance(func, exp.Anonymous):
            fname = func.name.lower()
            if fname not in ALLOWED_UNTYPED_FUNCTIONS:
                raise UnsafeSQLError(f"Function '{fname}' is not allowed.")

    return CheckedSQL(sql=text, tables=tuple(sorted(set(tables))))
