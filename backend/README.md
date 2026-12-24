# WavelengthWatch Backend

FastAPI + SQLModel service that exposes CRUD APIs for curriculum, layer, phase, strategy, and journal data. The app seeds a SQLite database from curated CSV fixtures on first startup.

## Prerequisites

- Python 3.12+
- `pip`

## Installation

```bash
python -m venv .venv
source .venv/bin/activate
pip install --upgrade pip
pip install -r backend/requirements.txt
pip install -r backend/requirements-dev.txt
```

## Running the API

```bash
cd backend
python -m uvicorn app:app --reload
```

Alternatively, from the repository root:

```bash
python -m uvicorn backend.app:app --reload
```

The service reads `DATABASE_URL`; if unset it defaults to `sqlite:///./app.db`. On startup it creates tables and seeds them from the embedded CSV constants when tables are empty. You can re-run the seeding script manually:

```bash
python -m backend.tools.seed_data
```

(Ensure the environment variable `DATABASE_URL` is set before running the script to target a specific database.)

## Configuration

- `APP_ENV` controls environment-specific behavior and defaults to `development`.
- `CORS_ALLOWED_ORIGINS` should be a comma-separated list of allowed origins. It is required when `APP_ENV=production`; otherwise the API falls back to localhost defaults for development.

## Deployment (Railway)

