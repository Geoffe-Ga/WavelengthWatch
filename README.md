# WavelengthWatch

## Overview

WavelengthWatch is an Apple Watch app for the Archetypal Wavelength. From your wrist you can browse every layer and phase of the model, see each feeling's "medicinal" and "toxic" expressions side by side, log how you feel, and find a self-care strategy that fits where you are in the cycle. Your journal stays on the watch by default, and the app keeps working offline.

Its AI-assistant counterpart, Wavelength Goblin, lives in a separate repository.

## What the app does

- **Browse the Wavelength** – Scroll through the ten emotional layers (Beige through Clear Light) and the self-care Strategies layer, and swipe across the six phases: Rising, Peaking, Withdrawal, Diminishing, Bottoming Out and Restoration. Open any phase to see its medicinal and toxic expressions or its strategies.
- **Log an emotion** – Tap an expression, or choose Log Emotion from the menu, to start a guided flow: a primary emotion, an optional secondary emotion and an optional self-care strategy, then a review before saving. While you choose, the view shows only the layers that step needs.
- **Add your own strategies** – Every phase starts with ideas anyone can try. Use Add your own at the end of a phase's list for anything else that helps, and change or delete it under My Strategies in the menu. An added strategy is listed, logged and counted like a built-in one. Deleting one doesn't change past entries.
- **Check-in reminders** – Schedules let you pick times and days for a journal prompt. Each reminder is a local notification with a "Log Emotions" action that opens the logging flow.
- **Analytics** – An overview of streaks, check-in frequency, medicinal ratio and your dominant layer and phase, with detail views for self-care strategy use, time-of-day patterns and growth indicators. Analytics are calculated on the watch from your own journal, so they work offline and without cloud sync.
- **Privacy-first storage** – On first launch, onboarding asks whether to keep entries on the watch only or also back them up to the cloud. Local-only is the default, and you can change it in Sync Settings.
- **Learn the model** – An "About Archetypal Wavelength" screen explains the concepts in plain language, rendered from Markdown bundled with the app.

## How it works

- **watchOS SwiftUI app** – `frontend/WavelengthWatch/WavelengthWatch.xcodeproj`. `WavelengthWatchApp` owns the app-wide state objects: `ContentViewModel` for catalog loading and browsing state, `FlowCoordinator` for the logging state machine, `NavigationViewModel`, `PresentationCoordinator`, and the sync and network services. A small design system (`DesignSystem/`) supplies color, spacing and type tokens, and uses Liquid Glass on watchOS 26 with an opaque fallback on earlier versions.
- **Catalog delivery** – The backend's `/api/v1/catalog` endpoint aggregates layers, phases, curriculum entries and strategies into one payload with cache headers. `CatalogRepository` fetches a fresh copy whenever the backend is reachable and keeps the last good payload on disk in the app's Documents directory. When the backend can't be reached, the app serves that saved copy so browsing and analytics keep working.
- **The user's own strategies** – `CustomStrategyStore` keeps them in the journal database, and `ContentViewModel` folds them into the catalog, so every screen sees one list. Their words never leave the watch: an entry that used one syncs without its strategy, and strategy figures are then calculated on the watch. Each has a UUID for matching once sync has sign-in.
- **Retired strategies** – `strategy.csv` marks a strategy that left the default set as `retired` instead of removing it. The catalog lists those separately, so past entries keep their names. A watch that already used the app keeps them as the user's own strategies; a new install never sees them.
- **Local-first journal** – `JournalClient` writes every entry to an on-watch SQLite database first (`JournalDatabase` and `JournalRepository`, with versioned schema migrations). When cloud sync is on, entries also go into `JournalQueue`, and `JournalSyncService` uploads them to `/api/v1/journal` with idempotency keys, retry limits and automatic retry when the network returns. Sync Status shows what is still waiting to upload.
- **FastAPI backend** – `backend/app.py` mounts routers under `/api/v1/` for catalog, layer, phase, curriculum, strategy, journal and analytics, plus a `/health` check. On startup it creates tables, seeds layers, phases and curriculum from the CSVs in `backend/tools/data/`, brings the strategies in line with `strategy.csv`, and clears expired idempotency records. It uses SQLite locally and Postgres when `DATABASE_URL` points at one. `railway.toml` holds the Railway deploy configuration.
- **Configurable networking** – `AppConfiguration` reads `API_BASE_URL` and logs a warning when it still points at the placeholder host, so misconfigured builds are easy to spot.

