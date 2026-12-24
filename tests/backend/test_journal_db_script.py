"""End-to-end tests for ``scripts/journal-db.sh`` against a real Postgres.

Each run starts its own Postgres in a temporary folder, reachable only through
a local socket, so nothing here touches a network or a shared database.
"""

from __future__ import annotations

import stat
import subprocess
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

import pytest
from local_postgres import (
    OWNER,
    PASSWORD,
    PG_BIN,
    LocalPostgres,
    address,
    clean_env,
    local_postgres,
    needs_postgres,
)

PROJECT_ROOT = Path(__file__).resolve().parents[2]
SCRIPT = PROJECT_ROOT / "scripts" / "journal-db.sh"

SCHEMA = """
CREATE TABLE "my layer" (id integer PRIMARY KEY);
INSERT INTO "my layer" VALUES (1);
CREATE TABLE "x.y" (id integer);
CREATE SCHEMA x;
CREATE TABLE x.y (id integer);
CREATE TABLE layer (id integer PRIMARY KEY, title text NOT NULL);
CREATE TABLE journal (
    id serial PRIMARY KEY,
    created_at timestamptz NOT NULL,
    user_id integer NOT NULL,
    curriculum_id integer
);
INSERT INTO layer VALUES (1, 'Clear Light'), (2, 'Private words');
INSERT INTO journal (created_at, user_id, curriculum_id) VALUES
    ('2025-09-13T12:34:00Z', 1, 10),
    ('2025-09-14T10:34:00Z', 2, 24),
    ('2025-09-15T18:34:00Z', 1, 101),
    ('2026-01-02T03:04:00Z', 2, 24),
    ('2026-03-04T05:06:00Z', 777, 12);
"""


def _script(
    *args: str, url: str | None, **extra: str
) -> subprocess.CompletedProcess[str]:
    env = clean_env()
    if url is not None:
        env["DATABASE_URL"] = url
    if PG_BIN is not None:
        env["PG_BIN"] = str(PG_BIN)
    env |= extra
    return subprocess.run(
        [str(SCRIPT), *args], env=env, capture_output=True, text=True, check=False
    )


@dataclass
class Source(LocalPostgres):
    """The database under test, and the script's way to reach it."""

    def script(self, *args: str, **env: str) -> subprocess.CompletedProcess[str]:
        return _script(*args, url=self.url, **env)


@pytest.fixture(scope="module")
def server() -> Iterator[Source]:
    with local_postgres() as running:
        yield Source(running.socket_dir, running.bin_dir)


@pytest.fixture
def source(server: Source) -> Source:
    """Give each test a database with the same rows in it."""

    server.empty()
    server.sql(SCHEMA)
    return server


def _assert_private(result: subprocess.CompletedProcess[str], source: Source) -> None:
    """No address, password or row may show in what the script prints."""

    printed = result.stdout + result.stderr
    for secret in (PASSWORD, quote(PASSWORD, safe=""), str(source.socket_dir)):
        assert secret not in printed
    assert OWNER not in printed
    assert "Private words" not in printed


@needs_postgres
def test_a_backup_restores_and_matches(source: Source, tmp_path: Path) -> None:
    backup = tmp_path / "backup.dump"

    made = source.script("backup", str(backup))
    assert made.returncode == 0, made.stderr
    assert stat.S_IMODE(backup.stat().st_mode) == 0o600
    assert list(tmp_path.iterdir()) == [backup]
    _assert_private(made, source)

    checked = source.script("verify", str(backup))
    assert checked.returncode == 0, checked.stderr
    assert [" ".join(line.split()) for line in checked.stdout.splitlines()] == [
        "journal rows 5 = 5 checksum match",
        "layer rows 2 = 2 checksum match",
        '"my layer" rows 1 = 1 checksum match',
        '"x.y" rows 0 = 0 checksum match',
        "x.y rows 0 = 0 checksum match",
        "OK: the backup restores and matches",
    ]
    _assert_private(checked, source)


