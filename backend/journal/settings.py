"""Settings for the signed-in journal, read from the environment."""

from __future__ import annotations

import os

JOURNAL_ENV = "WAVELENGTH_JOURNAL"


def journal_is_on() -> bool:
    """Say whether this server keeps signed-in journals. Off unless set to 1."""

    return os.getenv(JOURNAL_ENV) == "1"
