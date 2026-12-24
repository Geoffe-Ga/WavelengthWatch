"""Settings for the signed-in journal, read from the environment.

``WAVELENGTH_JOURNAL=1`` turns the journal on. The server then refuses to start
unless it has everything it needs to tell who is asking.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field

JOURNAL_ENV = "WAVELENGTH_JOURNAL"
ISSUER_ENV = "CLERK_ISSUER"
WATCH_CLIENTS_ENV = "WAVELENGTH_WATCH_CLIENT_IDS"
# The name of a setting, not a key.
GOBLIN_SHARED_ENV = "WAVELENGTH_GOBLIN_KEY"
RATE_ENV = "WAVELENGTH_JOURNAL_REQUESTS_PER_MINUTE"
CHANGES_ENV = "WAVELENGTH_JOURNAL_CHANGES_PER_SYNC"
ENTRIES_ENV = "WAVELENGTH_JOURNAL_ENTRIES_PER_ACCOUNT"

SHORTEST_KEY = 32


def journal_is_on() -> bool:
    """Say whether this server keeps signed-in journals. Off unless set to 1."""

    return os.getenv(JOURNAL_ENV) == "1"


@dataclass(frozen=True)
class JournalSettings:
    """Who may sign in, and how much each account may ask for."""

    issuer: str
    watch_client_ids: frozenset[str]
    # Left out of the repr, so that printing the settings never shows it.
    goblin_key: bytes = field(repr=False)
    requests_per_minute: int = 60
    changes_per_sync: int = 200
    entries_per_account: int = 50_000


def load_journal_settings() -> JournalSettings:
    """Read the settings, or say which one is missing or wrong, never its value."""

    issuer = os.getenv(ISSUER_ENV, "").strip()
    if not issuer.startswith("https://") or issuer.endswith("/"):
        raise RuntimeError(f"{ISSUER_ENV} must be an https address with no final slash")
    clients = frozenset(
        name.strip()
        for name in os.getenv(WATCH_CLIENTS_ENV, "").split(",")
        if name.strip()
    )
    if not clients:
        raise RuntimeError(f"{WATCH_CLIENTS_ENV} must name at least one client")
    key = os.getenv(GOBLIN_SHARED_ENV, "")
    if len(key) < SHORTEST_KEY:
        raise RuntimeError(
            f"{GOBLIN_SHARED_ENV} must be at least {SHORTEST_KEY} characters"
        )
    return JournalSettings(
        issuer=issuer,
        watch_client_ids=clients,
        goblin_key=key.encode(),
        requests_per_minute=_positive(RATE_ENV, 60),
        changes_per_sync=_positive(CHANGES_ENV, 200),
        entries_per_account=_positive(ENTRIES_ENV, 50_000),
    )


def _positive(name: str, default: int) -> int:
    value = os.getenv(name, str(default))
    if not value.isascii() or not value.isdigit() or int(value) == 0:
        raise RuntimeError(f"{name} must be a whole number above zero")
    return int(value)