The backend deploys to [Railway](https://railway.app) from `railway.toml` at the repo root, with managed Railway **Postgres** and auto-deploy on merge to `main`.

- **Build/start**: Nixpacks installs from `backend/requirements.txt` and starts `uvicorn backend.app:app --host 0.0.0.0 --port $PORT`. Railway injects `$PORT`; never hardcode it.
- **Health check**: Railway is configured to probe `/health` (returns `{"status":"ok"}`).
- **Database**: the Railway Postgres plugin sets `DATABASE_URL`. The bare `postgres://` / `postgresql://` scheme is normalized to `postgresql+psycopg://` in `database.py` (psycopg 3 is the installed driver). Tables are created and CSV fixtures seeded idempotently on startup. Strategies also follow later changes to `strategy.csv`: new, renamed and retired ones reach the deployed database on the next start, and rows are never deleted.
- **CORS**: `APP_ENV` is left unset (development default). The watch is a native `URLSession` client, so CORS does not apply; setting `APP_ENV=production` without `CORS_ALLOWED_ORIGINS` would crash the app on boot. Set both only when a browser client is added.
- **Required env vars on Railway**: `DATABASE_URL` (from the Postgres plugin). No secrets are committed to git.
- **Redeploys**: triggered automatically on push to `main`; can also be redeployed manually from the Railway dashboard.

To run against Postgres locally before deploying:

```bash
export DATABASE_URL='postgresql://localhost:5432/wavelength'  # add credentials as needed
python -m uvicorn backend.app:app --reload
```

## Privacy & Telemetry Guardrails

- Logging is configured via `backend.logging_config.configure_logging()` (invoked during app startup) to redact sensitive identifiers such as `user_id`, `created_at`, and `secondary_curriculum_id` before any message is emitted. The filter also heuristically scrubs formatted strings and warns contributors to prefer structured payloads over f-strings for future proofing. See `tests/backend/test_logging_privacy.py` for coverage.
- The [journal telemetry threat model](../prompts/claude-comm/journal-telemetry-threat-model.md) documents assumptions, identified risks, and required mitigations. Review it before introducing new telemetry sinks or expanding the journal schema.

## Health Check

```bash
curl http://localhost:8000/health
```

## Which routes are public

Until sign-in exists, a request can load the catalog and send a new journal entry, and nothing else: every other route answers 403 (`backend/access.py`). To use them all on your own machine, start the server with `WAVELENGTH_ALL_ROUTES=1`. Never set that on a deployed server.

## The signed-in journal

Off unless `WAVELENGTH_JOURNAL=1`. While it is off, the server has none of its
routes and creates none of its tables. Turning it on for the live server needs
the owner's yes (see `docs/journal-go-live.md`).

| Setting | What it holds |
| --- | --- |
| `CLERK_ISSUER` | Clerk's address for this instance, `https://` and no final slash |
| `WAVELENGTH_WATCH_CLIENT_IDS` | The OAuth clients whose tokens count, separated by commas |
| `WAVELENGTH_GOBLIN_KEY` | At least 32 characters, shared with Wavelength Goblin's gateway. A secret |
| `WAVELENGTH_JOURNAL_REQUESTS_PER_MINUTE` | For each account, 60 if left out |
| `WAVELENGTH_JOURNAL_CHANGES_PER_SYNC` | In one request, 200 if left out |
| `WAVELENGTH_JOURNAL_ENTRIES_PER_ACCOUNT` | 50,000 if left out |

What a device and the server say to each other is in `docs/journal-sync.md`.

The server refuses to start with the journal on and any of the first three
missing. A request proves who is asking in one of two ways:

- **The watch** sends a Clerk OAuth access token, checked against the keys Clerk
  publishes. Anyone who signs in has a journal, with no paid or invited check.
- **Wavelength Goblin** sends a pass for one person and at most 60 seconds, like
  the one in `tests/fixtures/goblin-pass.json`:
  `wavelength-pass-v1.<payload>.<signature>`. The payload is JSON in URL-safe
  base64 without padding, with `aud` (`wavelength-journal`), `sub`, `scopes`
  (`["read"]` or `["read", "write"]`), `iat` and `exp`. The signature is
  HMAC-SHA256 with the shared key over everything before the last dot.

Every failed check answers 401 with the same words. 403 means the sign-in is
good but may only read, and 429 says when to come back. 503 means the token
can't be checked yet, because Clerk's keys can't be read or it names a key newer
than the ones at hand. Nobody has been signed out: wait, then send it again.

## Example Requests

Reading journals, and every write except a new journal entry, needs `WAVELENGTH_ALL_ROUTES=1`.

All JSON resources are served under the `/api/v1` prefix without a trailing slash.

### Layers

```bash
curl http://localhost:8000/api/v1/layer
curl http://localhost:8000/api/v1/layer/1
curl -X POST http://localhost:8000/api/v1/layer \
  -H 'Content-Type: application/json' \
  -d '{"color": "Indigo", "title": "TEST", "subtitle": "Example"}'
```

### Phases

```bash
curl http://localhost:8000/api/v1/phase
curl -X PUT http://localhost:8000/api/v1/phase/2 \
  -H 'Content-Type: application/json' \
  -d '{"name": "Updated Phase"}'
```

### Curriculum

```bash
curl 'http://localhost:8000/api/v1/curriculum?layer_id=1&phase_id=1&dosage=Medicinal'
curl http://localhost:8000/api/v1/curriculum/10
curl -X POST http://localhost:8000/api/v1/curriculum \
  -H 'Content-Type: application/json' \
  -d '{"layer_id": 1, "phase_id": 1, "dosage": "Medicinal", "expression": "Testing"}'
```

### Strategies

```bash
curl 'http://localhost:8000/api/v1/strategy?layer_id=1&phase_id=5'
curl http://localhost:8000/api/v1/strategy/1
curl -X PUT http://localhost:8000/api/v1/strategy/1 \
  -H 'Content-Type: application/json' \
  -d '{"strategy": "Updated Strategy"}'
```

### Journal Entries

```bash
curl 'http://localhost:8000/api/v1/journal?user_id=1&from=2025-09-14T00:00:00Z'
curl http://localhost:8000/api/v1/journal/1
curl -X POST http://localhost:8000/api/v1/journal \
  -H 'Content-Type: application/json' \
  -d '{"created_at": "2025-09-16T12:00:00Z", "user_id": 42, "curriculum_id": 1, "strategy_id": 1}'
```

All endpoints support `limit` and `offset` query parameters for pagination. Static reference tables (layers, phases, curriculum) support writes for completeness, but in production they should only change through migration or administrator workflows.
