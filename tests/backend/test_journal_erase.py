"""Tests for taking a journal away: downloading it, erasing it, forgetting."""

from __future__ import annotations

import asyncio
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from journal_api import (
    GOBLIN,
    SOMEONE_ELSE,
    TODAY,
    WATCH,
    A,
    B,
    C,
    delete,
    entries,
    feelings,
    moment_ago,
    put,
    sync,
    wait_until_someone_waits_for_a_lock,
)
from journal_sign_in import ISSUER, NOW, SHARED_WITH_GOBLIN, bearer, goblin_pass
from sqlalchemy.exc import OperationalError
from sqlmodel import Session, select

from backend import database
from backend.app import create_application
from backend.journal import store
from backend.journal.cleanup import clean_up, clean_up_daily
from backend.journal.models import ChangeSource, JournalAccount, JournalChange
from backend.journal.store import (
    Put,
    add_change,
    erase_account,
    lock_account,
)

URL = "/api/v2/journal"
D = str(UUID(int=4))


def _erase(api: TestClient, who: Any = WATCH) -> int:
    return api.delete(URL, headers=who).status_code


def _export(api: TestClient, who: Any = WATCH) -> Any:
    response = api.get(f"{URL}/export", headers=who)
    assert response.status_code == 200, response.text
    return response.json()


def _kept() -> tuple[int, int]:
    """Count the accounts and changes in the whole database."""

    with Session(database.engine) as session:
        accounts = session.exec(select(JournalAccount)).all()
        changes = session.exec(select(JournalChange)).all()
        return len(accounts), len(changes)


# Erasing


def test_erasing_leaves_nothing_of_one_person_and_all_of_another(
    api: TestClient,
) -> None:
    sync(api, put(A), put(B), delete(B))
    sync(api, put(A, 7), who=SOMEONE_ELSE)

    assert _erase(api) == 204

    assert _kept() == (1, 1)
    assert feelings(api) == []
    assert feelings(api, who=SOMEONE_ELSE) == [7]


def test_erasing_again_or_with_nothing_there_is_fine(api: TestClient) -> None:
    assert _erase(api) == 204
    sync(api, put(A))
    assert [_erase(api), _erase(api)] == [204, 204]
    assert _kept() == (0, 0)


@pytest.mark.parametrize("who", [GOBLIN, bearer(goblin_pass(scopes=("read",))), {}])
def test_only_the_watch_may_erase(api: TestClient, who: Any) -> None:
    sync(api, put(A, 4))

    assert _erase(api, who) == (403 if who else 401)
    assert feelings(api) == [4]


@pytest.mark.parametrize("changes", [[], [put(B)]])
def test_an_old_device_does_not_fill_it_again(
    api: TestClient, changes: list[Any]
) -> None:
    mine = sync(api, put(A))
    _erase(api)

    body = {"journal": mine["journal"], "cursor": 1, "changes": changes}
    response = api.post(f"{URL}/sync", json=body, headers=WATCH)

    assert response.status_code == 410
    # Not even the empty account that a first sync would make.
    assert _kept() == (0, 0)


def test_a_device_that_lost_its_journals_id_is_stopped_too(api: TestClient) -> None:
    body = {"journal": None, "cursor": 1, "changes": [put(A)]}
    response = api.post(f"{URL}/sync", json=body, headers=WATCH)

    assert response.status_code == 410
    assert _kept() == (0, 0)


