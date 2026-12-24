"""Database configuration and session utilities."""

from __future__ import annotations

import os
from collections.abc import Iterator
from typing import Any

from sqlalchemy import event, inspect, text
from sqlalchemy.engine import Engine
from sqlmodel import Session, SQLModel, create_engine

_DATABASE_URL_ENV = "DATABASE_URL"
_SQLITE_PREFIXES = ("sqlite:///", "sqlite:////")
# Railway's Postgres plugin exposes a bare ``postgres://`` (or ``postgresql://``)
# DATABASE_URL. SQLAlchemy needs the DBAPI driver pinned in the scheme, and the
# driver installed in this project is psycopg 3 (``psycopg``).
_PSYCOPG_SCHEME = "postgresql+psycopg://"
_BARE_POSTGRES_PREFIXES = ("postgres://", "postgresql://")


def _is_sqlite(url: str) -> bool:
    return url.startswith(_SQLITE_PREFIXES)


def _normalize_database_url(url: str) -> str:
    """Pin the psycopg driver on bare Postgres URLs; pass others through.

    Schemes that already name a driver (``postgresql+psycopg``,
    ``postgresql+psycopg2``) and non-Postgres URLs (e.g. sqlite) are returned
    unchanged.
    """

    for prefix in _BARE_POSTGRES_PREFIXES:
        if url.startswith(prefix):
            return _PSYCOPG_SCHEME + url[len(prefix) :]
    return url


def _create_engine(url: str) -> Engine:
    connect_args: dict[str, object] = {}
    if _is_sqlite(url):
        connect_args["check_same_thread"] = False
    engine = create_engine(url, connect_args=connect_args, echo=False)
    if _is_sqlite(url):

        @event.listens_for(engine, "connect")
        def _set_sqlite_pragma(
            dbapi_connection: Any, connection_record: Any
        ) -> None:  # pragma: no cover - thin wrapper around SQLAlchemy internals
            cursor = dbapi_connection.cursor()
            try:
                cursor.execute("PRAGMA foreign_keys=ON")
            finally:
                cursor.close()

    return engine


DATABASE_URL = _normalize_database_url(
    os.getenv(_DATABASE_URL_ENV, "sqlite:///./app.db")
)
engine: Engine = _create_engine(DATABASE_URL)


def configure_engine(url: str | None = None) -> Engine:
    """Reconfigure the global engine, useful for tests."""

    global engine, DATABASE_URL
    env_url = os.getenv(_DATABASE_URL_ENV, "sqlite:///./app.db")
    target_url = _normalize_database_url(url if url is not None else env_url)
    if engine is not None:
        engine.dispose()
    engine = _create_engine(target_url)
    DATABASE_URL = target_url
    return engine


def get_session() -> Iterator[Session]:
    """FastAPI dependency that yields a transactional session."""

    with Session(engine) as session:
        yield session


def create_db_and_tables() -> None:
    """Create missing tables, and add columns that an older database lacks."""

    SQLModel.metadata.create_all(engine)
    add_strategy_retired_column(engine)


def add_strategy_retired_column(engine: Engine) -> None:
    """Add ``strategy.retired`` to a database created before it existed.

    ``create_all`` never alters an existing table, so a deployed database needs
    the column added before any query touches the ``Strategy`` model.
    """

    columns = {column["name"] for column in inspect(engine).get_columns("strategy")}
    if "retired" in columns:
        return
    with engine.begin() as connection:
        connection.execute(
            text(
                "ALTER TABLE strategy ADD COLUMN retired BOOLEAN NOT NULL DEFAULT FALSE"
            )
        )


def rewrite_legacy_rest_entries(session: Session) -> None:
    """Rewrite any legacy ``entry_type = 'rest'`` rows to ``'emotion'``.

    The rest-period feature was removed (#435) and ``EntryType`` no longer
    includes ``REST``. Pre-existing ``'rest'`` rows would otherwise fail enum
    validation when read, so they are normalized once on startup. Raw SQL is
    used because ``'rest'`` can no longer be represented by the ORM enum.
    """

    session.execute(
        text("UPDATE journal SET entry_type = 'emotion' WHERE entry_type = 'rest'")
    )
    session.commit()


__all__ = [
    "engine",
    "configure_engine",
    "get_session",
    "create_db_and_tables",
    "add_strategy_retired_column",
    "rewrite_legacy_rest_entries",
    "DATABASE_URL",
]