## Repository Structure

```text
WavelengthWatch/
├── backend/ — FastAPI + SQLModel service.
│   ├── data/ — Source curriculum, header and strategy CSVs for the Wavelength content.
│   ├── routers/ — Catalog, curriculum, journal, layer, phase, strategy and analytics endpoints.
│   ├── services/ — Catalog aggregation.
│   └── tools/ — Database seeding (with its seed CSVs in `tools/data/`) and CSV-to-JSON conversion.
├── frontend/WavelengthWatch/ — Xcode project, watch app sources, unit and UI tests, and configuration notes.
├── tests/ — Pytest suite for the backend.
├── scripts/ — Helpers for backend checks, local API setup, CSV conversion, SwiftFormat and PR status.
├── store-assets/ — App Store metadata, privacy policy and screenshot guidance.
├── plan/, prompts/ — Planning documents and notes for AI-assisted development.
├── graphify-out/ — Committed code knowledge graph.
├── .github/workflows/ — CI, automated code review and graph refresh.
└── dev-setup.sh, pyproject.toml, mypy.ini, ruff.toml, pytest.ini — Tooling bootstrap and lint, type and test configuration.
```

## Configuring the Watch API Base URL

The watch app looks for `API_BASE_URL` in this order:

1. The app's Info.plist (build-time configuration)
2. `APIConfiguration-Local.plist` (local development, gitignored)
3. `APIConfiguration.plist` in `frontend/WavelengthWatch/WavelengthWatch Watch App/Resources/`
4. A placeholder host, `https://api.not-configured.local`, which can't reach any backend

For local development, `bash scripts/setup-local-api.sh` creates `APIConfiguration-Local.plist` pointing at your Mac. See `LOCAL_DEVELOPMENT.md` for running against a physical watch and `frontend/WavelengthWatch/API_CONFIGURATION.md` for more on build channels.

## Getting Started

Run `bash dev-setup.sh` from the repository root to create the Python virtual environment, install dependencies and pre-commit hooks, and install SwiftFormat if Homebrew is available.

### Frontend (watchOS)
1. Open `frontend/WavelengthWatch/WavelengthWatch.xcodeproj` in Xcode. Building with the watchOS 26 SDK enables Liquid Glass; earlier SDKs build with the fallback styling.
2. Select an Apple Watch simulator or a paired device as the run destination.
3. Configure `API_BASE_URL` as described above, then build and run.

### Backend (FastAPI)
1. If you skipped `dev-setup.sh`, create a virtual environment and install dependencies:
   ```bash
   python -m venv .venv
   source .venv/bin/activate
   pip install -r backend/requirements.txt -r backend/requirements-dev.txt
   ```
2. Start the API from the repository root:
   ```bash
   python -m uvicorn backend.app:app --reload
   ```
   Add `--host 0.0.0.0` when a physical watch needs to reach it. The database seeds itself on startup; run `python -m backend.tools.seed_data` to repopulate it by hand.
3. Visit http://127.0.0.1:8000/health to confirm the service is up, or `/api/v1/catalog` to see the aggregated payload.

### Tests

**Backend (pytest)**:
```bash
pytest
./scripts/check-backend.sh   # lint, format, type checks and tests
```

**Frontend (watchOS)**:
```bash
cd frontend/WavelengthWatch
./run-tests-individually.sh                        # all suites together on one simulator
./run-tests-individually.sh AppConfigurationTests  # specific suite(s)
./run-tests-individually.sh --individual           # each suite in its own run
```

See `CLAUDE.md` and `CONTRIBUTING.md` for more on testing and quality checks.

## Knowledge graph

This repo maintains a [graphify](https://github.com/Graphify-Labs/graphify)
knowledge graph in `graphify-out/` (committed) so the
[adepthood](https://github.com/Geoffe-Ga/adepthood) hub can merge it into the
ecosystem pan-graph. CI refreshes the code layer on every push (AST-only, free)
and the semantic layer weekly when an `ANTHROPIC_API_KEY` secret is configured;
see `.github/workflows/graph-update.yml`.

```bash
pip install graphifyy   # use the version pinned in graph-update.yml
graphify query "which router serves curriculum entries"
graphify update .       # after code changes; no API key needed
```
