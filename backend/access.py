"""Decide which API routes answer a request that carries no sign-in.

The watch app needs two things from this service: the shared catalog, and a
place to send a new journal entry. Everything else here reads or changes
records, and nothing yet proves who is asking, so it stays closed until
sign-in exists. The rule is an allowlist: a route added later starts closed.
"""

from __future__ import annotations

import os

from fastapi import HTTPException, Request, status

ALL_ROUTES_ENV = "WAVELENGTH_ALL_ROUTES"
"""Set to ``1`` for local development and tests. Never set it on a server."""

_CATALOG_ROUTERS = frozenset({"catalog", "layer", "phase", "curriculum", "strategy"})
_JOURNAL_PATH = "/journal"


def is_public(method: str, path: str) -> bool:
    """Return whether a route, named without its API prefix, needs no sign-in."""

    if method == "POST":
        return path == _JOURNAL_PATH
    return method == "GET" and path.split("/")[1] in _CATALOG_ROUTERS


def require_public_route(request: Request) -> None:
    """Refuse a route that is not public, before its handler or the database."""

    if os.getenv(ALL_ROUTES_ENV) == "1":
        return
    prefix = request.app.state.api_prefix
    if not is_public(request.method, request.url.path.removeprefix(prefix)):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This needs sign-in, which is not available yet.",
        )


__all__ = ["ALL_ROUTES_ENV", "is_public", "require_public_route"]
