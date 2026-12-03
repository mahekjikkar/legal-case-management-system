"""Builds the schema description the LLM sees.

The column list is read from the database AS THE ASSISTANT ROLE, using
has_column_privilege(). So the model is only ever told about what it can
actually query: hidden columns (e-mails, phone numbers) and the audit log
never appear in the prompt, and the guard's allow-list comes from the same
source, so the two can't drift apart.
"""
from __future__ import annotations

from dataclasses import dataclass

import psycopg

_COLUMNS_SQL = """
SELECT c.relname, c.relkind, a.attname, format_type(a.atttypid, a.atttypmod)
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_attribute a ON a.attrelid = c.oid
WHERE n.nspname = 'lcms'
  AND c.relkind IN ('r', 'v', 'm')
  AND a.attnum > 0 AND NOT a.attisdropped
  AND has_column_privilege(c.oid, a.attnum, 'SELECT')
ORDER BY c.relkind, c.relname, a.attnum
"""

_FKS_SQL = """
SELECT src.relname, sa.attname, dst.relname, da.attname
FROM pg_constraint k
JOIN pg_class src ON src.oid = k.conrelid
JOIN pg_class dst ON dst.oid = k.confrelid
JOIN pg_namespace n ON n.oid = src.relnamespace
JOIN LATERAL unnest(k.conkey, k.confkey) AS u(sk, dk) ON TRUE
JOIN pg_attribute sa ON sa.attrelid = src.oid AND sa.attnum = u.sk
JOIN pg_attribute da ON da.attrelid = dst.oid AND da.attnum = u.dk
WHERE k.contype = 'f' AND n.nspname = 'lcms'
ORDER BY 1, 2
"""

_KIND = {"r": "table", "v": "view", "m": "materialized view"}

# Business knowledge that is not visible in the column list. Values come from
# the CHECK constraints in sql/02_constraints.sql.
DOMAIN_NOTES = """\
- Database: PostgreSQL 16. Every object lives in schema lcms (search_path is set, so no prefix is needed).
- Time zone is Asia/Kolkata (IST). Timestamps are timestamptz; "today" means CURRENT_DATE.
- legal_case.case_status: FILED, IN_PROGRESS, ON_HOLD (these three are OPEN / pending), CLOSED, UNDER_APPEAL (these two are disposed).
- legal_case.case_type: Civil, Criminal, Family, Property, Contract, Corporate, Consumer, Labour, Tax, Constitutional.
- legal_case.priority: LOW, NORMAL, HIGH, URGENT.  closure_reason: VERDICT, WITHDRAWN, SETTLED, DISMISSED_IN_DEFAULT, APPEAL_DECIDED.
- court.court_type: 'Supreme Court', 'High Court', 'District Court'. court.parent_court_id is the court an appeal goes to.
- hearing.status: SCHEDULED, COMPLETED, ADJOURNED, CANCELLED. Upcoming hearings: status = 'SCHEDULED' AND scheduled_start >= now().
- verdict.verdict_type: CONVICTED, ACQUITTED, IN_FAVOUR_OF_PETITIONER, IN_FAVOUR_OF_RESPONDENT, DISMISSED, SETTLED.
  verdict_winner(verdict_type) returns 'PETITIONER', 'RESPONDENT' or NULL.
- appeal.appeal_status: FILED, ADMITTED, ALLOWED (lower court reversed), DISMISSED, WITHDRAWN.
- payment.payment_type: COURT_FEE, LAWYER_FEE, FINE, OTHER. payment.status: PENDING, PAID, FAILED, REFUNDED.
  Amounts are INR. Outstanding = status 'PENDING'; overdue = PENDING and due_date < CURRENT_DATE.
- represents.side: PETITIONER or RESPONDENT. lawyer.specialisation e.g. 'Criminal Law', 'Family Law'.
- People's names are in app_user.full_name; judge_id, lawyer_id and petitioner_id all reference app_user.user_id.
- Prefer the ready-made views when they answer the question directly:
  v_court_workload (open cases per court and per judge), v_active_cases (one row per open case),
  v_pending_hearings (upcoming hearings), v_lawyer_dashboard (win rates, fees), v_case_financials (money per case),
  mv_monthly_case_stats (filed / disposed per month, court and case type), mv_court_backlog_trend (open cases at each month end),
  mv_judge_performance and mv_lawyer_performance (performance summaries).
"""


@dataclass(frozen=True)
class SchemaContext:
    relations: frozenset[str]
    prompt_text: str


def load_schema_context(conn: psycopg.Connection) -> SchemaContext:
    with conn.cursor() as cur:
        cur.execute(_COLUMNS_SQL)
        rows = cur.fetchall()
        cur.execute(_FKS_SQL)
        fks = cur.fetchall()
    conn.rollback()

    relations: dict[str, tuple[str, list[str]]] = {}
    for relname, relkind, col, typ in rows:
        kind, cols = relations.setdefault(relname, (_KIND[relkind], []))
        cols.append(f"{col} {typ}")

    lines = ["## Relations you can query"]
    for name, (kind, cols) in relations.items():
        lines.append(f"{name} ({kind}): " + ", ".join(cols))

    visible = set(relations)
    join_lines = [f"{s}.{sc} -> {d}.{dc}" for s, sc, d, dc in fks if s in visible and d in visible]
    if join_lines:
        lines.append("\n## Foreign keys (join paths)")
        lines.extend(join_lines)

    lines.append("\n## Domain notes")
    lines.append(DOMAIN_NOTES)
    return SchemaContext(relations=frozenset(relations), prompt_text="\n".join(lines))
