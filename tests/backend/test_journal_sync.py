"""Tests for the signed-in journal's sync and list, over HTTP."""

from __future__ import annotations

import json
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from random import Random
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from hypothesis import given, settings
from hypothesis import strategies as st
from journal_sign_in import (
    ISSUER,
    NOW,
    SETTINGS,
    SHARED_WITH_GOBLIN,
    SignInService,
    bearer,
    goblin_pass,
    watch_token,
)
from local_postgres import local_postgres, needs_postgres
from sqlmodel import Session, select

from backend import database
from backend.app import create_application
from backend.journal.models import ChangeSource, JournalAccount
from backend.journal.settings import JournalSettings
from backend.journal.store import Put, add_change, lock_account

TODAY = datetime.fromtimestamp(NOW, UTC)
WATCH = bearer(watch_token())
GOBLIN = bearer(goblin_pass())
SOMEONE_ELSE = bearer(watch_token("user_b"))
A, B, C = (str(UUID(int=number)) for number in (1, 2, 3))


@pytest.fixture(scope="module")
def postgres_url() -> Iterator[str]:
    with local_postgres() as server:
        server.empty()
        yield server.engine_url


@pytest.fixture(
    scope="module", params=["sqlite", pytest.param("postgres", marks=needs_postgres)]
)
def running(
    request: pytest.FixtureRequest, tmp_path_factory: pytest.TempPathFactory
) -> Iterator[TestClient]:
    """The whole app with the journal on and its catalog seeded."""

    if request.param == "postgres":
        url = request.getfixturevalue("postgres_url")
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
def api(running: TestClient) -> TestClient:
    """The app with nobody's journal in it."""

    _clear(running, replace(SETTINGS, requests_per_minute=10_000))
    return running


def _clear(running: TestClient, journal_settings: JournalSettings) -> None:
    with Session(database.engine) as session:
        for table in ("journal_change", "journal_account"):
            session.connection().exec_driver_sql(f"DELETE FROM {table}")
        session.commit()
    running.app.state.journal_gate = SignInService().gate(journal_settings)


def _moment(**ago: float) -> str:
    return (TODAY - timedelta(**ago)).isoformat()


def put(entry_id: str = A, feeling: int | None = 4, **more: Any) -> dict[str, Any]:
    return {
        "kind": "put",
        "change_id": str(uuid4()),
        "entry_id": entry_id,
        "created_at": _moment(hours=1),
        "curriculum_id": feeling,
        **more,
    }


def delete(entry_id: str = A, **more: Any) -> dict[str, Any]:
    return {
        "kind": "delete",
        "change_id": str(uuid4()),
        "entry_id": entry_id,
        **more,
    }


def sync(api: TestClient, *changes: Any, who: Any = WATCH, **more: Any) -> Any:
    body = {"changes": list(changes), **more}
    # Written out here because httpx can't send some of what a device might.
    headers = who | {"Content-Type": "application/json"}
    response = api.post(
        "/api/v2/journal/sync", content=json.dumps(body), headers=headers
    )
    assert response.status_code == 200, response.text
    return response.json()


def entries(api: TestClient, who: Any = WATCH, **query: Any) -> Any:
    response = api.get("/api/v2/journal/entries", params=query, headers=who)
    assert response.status_code == 200, response.text
    return response.json()


def feelings(api: TestClient, who: Any = WATCH, **query: Any) -> list[int | None]:
    return [entry["curriculum_id"] for entry in entries(api, who, **query)["entries"]]


# Sending and receiving


def test_a_change_goes_in_and_comes_back_whole(api: TestClient) -> None:
    own_strategy = str(uuid4())
    sent = put(
        created_at="2026-12-24T07:30:15.123456-08:00",
        utc_offset_minutes=-480,
        secondary_curriculum_id=9,
        strategy_id=17,
        own_strategy_id=own_strategy,
        initiated_by="scheduled",
    )

    answer = sync(api, sent)

    assert answer["accepted"] == [sent["change_id"]]
    assert answer["rejected"] == []
    assert (answer["cursor"], answer["more"]) == (1, False)
    assert UUID(answer["journal"])
    assert answer["changes"] == [
        sent
        | {"created_at": "2026-12-24T15:30:15.123456Z", "seq": 1, "source": "watch"}
    ]