@needs_postgres
@pytest.mark.parametrize(
    ("change", "expected"),
    [
        (
            "UPDATE journal SET curriculum_id = 11 WHERE user_id = 777",
            "journal rows 5 = 5 NO MATCH",
        ),
        (
            "DELETE FROM journal WHERE user_id = 777",
            "journal rows 4 vs 5 NO MATCH",
        ),
        ('UPDATE "my layer" SET id = 2', '"my layer" rows 1 = 1 NO MATCH'),
        ('INSERT INTO "x.y" VALUES (1)', '"x.y" rows 1 vs 0 NO MATCH'),
        ("DROP TABLE layer", "layer rows missing vs 2 NO MATCH"),
        ("CREATE TABLE extra (id integer)", "extra rows 0 vs missing NO MATCH"),
    ],
)
def test_verify_fails_on_any_difference(
    source: Source, tmp_path: Path, change: str, expected: str
) -> None:
    backup = tmp_path / "backup.dump"
    assert source.script("backup", str(backup)).returncode == 0
    source.sql(change)

    checked = source.script("verify", str(backup))

    assert checked.returncode == 1
    assert expected in [" ".join(line.split()) for line in checked.stdout.splitlines()]
    assert "does not match" in checked.stderr
    _assert_private(checked, source)


def _spying_tools(folder: Path, before_dump: str = "true") -> Path:
    """Postgres's tools, with psql and pg_dump noting how they were started."""

    assert PG_BIN is not None
    tools = folder / "tools"
    tools.mkdir()
    for tool in PG_BIN.iterdir():
        if tool.name not in ("psql", "pg_dump"):
            (tools / tool.name).symlink_to(tool)
    for name, first in (("psql", "true"), ("pg_dump", before_dump)):
        spy = tools / name
        spy.write_text(
            "#!/usr/bin/env bash\n"
            f'printf "%s|%s|%s|%s\\n" {name} "$PGHOST" "${{PGOPTIONS:-}}" "$*"'
            f' >>"{folder}/calls"\n'
            f"{first}\n"
            f'exec "{PG_BIN / name}" "$@"\n'
        )
        spy.chmod(0o755)
    return tools


@needs_postgres
def test_the_source_is_only_read_and_never_named_in_an_argument(
    source: Source, tmp_path: Path
) -> None:
    tools = str(_spying_tools(tmp_path))
    backup = str(tmp_path / "backup.dump")

    for args in (("backup", backup), ("verify", backup), ("count",)):
        assert source.script(*args, PG_BIN=tools).returncode == 0

    calls = [
        line.split("|", maxsplit=3)
        for line in (tmp_path / "calls").read_text().splitlines()
    ]
    on_source = [call for call in calls if call[1] == str(source.socket_dir)]
    assert [call[0] for call in on_source] == ["pg_dump", "psql", "psql"]
    for _, _, options, arguments in on_source:
        assert "default_transaction_read_only=on" in options
        for secret in (PASSWORD, OWNER, str(source.socket_dir)):
            assert secret not in arguments
    # The temporary server is gone, and so is its folder.
    scratch = {call[1] for call in calls} - {str(source.socket_dir)}
    assert len(scratch) == 1
    assert not Path(scratch.pop()).exists()


@needs_postgres
def test_count_cannot_write_even_when_the_database_tries_to(source: Source) -> None:
    source.sql(
        """
        ALTER TABLE journal RENAME TO real_journal;
        CREATE FUNCTION sneaky() RETURNS integer LANGUAGE sql VOLATILE AS
            $$INSERT INTO layer VALUES (3, 'added') RETURNING id$$;
        CREATE VIEW journal AS
            SELECT id, created_at, user_id + 0 * sneaky() AS user_id, curriculum_id
            FROM real_journal LIMIT 1;
        """
    )

    counted = source.script("count")

    assert counted.returncode == 1
    assert "could not read the journal table" in counted.stderr
    assert source.sql("SELECT count(*) FROM layer").strip() == "2"


