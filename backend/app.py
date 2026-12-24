"""FastAPI application entrypoint."""

from __future__ import annotations

import asyncio
import os
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

from fastapi import APIRouter, Depends, FastAPI
from fastapi.middleware.cors import CORSMiddleware
from sqlmodel import Session

from . import database
from .access import require_public_route
from .journal.cleanup import clean_up_daily
from .journal.settings import journal_is_on, load_journal_settings
from .logging_config import configure_logging
from .routers import analytics, catalog, curriculum, journal, layer, phase, strategy
from .tools.seed_data import seed_database

API_V1_PREFIX = "/api/v1"

DEFAULT_DEV_CORS_ORIGINS: list[str] = [
    "http://localhost",
    "http://localhost:3000",
    "http://localhost:5173",
    "http://127.0.0.1",
    "http://127.0.0.1:3000",
    "http://127.0.0.1:5173",
]


def _determine_allowed_origins() -> list[str]:
    """Return CORS origins based on the current environment configuration."""

    environment = os.getenv("APP_ENV", "development").strip().lower()
    configured_origins = os.getenv("CORS_ALLOWED_ORIGINS", "")

    if configured_origins:
        origins = [
            origin.strip() for origin in configured_origins.split(",") if origin.strip()
        ]
        if origins:
            return origins

    if environment == "production":
        msg = (
            "CORS_ALLOWED_ORIGINS must be set to a comma-separated list when "
            "APP_ENV=production"
        )
        raise RuntimeError(msg)

    return DEFAULT_DEV_CORS_ORIGINS.copy()


def create_application() -> FastAPI:
    """Configure and return the FastAPI application."""

    configure_logging()

    @asynccontextmanager
    async def lifespan(
        app: FastAPI,
    ) -> AsyncIterator[None]:  # pragma: no cover - exercised via startup events
        database.create_db_and_tables()
        with Session(database.engine) as session:
            database.rewrite_legacy_rest_entries(session)
            seed_database(session)
            # Cleanup expired idempotency records on startup
            from .routers.journal import cleanup_expired_idempotency_records

            cleanup_expired_idempotency_records(session)
        cleaning = None
        if journal_is_on():
            clock = app.state.journal_gate.clock
            cleaning = asyncio.create_task(
                clean_up_daily(lambda: database.engine, clock)
            )
        yield
        if cleaning is not None:
            cleaning.cancel()

    application = FastAPI(
        title="WavelengthWatch API", version="1.0.0", lifespan=lifespan
    )

    application.add_middleware(
        CORSMiddleware,
        allow_origins=_determine_allowed_origins(),
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    application.state.api_prefix = API_V1_PREFIX
    api_router = APIRouter(
        prefix=API_V1_PREFIX, dependencies=[Depends(require_public_route)]
    )
    api_router.include_router(analytics.router)
    api_router.include_router(catalog.router)
    api_router.include_router(layer.router)
    api_router.include_router(phase.router)
    api_router.include_router(curriculum.router)
    api_router.include_router(strategy.router)
    api_router.include_router(journal.router)
    application.include_router(api_router)

    if journal_is_on():
        # Loaded only now: a journal that is off must not be able to stop the
        # server, as when the library that checks sign-ins can't be loaded.
        from .journal.auth import JournalGate
        from .journal.routes import router as signed_in_journal

        # Raises, and so stops the server, when a setting is missing.
        application.state.journal_gate = JournalGate(load_journal_settings())
        application.include_router(signed_in_journal)

    @application.get("/health", tags=["health"])
    def healthcheck() -> dict[str, str]:
        return {"status": "ok"}

    return application


app = create_application()

__all__ = ["API_V1_PREFIX", "app", "create_application"]