def test_an_old_check_in_that_named_no_feeling_is_kept(api: TestClient) -> None:
    """The watch still has some from before every check-in had one."""

    old = put(feeling=None, created_at="2025-10-01T08:00:00Z")

    assert sync(api, old)["accepted"] == [old["change_id"]]
    assert feelings(api) == [None]


def test_a_device_gets_only_what_it_has_not_seen(api: TestClient) -> None:
    first = sync(api, put(A, 4))
    sync(api, put(B, 5), who=GOBLIN)

    answer = sync(api, cursor=first["cursor"], journal=first["journal"])

    assert [row["curriculum_id"] for row in answer["changes"]] == [5]
    assert answer["cursor"] == 2
    again = sync(api, cursor=answer["cursor"], journal=answer["journal"])
    assert (again["changes"], again["cursor"]) == ([], 2)


def test_a_long_journal_comes_in_pages(api: TestClient) -> None:
    _clear(api, replace(SETTINGS, changes_per_sync=2))
    sync(api, put(A, 1), put(B, 2))
    sync(api, put(C, 3))

    first = sync(api)
    second = sync(api, cursor=first["cursor"], journal=first["journal"])

    assert ([row["seq"] for row in first["changes"]], first["more"]) == ([1, 2], True)
    assert ([row["seq"] for row in second["changes"]], second["more"]) == ([3], False)


def test_too_many_changes_at_once_are_refused_whole(api: TestClient) -> None:
    _clear(api, replace(SETTINGS, changes_per_sync=1))

    response = api.post(
        "/api/v2/journal/sync", json={"changes": [put(A), put(B)]}, headers=WATCH
    )

    assert response.status_code == 413
    assert feelings(api) == []


def test_the_same_change_again_is_accepted_and_stored_once(api: TestClient) -> None:
    change = put()
    sync(api, change)
    # Much later, and twice in one request.
    api.app.state.journal_gate.clock = lambda: NOW + 40_000

    answer = sync(api, change, change)

    assert answer["accepted"] == [change["change_id"]] * 2
    assert len(answer["changes"]) == 1


def test_nothing_is_stored_for_good_that_the_answer_does_not_say(
    api: TestClient,
) -> None:
    """A change is accepted only once it is really in the database."""

    change = put()
    sync(api, change)

    with Session(database.engine) as session:
        rows = session.connection().exec_driver_sql("SELECT seq FROM journal_change")
        assert len(rows.all()) == 1


# Corrections and deletes


def test_the_last_correction_received_is_the_one_that_shows(api: TestClient) -> None:
    sync(api, put(A, 4))
    sync(api, put(A, 9))
    sync(api, put(A, 5))

    assert feelings(api) == [5]


def test_a_delete_wins_whenever_it_arrives(api: TestClient) -> None:
    sync(api, put(A, 4), delete(A))
    late = put(A, 9)

    answer = sync(api, late)

    assert answer["accepted"] == [late["change_id"]]
    assert feelings(api) == []
    # What a deleted entry would have said is not kept.
    assert [row["curriculum_id"] for row in answer["changes"]] == [4, None]


def test_a_delete_may_arrive_before_its_entry(api: TestClient) -> None:
    sync(api, delete(A))
    sync(api, put(A, 4))

    assert feelings(api) == []


def test_one_id_for_two_changes_is_not_taken_for_a_repeat(api: TestClient) -> None:
    first = put(A, 4)
    second = put(B, 5, change_id=first["change_id"])

    in_one_request = sync(api, first, second)
    later = sync(api, second)

    for answer, index in ((in_one_request, 1), (later, 0)):
        assert answer["rejected"] == [
            {
                "index": index,
                "change_id": first["change_id"],
                "reason": "change_id_used",
            }
        ]
    assert feelings(api) == [4]


