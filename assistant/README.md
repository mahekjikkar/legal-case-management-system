# Query assistant: ask the database in plain English

A small web app on top of the Legal Case Management database. Type a question, get the generated SQL, a results table and a chart. Design and security model: [docs/11_query_assistant.md](../docs/11_query_assistant.md).

**Stack:** Python · FastAPI · PostgreSQL · sqlglot · any OpenAI-compatible LLM API · Chart.js · Docker

---

## Option 1: run with Docker (easiest)

Needs Docker Desktop. From the **repository root**:

```bash
cp assistant/.env.example assistant/.env    # then put your LLM_API_KEY (and LLM_MODEL) in it
docker compose up --build
```

Open http://localhost:8000. The first start builds the database (about 10 s).

## Option 2: run without Docker

Needs PostgreSQL 13+ and Python 3.11+.

```bash
# 1. database + read-only role (from the repository root)
createdb legal_cms
psql -d legal_cms -f run_all.sql
psql -d legal_cms -v assistant_password='pick-a-password' -f sql/12_assistant_role.sql

# 2. app
cd assistant
python -m venv .venv && source .venv/bin/activate     # Windows: .venv\Scripts\activate
pip install -r requirements.txt
cp .env.example .env        # set DATABASE_URL (with the password above) and LLM_API_KEY
uvicorn app.main:app --reload
```

## Getting a free LLM API key

Any provider with an OpenAI-compatible `/chat/completions` endpoint works. Set `LLM_BASE_URL`, `LLM_API_KEY` and `LLM_MODEL` in `.env`:

| Provider | `LLM_BASE_URL` | Key |
|---|---|---|
| Google Gemini | `https://generativelanguage.googleapis.com/v1beta/openai` | https://aistudio.google.com/apikey |
| Groq | `https://api.groq.com/openai/v1` | https://console.groq.com/keys |

Choose `LLM_MODEL` from the provider's current model list. The key stays on the server; the browser never sees it.

## Tests

```bash
cd assistant
pytest -q                                                   # guard + API tests (no DB needed)
TEST_DATABASE_URL=postgresql://lcms_assistant:<password>@localhost/legal_cms pytest -q   # all 74
python -m eval.run_eval                                     # accuracy with the real LLM (uses .env)
```

## Deploying for free (Neon + Render)

**1. Database on [Neon](https://neon.tech)** (free Postgres)
1. Create a project; copy the connection string of the default (owner) role.
2. From the repository root:
   ```bash
   psql "<owner connection string>" -f run_all.sql
   psql "<owner connection string>" -v assistant_password='<long random password>' -f sql/12_assistant_role.sql
   ```
   Use a long random password (e.g. `python -c "import secrets; print(secrets.token_urlsafe(24))"`).
3. Your app's `DATABASE_URL` is the same connection string with the user and password replaced by `lcms_assistant` and that password. Keep `?sslmode=require` at the end.

**2. App on [Render](https://render.com)** (free web service)
1. New → Web Service → connect this GitHub repo.
2. Language: **Docker**. Root directory: `assistant`.
3. Environment variables: `DATABASE_URL`, `LLM_BASE_URL`, `LLM_API_KEY`, `LLM_MODEL`.
4. Deploy, then open the `.onrender.com` URL. Free instances sleep when idle, so the first request after a while takes longer.

**Refreshing the demo data:** the seed data is generated relative to the day it runs, so "upcoming hearings" go stale over time. Re-run `run_all.sql` and then `12_assistant_role.sql` (re-running `run_all.sql` drops the schema, which removes the grants).

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | connection as `lcms_assistant` (never the owner) |
| `LLM_BASE_URL`, `LLM_API_KEY`, `LLM_MODEL` | required | LLM provider |
| `LLM_REASONING_EFFORT` | empty | `low` or `minimal` makes thinking models (Gemini 3) answer much faster |
| `LLM_TIMEOUT_S` | 90 | seconds to wait for the LLM |
| `LLM_FORCE_IPV4` | 0 | `1` uses IPv4 only for LLM calls; fixes `ConnectError` on networks with broken IPv6 |
| `MAX_ROWS` | 200 | rows returned per answer |
| `STATEMENT_TIMEOUT_MS` | 3000 | per-query time limit (the role's hard ceiling is 5 s) |
| `MAX_ATTEMPTS` | 2 | first try + one self-repair |
| `RATE_LIMIT_PER_MINUTE` | 10 | questions per minute per IP |
| `MAX_QUESTION_CHARS` | 300 | input length limit |