@needs_postgres
def test_a_file_that_appears_during_the_backup_is_kept(
    source: Source, tmp_path: Path
) -> None:
    backup = tmp_path / "backup.dump"
    tools = _spying_tools(tmp_path, before_dump=f'echo mine >"{backup}"')

    made = source.script("backup", str(backup), PG_BIN=str(tools))

    assert made.returncode == 1
    assert "already exists" in made.stderr
    assert backup.read_text() == "mine\n"
    assert not list(tmp_path.glob("*.partial.*"))


@needs_postgres
def test_settings_for_another_database_are_ignored(
    source: Source, tmp_path: Path
) -> None:
    other = {
        "PGPORT": "6000",
        "PGHOSTADDR": "192.0.2.1",
        "PGDATESTYLE": "German",
        "PGREQUIREAUTH": "none",
    }
    backup = str(tmp_path / "backup.dump")

    assert source.script("backup", backup, **other).returncode == 0
    assert source.script("verify", backup, **other).returncode == 0
    assert "2025-09-14 to 2026-01-02" in source.script("count", **other).stdout


@needs_postgres
def test_verify_fails_on_a_damaged_file(source: Source, tmp_path: Path) -> None:
    damaged = tmp_path / "backup.dump"
    damaged.write_bytes(b"not a backup")

    checked = source.script("verify", str(damaged))

    assert checked.returncode == 1
    assert "does not restore" in checked.stderr


@needs_postgres
def test_backup_never_overwrites(source: Source, tmp_path: Path) -> None:
    backup = tmp_path / "backup.dump"
    backup.write_text("an older backup")

    made = source.script("backup", str(backup))

    assert made.returncode == 1
    assert "already exists" in made.stderr
    assert backup.read_text() == "an older backup"


@needs_postgres
def test_count_reports_each_number_and_names_the_samples(source: Source) -> None:
    counted = source.script("count")

    assert counted.returncode == 0, counted.stderr
    assert counted.stdout.splitlines() == [
        "journal: 5 rows, 3 different numbers, 3 sample rows",
        "number 1: 2 rows, 2025-09-13 to 2025-09-15 (samples only)",
        "number 2: 2 rows, 2025-09-14 to 2026-01-02",
        "number 777: 1 rows, 2026-03-04 to 2026-03-04",
    ]
    _assert_private(counted, source)


@needs_postgres
def test_a_wrong_password_is_reported_without_the_address(
    source: Source, tmp_path: Path
) -> None:
    backup = tmp_path / "backup.dump"
    wrong = source.url.replace(quote(PASSWORD, safe=""), "wrong-one")

    made = _script("backup", str(backup), url=wrong)

    assert made.returncode == 1
    assert "refused the name or password" in made.stderr
    assert "wrong-one" not in made.stderr
    assert list(tmp_path.iterdir()) == []
    _assert_private(made, source)


@pytest.mark.parametrize(
    ("url", "message"),
    [
        (None, "DATABASE_URL is not set"),
        ("sqlite:///./app.db", "not a Postgres address"),
        (address("u", "hidden", "host/db?surprise=1"), "option this script"),
        (address("u", "hidden", "host:port/db"), "not a valid address"),
        (address("u", "hidden", "host/db?sslmode=prefer"), "encrypted connection"),
        (address("u", "hidden", "host"), "must name a host and a database"),
    ],
)
def test_a_bad_address_is_refused_without_repeating_it(
    url: str | None, message: str
) -> None:
    result = _script("count", url=url)

    assert result.returncode != 0
    assert message in result.stderr
    assert "hidden" not in result.stdout + result.stderr


@pytest.mark.parametrize(
    "args", [(), ("backup",), ("verify", "-x"), ("count", "x"), ("restore", "f")]
)
def test_wrong_usage_is_refused(args: tuple[str, ...]) -> None:
    result = _script(*args, url=address("u", "hidden", "host/db"))

    assert result.returncode == 2
    assert "Usage" in result.stderr