# What each may change


def test_the_goblin_may_change_only_what_it_added(api: TestClient) -> None:
    sync(api, put(A, 4))
    sync(api, put(B, 5), who=GOBLIN)

    answer = sync(api, put(A, 1), delete(A), delete(C), put(B, 6), who=GOBLIN)

    reasons = [(one["index"], one["reason"]) for one in answer["rejected"]]
    assert reasons == [
        (0, "not_added_here"),
        (1, "not_added_here"),
        (2, "unknown_entry"),
    ]
    assert sorted(feelings(api)) == [4, 6]


def test_the_watch_may_change_anything_and_the_goblin_still_its_own(
    api: TestClient,
) -> None:
    sync(api, put(B, 5), who=GOBLIN)
    sync(api, put(B, 6))
    [entry] = entries(api)["entries"]
    assert (entry["curriculum_id"], entry["added_by"]) == (6, "goblin")

    sync(api, delete(B), who=GOBLIN)
    assert feelings(api) == []


def test_a_pass_that_may_only_read_cannot_sync(api: TestClient) -> None:
    reading = bearer(goblin_pass(scopes=("read",)))

    response = api.post("/api/v2/journal/sync", json={}, headers=reading)

    assert response.status_code == 403
    assert feelings(api, who=reading) == []


def test_another_persons_entry_id_says_nothing_and_does_nothing(
    api: TestClient,
) -> None:
    mine = put(A, 4)
    sync(api, mine)

    answers = [
        sync(api, dict(mine, curriculum_id=7), delete(B), who=SOMEONE_ELSE),
        sync(api, delete(A), who=SOMEONE_ELSE),
    ]

    assert all(answer["rejected"] == [] for answer in answers)
    assert feelings(api) == [4]
    assert feelings(api, who=SOMEONE_ELSE) == []
    query = {"before": A}
    for who in (SOMEONE_ELSE, bearer(watch_token("user_c"))):
        found = api.get("/api/v2/journal/entries", params=query, headers=who)
        assert found.status_code == 404


def test_the_goblin_cannot_change_an_entry_the_watch_is_adding(
    api: TestClient,
) -> None:
    """The goblin's check waits for the watch's change to be stored."""

    if database.engine.dialect.name != "postgresql":
        pytest.skip("SQLite has one writer at a time, so nothing can overlap")
    sync(api)
    change = put(A, 9)
    with Session(database.engine) as watch, ThreadPoolExecutor(1) as pool:
        account = lock_account(watch, watch.exec(select(JournalAccount.id)).one())
        added = Put(uuid4(), UUID(A), ChangeSource.WATCH, TODAY, curriculum_id=4)
        add_change(watch, account, added, TODAY)
        watch.flush()
        goblin = pool.submit(sync, api, change, who=GOBLIN)
        try:
            _wait_until_someone_waits_for_a_lock()
        finally:
            watch.commit()
        answer = goblin.result(timeout=30)

    assert [one["reason"] for one in answer["rejected"]] == ["not_added_here"]
    assert feelings(api) == [4]


def _wait_until_someone_waits_for_a_lock() -> None:
    """Return once another connection is held up, however long that takes."""

    waiting = "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'"
    with database.engine.connect() as connection:
        for _ in range(3000):
            if connection.exec_driver_sql(waiting).scalar_one():
                return
            connection.exec_driver_sql("SELECT pg_sleep(0.01)")
            connection.commit()
    raise AssertionError("nobody waited for the lock")


# What is turned down


