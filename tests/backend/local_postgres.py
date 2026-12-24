"""A real Postgres for tests, started in a temporary folder and then removed.

It listens only on a local socket, so no test touches a network or a database
that anything else uses.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

import pytest

OWNER = "journal_owner_role"
# Characters that an address has to escape.
PASSWORD = "/".join(["made", "up", "for: this test"])


def _find_postgres() -> Path | None:
    """Return the folder that holds ``initdb``, on PATH or where Debian puts it."""

    found = shutil.which("initdb")
    if found:
        return Path(found).parent
    installed = Path("/usr/lib/postgresql").glob("*/bin/initdb")
    versions = {
        int(path.parts[4]): path.parent for path in installed if path.parts[4].isdigit()
    }
    return versions[max(versions)] if versions else None


PG_BIN = _find_postgres()

needs_postgres = pytest.mark.skipif(
    PG_BIN is None or os.geteuid() == 0,
    reason="needs Postgres's initdb, and a user other than root to run it",
)


@dataclass
class LocalPostgres:
    """A running server, with one database called ``app``."""

    socket_dir: Path
    bin_dir: Path

    @property
    def url(self) -> str:
        host = quote(str(self.socket_dir), safe="")
        return address(OWNER, quote(PASSWORD, safe=""), f"{host}/app")

    @property
    def engine_url(self) -> str:
        """The same address, with the socket where SQLAlchemy looks for one."""

        return address(OWNER, quote(PASSWORD, safe=""), f"/app?host={self.socket_dir}")

    def sql(self, statement: str) -> str:
        return self._tool(
            "psql",
            "--no-psqlrc",
            "--quiet",
            "--tuples-only",
            "--no-align",
            "--set=ON_ERROR_STOP=1",
            "--dbname=app",
            f"--command={statement}",
        )

    def empty(self) -> None:
        """Replace the database with one that has nothing in it."""

        admin = "--maintenance-db=postgres"
        self._tool("dropdb", admin, "--force", "--if-exists", "app")
        self._tool("createdb", admin, "app")

    def _tool(self, name: str, *args: str) -> str:
        return subprocess.run(
            [
                str(self.bin_dir / name),
                f"--host={self.socket_dir}",
                f"--username={OWNER}",
                *args,
            ],
            env=clean_env() | {"PGPASSWORD": PASSWORD},
            capture_output=True,
            text=True,
            check=True,
        ).stdout


def address(user: str, password: str, rest: str) -> str:
    return f"postgresql://{user}:{password}@{rest}"


def clean_env() -> dict[str, str]:
    """The environment without settings meant for some other database."""

    return {
        key: value
        for key, value in os.environ.items()
        if key != "DATABASE_URL" and not key.startswith("PG")
    }


@contextmanager
def local_postgres() -> Iterator[LocalPostgres]:
    """Start a password-protected Postgres, and remove it afterwards."""

    assert PG_BIN is not None
    # A short path: a socket's full name has to stay under about 100 characters.
    folder = Path(tempfile.mkdtemp(prefix="jdbt.", dir="/tmp"))
    data = folder / "data"
    password_file = folder / "password"
    password_file.write_text(PASSWORD)
    options = f"-c listen_addresses='' -c unix_socket_directories='{folder}'"
    try:
        subprocess.run(
            [
                str(PG_BIN / "initdb"),
                f"--pgdata={data}",
                f"--username={OWNER}",
                "--auth=scram-sha-256",
                f"--pwfile={password_file}",
                "--encoding=UTF8",
                "--locale=C",
                "--no-sync",
            ],
            env=clean_env(),
            capture_output=True,
            check=True,
        )
        control = [str(PG_BIN / "pg_ctl"), "-D", str(data), "-w"]
        log = str(folder / "log")
        # pg_ctl hands its own output to the server, so a pipe would never close.
        subprocess.run(
            [*control, "-l", log, "-o", options, "start"],
            env=clean_env() | {"LC_ALL": "C"},
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        try:
            yield LocalPostgres(folder, PG_BIN)
        finally:
            subprocess.run([*control, "-m", "immediate", "stop"], check=True)
    finally:
        shutil.rmtree(folder)
