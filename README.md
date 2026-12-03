# ⚖️ Legal Case Management System: PostgreSQL Database Engineering

A PostgreSQL database for managing court cases, hearings, verdicts, appeals, documents and payments, where **the business rules of a legal workflow are enforced by the database itself**.

It began as a second-year DBMS course project (ER model, BCNF schema; preserved in [`v1-course-project/`](v1-course-project/)). Version 2 extends it into an engineering project: constraints, triggers, stored procedures, transactions, views, materialized views, analytical SQL, indexing and measured query optimization, all in pure SQL. Version 3 adds an optional **natural-language query assistant** on top: ask a question in English, an LLM writes the SQL, and a guard plus a read-only database role decide whether it runs.

![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16-336791?logo=postgresql&logoColor=white)
![Tests](https://img.shields.io/badge/SQL%20tests-51%20passing-brightgreen)
![Assistant tests](https://img.shields.io/badge/assistant%20tests-74%20passing-brightgreen)

---

## Highlights

- **Verdict closes the case automatically**: completes the hearing, cancels future hearings, writes history. Refused if the court fee is unpaid or the hearing hasn't happened.
- **Appeal changes case status**: validated against the court hierarchy (recursive CTE) and a 90-day limitation period; supports second appeals (High Court → Supreme Court).
- **No double booking of judges or courtrooms**, guaranteed by `EXCLUDE USING gist` constraints on time ranges. [Proven with two concurrent sessions](docs/05_transactions.md#the-race-condition-demonstrated-for-real), where a naive check-then-insert does double-book.
- **Lawyers can't be in two hearings at once**: trigger + advisory locks, deadlock-safe lock ordering.
- **Court rules**: no Sunday hearings, 09:00–18:00 IST, courtroom and judge must belong to the case's court, case status state machine, soft-delete for legal documents.
- **Audit trail**: generic JSONB audit log of every change with app user and transaction id, append-only; separate business-time case history.
- **Atomic workflows**: `register_case` (auto-assigns least-busy judge), `schedule_hearing`, `adjourn_hearing`, `transfer_case`, `close_case`, `file_appeal`, `record_payment`.
- **Reporting**: 7 views (incl. the daily *cause list*), 4 materialized views with concurrent refresh, 20 analytical reports using window functions, CTEs, recursion, `ROLLUP`, percentiles.
- **Performance lab on 1M hearings / 4M rows**: `EXPLAIN ANALYZE` before vs after indexing, e.g. cause list **98 ms → 0.06 ms**, audit search **164 ms → 1.3 ms** with a BRIN index **1,300× smaller** than a B-tree.
- **51 automated tests** that run in a rolled-back transaction.
- **Natural-language query assistant (v3)**: FastAPI + LLM text-to-SQL with an AST-based SQL guard and a least-privilege PostgreSQL role (read-only, column-level grants hiding contact data, statement timeout). One self-repair retry, validated charts, 74 tests and a 20-question accuracy eval. [Details](docs/11_query_assistant.md).

## Quick start

Requires PostgreSQL 13+ (developed and tested on 16).

```bash
git clone https://github.com/mahekjikkar/legal-case-management-system.git
cd legal-case-management-system

createdb legal_cms
psql -d legal_cms -f run_all.sql                     # schema, rules, seed data, views, indexes (~10 s)
psql -d legal_cms -f tests/test_business_rules.sql   # expect: passed 51 | failed 0
```

On Windows, run the same commands from the folder in **SQL Shell (psql)** or a terminal where `psql` is on PATH (add `-U postgres` if needed). In pgAdmin, open and execute the files in the order listed in `run_all.sql`.

Then explore:
```sql
SELECT * FROM v_pending_hearings ORDER BY starts_at_ist LIMIT 10;
SELECT * FROM v_court_workload ORDER BY open_cases DESC;
SELECT * FROM get_case_timeline(1);
SELECT * FROM find_available_slots(15);
```
```bash
psql -d legal_cms -f sql/09_analytics.sql      # 20 reports
psql -d legal_cms -f sql/06_transactions.sql   # ACID / locking demos (changes nothing)
bash tests/concurrency_demo.sh                 # race condition demo (Linux/macOS/Git Bash)
```

Performance lab (separate database, a few minutes):
```bash
createdb legal_cms_perf
psql -d legal_cms_perf -f sql/11_performance_lab.sql > perf_results.txt
```

> The seed data is generated relative to the day you run it (so there are always upcoming hearings), so report numbers vary slightly between runs.

## Query assistant (optional)

```bash
cp assistant/.env.example assistant/.env   # add a free LLM API key
docker compose up --build                  # then open http://localhost:8000
```
Setup without Docker, free deployment and tests: [assistant/README.md](assistant/README.md). Design and security model: [docs/11_query_assistant.md](docs/11_query_assistant.md).

**Ask a question, see the SQL, the chart and the table:**

![Query assistant: courts with the largest backlog](docs/assistant-demo.png)

| Trends over time become line charts | Private data is refused |
|---|---|
| ![Cases filed and disposed per month](docs/assistant-trend.png) | ![Request for lawyers' phone numbers is refused](docs/assistant-refusal.png) |

## Repository structure

```
├── run_all.sql                     build everything in order
├── sql/
│   ├── 01_schema.sql               tables & relationships (v1 bugs fixed, 3 new tables)
│   ├── 02_constraints.sql          ~50 named CHECK / UNIQUE / FK / EXCLUDE constraints
│   ├── 03_triggers.sql             14 triggers: audit, state machines, legal workflow rules
│   ├── 04_functions_procedures.sql 10+ stored functions & procedures
│   ├── 05_seed_data.sql            3.5 years of realistic activity, loaded through the rules
│   ├── 06_transactions.sql         atomicity, savepoints, SKIP LOCKED, isolation demos
│   ├── 07_views.sql                operational views
│   ├── 08_materialized_views.sql   analytics snapshots + refresh procedure
│   ├── 09_analytics.sql            20 analytical reports
│   ├── 10_indexes.sql              indexing strategy
│   ├── 11_performance_lab.sql      bulk data + EXPLAIN ANALYZE before/after
│   ├── perf_queries.sql            benchmark queries used by the lab
│   └── 12_assistant_role.sql       least-privilege read-only role for the query assistant
├── assistant/                      v3: natural-language query assistant (FastAPI + LLM)
│   ├── app/                        guard, executor, prompt, service, API
│   ├── static/                     web UI (Chart.js)
│   ├── tests/                      74 tests: guard, pipeline, database role, API
│   └── eval/                       20-question accuracy evaluation
├── docker-compose.yml              database + assistant in one command
├── tests/
│   ├── test_business_rules.sql     51 automated tests
│   └── concurrency_demo.sh         two-session race condition demo
├── docs/                           explanations for every session (below)
└── v1-course-project/              original course submission (ERD, DDL, inserts, queries)
```

## Documentation

| # | Topic | What you'll find |
|---|---|---|
| 01 | [Schema design](docs/01_schema_design.md) | v1 problems found, every change and why, new tables, ER diagram |
| 02 | [Constraints](docs/02_constraints.md) | each constraint: why, where, what it prevents; exclusion constraints |
| 03 | [Triggers](docs/03_triggers.md) | why each exists, the problem it solves, code line by line, how to test |
| 04 | [Functions & procedures](docs/04_procedures.md) | business logic, why in the database, line-by-line, test calls |
| 05 | [Transactions & concurrency](docs/05_transactions.md) | ACID, savepoints, locks, isolation levels, the race condition demo |
| 06 | [Views](docs/06_views.md) | who uses each view and when |
| 07 | [Materialized views](docs/07_materialized_views.md) | why materialized, concurrent refresh, scheduling |
| 08 | [Analytical SQL](docs/08_analytical_sql.md) | 20 reports and the techniques behind them |
| 09 | [Indexing & performance](docs/09_indexing_and_performance.md) | reading EXPLAIN ANALYZE, measured before/after, optimization lessons |
| 10 | [Advanced SQL guide](docs/10_advanced_sql_guide.md) | CTEs, recursion, window functions, LATERAL, EXISTS, … with project examples |
| 11 | [Query assistant](docs/11_query_assistant.md) | LLM text-to-SQL, the two safety layers, evaluation, interview questions |
| – | [Interview guide](docs/interview_guide.md) | project pitch and likely questions |

## Data model at a glance

```mermaid
erDiagram
    COURT ||--o{ COURT : "appeals go to parent"
    COURT ||--o{ COURTROOM : has
    COURT ||--o{ JUDGE : "sits in"
    PETITIONER ||--o{ LEGAL_CASE : files
    COURT ||--o{ LEGAL_CASE : hears
    JUDGE ||--o{ LEGAL_CASE : "assigned"
    LEGAL_CASE ||--o{ REPRESENTS : ""
    LAWYER ||--o{ REPRESENTS : ""
    LEGAL_CASE ||--o{ HEARING : ""
    COURTROOM ||--o{ HEARING : ""
    HEARING ||--o| VERDICT : "pronounced at"
    LEGAL_CASE ||--o{ APPEAL : ""
    LEGAL_CASE ||--o{ DOCUMENT : ""
    LEGAL_CASE ||--o{ PAYMENT : ""
    LEGAL_CASE ||--o{ CASE_HISTORY : ""
```
Full diagram with people and audit tables: [docs/01_schema_design.md](docs/01_schema_design.md#4-entity-relationship-diagram).

## Performance summary

Measured on 240k cases, 1M hearings and 1.5M audit rows (PostgreSQL 16):

| Query | Before | After |
|---|---:|---:|
| Oldest pending cases of a court (partial composite index) | 59.9 ms | 0.19 ms |
| Daily cause list for a courtroom | 98.2 ms | 0.06 ms |
| Documents of a case (FK index) | 71.5 ms | 0.03 ms |
| Overdue invoices (partial index) | 82.7 ms | 0.14 ms |
| Audit trail for one hour (BRIN) | 164.1 ms | 1.31 ms |
| Same date filter, non-sargable vs sargable | 63.5 ms | 0.41 ms |

Details and plans: [docs/09_indexing_and_performance.md](docs/09_indexing_and_performance.md).

## Version history
- **v1:** DBMS course project (team G4-T15): ER model, relational schema normalized to BCNF, DDL, sample data and queries. See [`v1-course-project/`](v1-course-project/).
- **v2:** independent extension: a runnable PostgreSQL implementation with enforced business rules, procedures, analytics, performance engineering and tests.
- **v3:** natural-language query assistant: LLM text-to-SQL behind an AST guard and a least-privilege read-only role, with a web UI, Docker setup, tests and an accuracy evaluation.
