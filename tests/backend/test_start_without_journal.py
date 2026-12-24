"""The server has to start without anything that only the journal needs."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

START = """
import sys

# As on a machine where the library that checks sign-ins can't be loaded.
sys.modules["jwt"] = sys.modules["cryptography"] = None

from fastapi.testclient import TestClient

from backend.app import app

with TestClient(app) as api:
    assert api.get("/health").status_code == 200
"""


def test_a_journal_that_is_off_cannot_stop_the_server(tmp_path: Path) -> None:
    """In a process of its own, since this one has loaded everything already."""

    environment = {
        **{k: v for k, v in os.environ.items() if k != "WAVELENGTH_JOURNAL"},
        "DATABASE_URL": f"sqlite:///{tmp_path / 'app.db'}",
    }

    started = subprocess.run(
        [sys.executable, "-c", START],
        cwd=Path(__file__).parents[2],
        env=environment,
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )

    assert started.returncode == 0, started.stderr