@pytest.mark.parametrize(
    ("wrong", "reason"),
    [
        ({"curriculum_id": 99_999}, "unknown_feeling"),
        ({"secondary_curriculum_id": 99_999}, "unknown_feeling"),
        ({"strategy_id": 99_999}, "unknown_strategy"),
        ({"created_at": "2019-12-31T23:59:59Z"}, "bad_date"),
        ({"created_at": _moment(days=-1, seconds=-1)}, "bad_date"),
        ({"utc_offset_minutes": -721}, "bad_offset"),
        ({"utc_offset_minutes": 841}, "bad_offset"),
        ({"curriculum_id": 0}, "malformed"),
        ({"curriculum_id": 10**30}, "malformed"),
        ({"curriculum_id": "4"}, "malformed"),
        ({"curriculum_id": True}, "malformed"),
        ({"created_at": "2026-12-24T07:30:00"}, "malformed"),
        ({"created_at": 1_798_000_000}, "malformed"),
        ({"created_at": None}, "malformed"),
        ({"initiated_by": "someone"}, "malformed"),
        ({"entry_id": "one"}, "malformed"),
        ({"kind": "erase"}, "malformed"),
        ({"created_at": "1798000000"}, "malformed"),
        ({"created_at": "0001-01-01T00:00:00+14:00"}, "bad_date"),
        ({"created_at": "9999-12-31T23:59:59-14:00"}, "bad_date"),
        ({"entry_id": "\ud800"}, "malformed"),
        ({"feeling": "something new"}, "malformed"),
    ],
)
def test_one_bad_change_is_turned_down_alone(
    api: TestClient, wrong: dict[str, Any], reason: str
) -> None:
    before, bad, after = put(B, 5), put(A) | wrong, put(C, 6)

    answer = sync(api, before, bad, after)

    assert answer["rejected"] == [
        {"index": 1, "change_id": bad["change_id"], "reason": reason}
    ]
    assert answer["accepted"] == [before["change_id"], after["change_id"]]
    assert sorted(feelings(api)) == [5, 6]


@pytest.mark.parametrize("junk", [None, 7, "put", [], {}, {"change_id": 7}])
def test_junk_is_turned_down_by_its_place(api: TestClient, junk: Any) -> None:
    answer = sync(api, junk, put(A, 4))

    assert answer["rejected"] == [
        {"index": 0, "change_id": None, "reason": "malformed"}
    ]
    assert feelings(api) == [4]


@pytest.mark.parametrize(
    "right",
    [
        {"created_at": "2020-01-01T00:00:00Z"},
        {"created_at": _moment(days=-1)},
        {"utc_offset_minutes": -720},
        {"utc_offset_minutes": 840},
        # Retired, and still in old entries.
        {"strategy_id": 7},
    ],
)
def test_what_is_just_inside_the_limits_is_kept(
    api: TestClient, right: dict[str, Any]
) -> None:
    assert sync(api, put() | right)["rejected"] == []


def test_a_full_journal_takes_corrections_and_deletes_only(api: TestClient) -> None:
    _clear(api, replace(SETTINGS, entries_per_account=2))
    sync(api, put(A, 1), put(B, 2))

    answer = sync(api, put(C, 3), put(A, 4), delete(B))

    assert [one["reason"] for one in answer["rejected"]] == ["journal_full"]
    assert feelings(api) == [4]
    # Nor can deletes of entries that never were fill the server up.
    assert [one["reason"] for one in sync(api, delete(C))["rejected"]] == [
        "journal_full"
    ]
    # Corrections run out in the end, but deleting what is there always fits.
    for _ in range(5):
        last = sync(api, put(A, 5))
    assert [one["reason"] for one in last["rejected"]] == ["journal_full"]
    assert sync(api, delete(A))["rejected"] == []
    assert feelings(api) == []


@pytest.mark.parametrize(
    "body",
    [
        {"cursor": -1},
        {"cursor": "1"},
        {"cursor": 10**30},
        {"changes": "x"},
        {"journal": "x"},
        {"other": 1},
        [],
    ],
)
def test_a_request_that_makes_no_sense_is_refused(api: TestClient, body: Any) -> None:
    response = api.post("/api/v2/journal/sync", json=body, headers=WATCH)

    assert response.status_code == 422
    assert response.json() == {"detail": "This request can't be read."}


