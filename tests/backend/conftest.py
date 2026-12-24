"""Shared backend test fixtures for the FastAPI service."""

from __future__ import annotations

from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from journal_api import clear
from journal_sign_in import ISSUER, SETTINGS, SHARED_WITH_GOBLIN
from local_postgres import local_postgres, needs_postgres

from backend import database
from backend.access import ALL_ROUTES_ENV
from backend.app import create_application


@pytest.fixture()
def client(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Iterator[TestClient]:
    """Yield an API client with every route open, on an isolated database."""

    monkeypatch.setenv(ALL_ROUTES_ENV, "1")
    db_path = tmp_path / "app.db"
    database_url = f"sqlite:///{db_path}"
    monkeypatch.setenv("DATABASE_URL", database_url)

    engine = database.configure_engine(database_url)

    app = create_application()

    with TestClient(app) as api_client:
        yield api_client

    engine.dispose()
    if db_path.exists():
        db_path.unlink()


@pytest.fixture(scope="module")
def journal_postgres() -> Iterator[str]:
    with local_postgres() as server:
        server.empty()
        yield server.engine_url


@pytest.fixture(
    scope="module", params=["sqlite", pytest.param("postgres", marks=needs_postgres)]
)
def journal_server(
    request: pytest.FixtureRequest, tmp_path_factory: pytest.TempPathFactory
) -> Iterator[TestClient]:
    """The whole app with the journal on and its catalog seeded."""

    if request.param == "postgres":
        url = request.getfixturevalue("journal_postgres")
    else:
        path: Path = tmp_path_factory.mktemp("sync") / "journal.db"
        url = f"sqlite:///{path}"
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("DATABASE_URL", url)
        patch.setenv("WAVELENGTH_JOURNAL", "1")
        patch.setenv("CLERK_ISSUER", ISSUER)
        patch.setenv("WAVELENGTH_WATCH_CLIENT_IDS", "watch-client")
        patch.setenv("WAVELENGTH_GOBLIN_KEY", SHARED_WITH_GOBLIN)
        engine = database.configure_engine()
        with TestClient(create_application()) as client:
            yield client
        engine.dispose()


@pytest.fixture
def api(journal_server: TestClient) -> TestClient:
    """The app with nobody's journal in it."""

    clear(journal_server, replace(SETTINGS, requests_per_minute=10_000))
    return journal_server