def test_a_list_read_while_the_journal_goes_is_empty(
    api: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The erase lands between reading the entries and who added them."""

    sync(api, put(A))
    monkeypatch.setattr("backend.journal.routes.entry_records", lambda *_: {})

    assert entries(api) == {"entries": [], "more": False}


def test_a_first_sync_makes_the_account_even_when_another_was_just_erased(
    api: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    insert = store._insert_account
    tries: list[int] = []

    def beaten_the_first_time(*args: Any) -> None:
        """As when another device's account was in the way, and then erased."""

        tries.append(1)
        if len(tries) > 1:
            insert(*args)

    monkeypatch.setattr(store, "_insert_account", beaten_the_first_time)

    assert sync(api, put(A))["rejected"] == []
    assert (len(tries), _kept()) == (2, (1, 1))


def test_someone_who_erased_may_start_again(api: TestClient) -> None:
    old = sync(api, put(A, 4))
    _erase(api)

    new = sync(api, put(A, 5))

    assert new["journal"] != old["journal"]
    assert [row["seq"] for row in new["changes"]] == [1]
    # The old device still can't tell the new journal from its own by accident.
    body = {"journal": old["journal"], "cursor": old["cursor"]}
    assert api.post(f"{URL}/sync", json=body, headers=WATCH).status_code == 410


def test_looking_makes_no_account(api: TestClient) -> None:
    assert entries(api) == {"entries": [], "more": False}
    assert _export(api)["entries"] == []
    assert api.get(f"{URL}/history", headers=WATCH).json()["empty"] is True
    assert _kept() == (0, 0)


def _needs_two_writers() -> None:
    if database.engine.dialect.name != "postgresql":
        pytest.skip("SQLite has one writer at a time, so nothing can overlap")


def test_a_sync_that_waited_for_an_erase_stores_nothing(api: TestClient) -> None:
    _needs_two_writers()
    mine = sync(api, put(A))
    body = {
        "journal": mine["journal"],
        "cursor": 1,
        "changes": [put(B)],
        "time_zone": "Asia/Kolkata",
    }
    with Session(database.engine) as eraser, ThreadPoolExecutor(1) as pool:
        erase_account(eraser, eraser.exec(select(JournalAccount.id)).one())
        syncing = pool.submit(api.post, f"{URL}/sync", json=body, headers=WATCH)
        try:
            wait_until_someone_waits_for_a_lock()
        finally:
            eraser.commit()
        response = syncing.result(timeout=30)

    assert response.status_code == 410
    assert _kept() == (0, 0)


def test_a_clean_up_waits_for_an_erase_and_then_has_nothing_to_do(
    api: TestClient,
) -> None:
    _needs_two_writers()
    sync(api, put(A), delete(A))
    later = TODAY + timedelta(days=31)
    with Session(database.engine) as eraser, ThreadPoolExecutor(1) as pool:
        erase_account(eraser, eraser.exec(select(JournalAccount.id)).one())
        cleaning = pool.submit(clean_up, database.engine, later)
        try:
            wait_until_someone_waits_for_a_lock()
        finally:
            eraser.commit()
        assert cleaning.result(timeout=30) == 0

    assert _kept() == (0, 0)


def test_an_erase_takes_what_a_sync_was_adding(api: TestClient) -> None:
    _needs_two_writers()
    sync(api, put(A))
    with Session(database.engine) as syncing, ThreadPoolExecutor(1) as pool:
        account = lock_account(syncing, syncing.exec(select(JournalAccount.id)).one())
        added = Put(uuid4(), UUID(B), ChangeSource.WATCH, TODAY, curriculum_id=4)
        add_change(syncing, account, added, TODAY)
        syncing.flush()
        erasing = pool.submit(_erase, api)
        try:
            wait_until_someone_waits_for_a_lock()
        finally:
            syncing.commit()
        assert erasing.result(timeout=30) == 204

    assert _kept() == (0, 0)


# Downloading


def test_the_download_holds_every_entry_and_every_change(api: TestClient) -> None:
    own_strategy = str(uuid4())
    written = put(A, 1, secondary_curriculum_id=10, strategy_id=3)
    changes = [
        put(A, 2),
        written,
        put(B, None, own_strategy_id=own_strategy),
        put(C, 5),
        delete(C),
    ]
    sync(api, *changes, time_zone="America/Los_Angeles")
    sync(api, put(D, 6), who=GOBLIN)
    sync(api, put(D, 7, strategy_id=7, created_at=moment_ago(days=1)))
    sync(api, put(A, 8), who=SOMEONE_ELSE)

    export = _export(api)

    now = TODAY.isoformat().replace("+00:00", "Z")
    assert (export["exported_at"], export["kept_since"]) == (now, now)
    assert export["time_zone"] == "America/Los_Angeles"
    by_id = {entry["entry_id"]: entry for entry in export["entries"]}
    assert [entry["entry_id"] for entry in export["entries"]] == [B, A, D]
    # The watch corrected it, and the goblin still added it.
    assert by_id[D]["added_by"] == "goblin"
    # Retired from the catalog, and still in what people logged.
    assert by_id[D]["strategy"]["name"] == "Baby Waterfall Conventions"
    assert by_id[A]["feeling"] == {
        "curriculum_id": 1,
        "name": "Commitment",
        "mode": "Beige",
        "phase": "Rising",
        "dosage": "Medicinal",
    }
    assert by_id[A]["second_feeling"]["name"] == "Overcommitment"
    assert by_id[A]["second_feeling"]["dosage"] == "Toxic"
    assert by_id[A]["strategy"] == {"strategy_id": 3, "name": "Drinking Water"}
    assert by_id[A]["added_by"] == "watch"
    assert by_id[B]["feeling"] is None
    assert by_id[B]["own_strategy_id"] == own_strategy
    ids = [change["change_id"] for change in changes]
    assert [change["change_id"] for change in export["changes"]][:5] == ids
    assert [change["seq"] for change in export["changes"]] == list(range(1, 8))
    assert export["changes"][0]["curriculum_id"] == 2
    assert {change["received_at"] for change in export["changes"]} == {now}


def test_a_long_journal_is_written_out_whole(api: TestClient) -> None:
    for _ in range(6):
        sync(api, *(put(str(uuid4())) for _ in range(200)))

    export = _export(api)

    assert (len(export["entries"]), len(export["changes"])) == (1200, 1200)


def test_a_slow_download_holds_no_database_connection(
    api: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    in_use: list[int] = []

    def write(*_: Any) -> Iterator[str]:
        in_use.append(database.engine.pool.checkedout())
        yield "{}"

    sync(api, put(A))
    monkeypatch.setattr("backend.journal.routes.write_export", write)

    assert _export(api) == {}
    assert in_use == [0]


def test_downloads_are_few_because_they_are_heavy(api: TestClient) -> None:
    for _ in range(5):
        _export(api)

    assert api.get(f"{URL}/export", headers=WATCH).status_code == 429
    assert feelings(api) == []


def test_the_download_is_a_file_of_ones_own_only(api: TestClient) -> None:
    sync(api, put(A, 4))

    response = api.get(f"{URL}/export", headers=WATCH)

    assert "journal.json" in response.headers["Content-Disposition"]
    assert "user_a" not in response.text
    assert _export(api, who=SOMEONE_ELSE)["changes"] == []


# Forgetting what was deleted


def test_what_a_deleted_entry_said_goes_after_30_days(api: TestClient) -> None:
    sync(api, put(A, 1), put(A, 2), put(B, 3), put(C, 4), put(C, 5), delete(A))
    api.app.state.journal_gate.clock = lambda: NOW + 40_000
    sync(api, delete(B))
    thirty_days = timedelta(days=30)

    assert clean_up(database.engine, TODAY + thirty_days) == 0
    assert clean_up(database.engine, TODAY + thirty_days + timedelta(hours=1)) == 2

    changes = _export(api)["changes"]
    said = [(change["entry_id"], change["curriculum_id"]) for change in changes]
    assert said == [(B, 3), (C, 4), (C, 5), (A, None), (B, None)]
    assert feelings(api) == [5]


def test_a_late_correction_does_not_bring_a_forgotten_entry_back(
    api: TestClient,
) -> None:
    first = put(A, 1)
    mine = sync(api, first, delete(A))
    clean_up(database.engine, TODAY + timedelta(days=31))

    again = sync(api, first, put(A, 2), journal=mine["journal"], cursor=2)

    assert len(again["accepted"]) == 2
    assert feelings(api) == []
    assert _kept() == (1, 1)


def test_the_goblins_late_correction_to_a_deleted_entry_is_just_dropped(
    api: TestClient,
) -> None:
    """The answer is the same before and after what it said is forgotten."""

    sync(api, put(A, 1), who=GOBLIN)
    sync(api, delete(A))
    before = sync(api, put(A, 2), who=GOBLIN)
    clean_up(database.engine, TODAY + timedelta(days=31))
    after = sync(api, put(A, 3), who=GOBLIN)

    assert before["rejected"] == after["rejected"] == []
    assert _kept() == (1, 1)


def test_forgetting_keeps_to_one_account(api: TestClient) -> None:
    """The same entry ID in someone else's journal is someone else's entry."""

    sync(api, put(A, 1), delete(A))
    sync(api, put(A, 2), who=SOMEONE_ELSE)

    assert clean_up(database.engine, TODAY + timedelta(days=31)) == 1
    assert feelings(api, who=SOMEONE_ELSE) == [2]


class _Stopped(Exception):
    pass


def test_it_is_done_at_the_start_and_then_every_day(api: TestClient) -> None:
    sync(api, put(A, 1), delete(A), put(B, 2))
    days = iter([31, 32])
    pauses: list[float] = []

    async def pause(seconds: float) -> None:
        pauses.append(seconds)
        if len(pauses) == 2:
            raise _Stopped

    def clock() -> float:
        return NOW + next(days) * 86_400

    with pytest.raises(_Stopped):
        asyncio.run(clean_up_daily(lambda: database.engine, clock, pause))

    assert pauses == [86_400, 86_400]
    assert _kept() == (1, 2)


def test_a_day_when_the_database_is_away_does_not_end_it() -> None:
    tried: list[int] = []

    def no_database() -> Any:
        tried.append(1)
        raise OperationalError("SELECT 1", {}, Exception("away"))

    async def pause(_: float) -> None:
        if len(tried) == 2:
            raise _Stopped

    with pytest.raises(_Stopped):
        asyncio.run(clean_up_daily(no_database, lambda: NOW, pause))


@pytest.mark.parametrize("switch", ["1", "0"])
def test_the_server_runs_it_only_while_the_journal_is_on(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, switch: str
) -> None:
    seen: list[Any] = []

    async def note_the_start(find_engine: Any, clock: Any) -> None:
        seen.append(find_engine())
        try:
            await asyncio.Event().wait()
        except asyncio.CancelledError:
            seen.append("stopped")
            raise

    before = database.engine
    monkeypatch.setattr("backend.app.clean_up_daily", note_the_start)
    monkeypatch.setenv("WAVELENGTH_JOURNAL", switch)
    monkeypatch.setenv("CLERK_ISSUER", ISSUER)
    monkeypatch.setenv("WAVELENGTH_WATCH_CLIENT_IDS", "watch-client")
    monkeypatch.setenv("WAVELENGTH_GOBLIN_KEY", SHARED_WITH_GOBLIN)
    engine = database.configure_engine(f"sqlite:///{tmp_path / 'journal.db'}")
    try:
        with TestClient(create_application()) as client:
            assert client.get("/health").status_code == 200
    finally:
        engine.dispose()
        monkeypatch.setattr(database, "engine", before)

    assert seen == ([engine, "stopped"] if switch == "1" else [])