@pytest.mark.parametrize(
    "raw", ['{"cursor": NaN}', '{"journal": "\\ud800"}', '{"\\ud800": 1}', "{", "\xff"]
)
def test_a_request_that_cannot_even_be_quoted_is_refused(
    api: TestClient, raw: str
) -> None:
    headers = WATCH | {"Content-Type": "application/json"}

    response = api.post(
        "/api/v2/journal/sync", content=raw.encode("latin-1"), headers=headers
    )

    assert response.status_code in (400, 422)


# A device whose copy belongs to another journal


def test_a_copy_of_another_journal_is_never_mixed_in(api: TestClient) -> None:
    theirs = sync(api, put(A, 4), who=SOMEONE_ELSE)

    body = {"journal": theirs["journal"], "cursor": 1, "changes": [put(B, 5)]}
    response = api.post("/api/v2/journal/sync", json=body, headers=WATCH)

    assert response.status_code == 410
    assert feelings(api) == []


@pytest.mark.parametrize("names_journal", [True, False])
def test_a_cursor_the_journal_never_gave_is_refused(
    api: TestClient, names_journal: bool
) -> None:
    mine = sync(api, put(A, 4))
    ahead = {"cursor": 2, "journal": mine["journal"]}
    unnamed = {"cursor": 1}

    response = api.post(
        "/api/v2/journal/sync",
        json=(ahead if names_journal else unnamed) | {"changes": [put(B, 5)]},
        headers=WATCH,
    )

    assert response.status_code == 409
    assert feelings(api) == [4]


def test_after_a_restore_every_device_reads_again(api: TestClient) -> None:
    """Even when the journal has since grown past where the device got to."""

    mine = sync(api, put(A, 4))
    with Session(database.engine) as session:
        account = session.exec(select(JournalAccount)).one()
        account.journal_id, account.restored_at = uuid4(), TODAY
        session.add(account)
        session.commit()
    sync(api, put(B, 5), put(C, 6), who=GOBLIN)

    old_copy = {"journal": mine["journal"], "cursor": mine["cursor"]}
    response = api.post("/api/v2/journal/sync", json=old_copy, headers=WATCH)

    assert response.status_code == 409
    fresh = sync(api)
    assert fresh["journal"] != mine["journal"]
    assert [row["curriculum_id"] for row in fresh["changes"]] == [4, 5, 6]


# The list


def test_the_list_is_newest_first_in_pages(api: TestClient) -> None:
    same = _moment(days=1)
    ids = [str(UUID(int=number)) for number in range(10, 15)]
    ago = [_moment(days=3), same, same, _moment(days=2), _moment(hours=1)]
    changes = [
        put(entry_id, number + 1, created_at=at)
        for number, (entry_id, at) in enumerate(zip(ids, ago, strict=True))
    ]
    sync(api, *changes)

    seen: list[int] = []
    query: dict[str, Any] = {"limit": 2}
    for more in (True, True, False):
        page = entries(api, **query)
        seen += [entry["curriculum_id"] for entry in page["entries"]]
        assert page["more"] is more
        query["before"] = page["entries"][-1]["entry_id"]

    assert seen == [5, 3, 2, 4, 1]


def test_the_list_takes_a_stretch_of_time(api: TestClient) -> None:
    sync(
        api,
        put(A, 1, created_at="2026-12-01T00:00:00Z"),
        put(B, 2, created_at="2026-12-02T00:00:00Z"),
        put(C, 3, created_at="2026-12-03T00:00:00Z"),
    )
    stretch = {"from": "2026-12-01T16:00:00-08:00", "to": "2026-12-03T00:00:00Z"}

    assert feelings(api, **stretch) == [2]


@pytest.mark.parametrize(
    "query",
    [
        {"limit": 0},
        {"limit": 201},
        {"from": "2026-12-01"},
        {"before": "x"},
        {"from": "0001-01-01T00:00:00+14:00"},
        {"to": "9999-12-31T23:59:59-14:00"},
    ],
)
def test_a_list_that_makes_no_sense_is_refused(
    api: TestClient, query: dict[str, Any]
) -> None:
    found = api.get("/api/v2/journal/entries", params=query, headers=WATCH)

    assert found.status_code == 422


# The switch


@pytest.mark.parametrize(("method", "path"), [("POST", "sync"), ("GET", "entries")])
def test_none_of_it_exists_while_the_journal_is_off(
    monkeypatch: pytest.MonkeyPatch, method: str, path: str
) -> None:
    monkeypatch.delenv("WAVELENGTH_JOURNAL", raising=False)
    api = TestClient(create_application())

    response = api.request(method, f"/api/v2/journal/{path}", headers=WATCH)

    assert response.status_code == 404
    assert response.json() == {"detail": "Not Found"}


# Two devices


@dataclass
class Device:
    """What an app keeps: its copy, its waiting changes, and where it got to."""

    api: TestClient
    who: dict[str, str]
    journal: dict[str, int] = field(default_factory=dict)
    deleted: set[str] = field(default_factory=set)
    waiting: list[dict[str, Any]] = field(default_factory=list)
    came_from: str | None = None
    cursor: int = 0

    def write(self, entry_id: str, feeling: int) -> None:
        self.waiting.append(put(entry_id, feeling))

    def erase(self, entry_id: str) -> None:
        self.waiting.append(delete(entry_id))

    def sync(self, *, hears_back: bool = True, order: Random | None = None) -> None:
        """Send what waits. When the answer is lost, all of it is sent again."""

        sent = list(self.waiting)
        if order is not None:
            sent += order.choices(sent, k=2) if sent else []
            order.shuffle(sent)
        answer = sync(
            self.api, *sent, who=self.who, cursor=self.cursor, journal=self.came_from
        )
        if not hears_back:
            return
        assert answer["rejected"] == []
        done = set(answer["accepted"])
        self.waiting = [one for one in self.waiting if one["change_id"] not in done]
        self.came_from, self.cursor = answer["journal"], answer["cursor"]
        for change in answer["changes"]:
            self._apply(change)
        if answer["more"]:
            self.sync()

    def _apply(self, change: dict[str, Any]) -> None:
        if change["kind"] == "delete":
            self.deleted.add(change["entry_id"])
            self.journal.pop(change["entry_id"], None)
        elif change["entry_id"] not in self.deleted:
            self.journal[change["entry_id"]] = change["curriculum_id"]


STEPS = st.lists(
    st.tuples(
        st.integers(0, 1),
        st.sampled_from(["write", "write", "erase", "sync", "lose the answer"]),
        st.integers(1, 4),
        st.integers(1, 60),
    ),
    max_size=30,
)


@settings(max_examples=60, deadline=None, derandomize=True, database=None)
@given(steps=STEPS, seed=st.integers(0, 2**16))
def test_two_devices_always_end_the_same(
    running: TestClient, steps: list[tuple[int, str, int, int]], seed: int
) -> None:
    _clear(running, replace(SETTINGS, requests_per_minute=10_000, changes_per_sync=70))
    order = Random(seed)
    devices = [Device(running, WATCH), Device(running, WATCH)]
    for which, step, entry, feeling in steps:
        device, entry_id = devices[which], str(UUID(int=entry))
        if step == "write":
            device.write(entry_id, feeling)
        elif step == "erase":
            device.erase(entry_id)
        else:
            device.sync(hears_back=step == "sync", order=order)

    for device in (*devices, *devices):
        device.sync()

    listed = {
        entry["entry_id"]: entry["curriculum_id"]
        for entry in entries(running)["entries"]
    }
    assert devices[0].journal == devices[1].journal == listed
