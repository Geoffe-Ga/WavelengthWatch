"""Tests for the strategies people add themselves, over HTTP."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from hypothesis import given, settings
from hypothesis import strategies as st
from journal_api import (
    GOBLIN,
    SOMEONE_ELSE,
    TODAY,
    WATCH,
    A,
    B,
    clear,
    entries,
    moment_ago,
    put,
    sync,
    wait_until_someone_waits_for_a_lock,
)
from journal_sign_in import SETTINGS, bearer, goblin_pass
from sqlmodel import Session, select

from backend import database
from backend.journal.models import ChangeSource, JournalAccount, OwnStrategy
from backend.journal.strategies import store_strategies

URL = "/api/v2/journal"
WALK, CALL = (str(UUID(int=number)) for number in (11, 12))
RETIRED = 7  # Baby Waterfall Conventions
STILL_OFFERED = 3
UNLIMITED = replace(SETTINGS, requests_per_minute=10_000)


def own(own_strategy_id: str = WALK, name: str = "Dog walk", **more: Any) -> Any:
    return {
        "own_strategy_id": own_strategy_id,
        "strategy_id": None,
        "name": name,
        "color": "Green",
        "phase_id": 2,
        "created_at": moment_ago(days=3),
        "changed_at": moment_ago(days=3),
        "archived": False,
        **more,
    }


def send(api: TestClient, *strategies: Any, who: Any = WATCH) -> Any:
    return sync(api, who=who, strategies=list(strategies))


def listed(api: TestClient, who: Any = WATCH) -> Any:
    response = api.get(f"{URL}/strategies", headers=who)
    assert response.status_code == 200, response.text
    return response.json()["strategies"]


def names(rows: Any) -> list[str]:
    return [row["name"] for row in rows]


def reasons(answer: Any) -> list[tuple[int, str]]:
    return [(one["index"], one["reason"]) for one in answer["rejected_strategies"]]


# Sending and reading


def test_a_strategy_goes_in_and_comes_back_whole(api: TestClient) -> None:
    sent = own(
        created_at="2026-12-20T07:30:15.123456-08:00",
        changed_at="2026-12-21T07:30:15-08:00",
    )
    kept = sent | {
        "created_at": "2026-12-20T15:30:15.123456Z",
        "changed_at": "2026-12-21T15:30:15Z",
    }

    answer = send(api, sent)

    assert (answer["strategies"], answer["rejected_strategies"]) == ([kept], [])
    assert listed(api) == [kept]
    assert listed(api, bearer(goblin_pass(scopes=("read",)))) == [kept]
    assert listed(api, SOMEONE_ELSE) == []


def test_a_device_that_does_not_ask_is_told_nothing(api: TestClient) -> None:
    """The first versions that sync know nothing of these."""

    send(api, own())

    answer = sync(api, put(A))

    assert (answer["strategies"], answer["rejected_strategies"]) == (None, None)


def test_a_device_with_nothing_to_send_still_gets_them_all(api: TestClient) -> None:
    send(api, own(WALK), own(CALL, "Call Sam", created_at=moment_ago(days=4)))

    # The one that was added first comes first.
    assert names(send(api)["strategies"]) == ["Call Sam", "Dog walk"]


def test_an_entry_and_its_strategy_may_arrive_together(api: TestClient) -> None:
    sync(api, put(A, own_strategy_id=WALK), strategies=[own(WALK)])

    assert entries(api)["entries"][0]["own_strategy_id"] == WALK
    assert names(listed(api)) == ["Dog walk"]


def test_two_watches_never_mix_theirs_up(api: TestClient) -> None:
    """Each made its own number -1. Only the IDs tell them apart."""

    sync(api, put(A, own_strategy_id=WALK), strategies=[own(WALK)])
    sync(api, put(B, own_strategy_id=CALL), strategies=[own(CALL, "Call Sam")])

    by_id = {row["own_strategy_id"]: row["name"] for row in listed(api)}
    used = {one["entry_id"]: one["own_strategy_id"] for one in entries(api)["entries"]}
    assert (by_id[used[A]], by_id[used[B]]) == ("Dog walk", "Call Sam")


# Changing


def test_the_latest_change_shows_whenever_it_arrives(api: TestClient) -> None:
    renamed = own(
        name="Long walk", color="Red", phase_id=5, changed_at=moment_ago(days=1)
    )
    earlier = own(name="Short walk", changed_at=moment_ago(days=2))
    send(api, own(), renamed)

    # From a watch that was off, and a repeat of what was sent before.
    send(api, earlier, own())

    (kept,) = listed(api)
    said = (kept["name"], kept["color"], kept["phase_id"])
    assert said == ("Long walk", "Red", 5)
    assert kept["created_at"].startswith(moment_ago(days=3)[:19])


def test_an_archived_one_stays_archived_and_keeps_its_name(api: TestClient) -> None:
    sync(api, put(A, own_strategy_id=WALK), strategies=[own(WALK)])
    send(api, own(archived=True, changed_at=moment_ago(days=2)))

    send(api, own(name="Long walk", changed_at=moment_ago(days=1)))

    (kept,) = listed(api)
    assert (kept["archived"], kept["name"]) == (True, "Long walk")


def test_archiving_counts_even_from_a_clock_that_is_behind(api: TestClient) -> None:
    send(api, own(name="Long walk", changed_at=moment_ago(days=1)))
    send(api, own(name="Dog walk", archived=True, changed_at=moment_ago(days=2)))

    (kept,) = listed(api)
    assert (kept["archived"], kept["name"]) == (True, "Long walk")


def test_one_the_app_used_to_offer_is_kept_once(api: TestClient) -> None:
    """Two watches each took it over, under an ID of their own."""

    first = own(WALK, "Baby Waterfall Conventions", strategy_id=RETIRED)
    send(api, first)
    second = first | {"own_strategy_id": CALL, "changed_at": moment_ago(days=1)}

    answer = send(api, second | {"phase_id": 4})

    (kept,) = answer["strategies"]
    assert (kept["own_strategy_id"], kept["phase_id"]) == (WALK, 4)
    assert kept["strategy_id"] == RETIRED


def test_two_of_the_same_in_one_request_are_kept_once(api: TestClient) -> None:
    taken_over = own(WALK, "Baby Waterfall Conventions", strategy_id=RETIRED)
    also = taken_over | {"own_strategy_id": str(uuid4())}

    answer = send(api, taken_over, also, own(CALL, "Call Sam"), own(CALL, "Call Sam"))

    assert reasons(answer) == []
    assert {row["own_strategy_id"] for row in answer["strategies"]} == {WALK, CALL}
    assert len(answer["strategies"]) == 2


# What is turned down


@pytest.mark.parametrize(
    ("wrong", "reason"),
    [
        ({"name": "  \n "}, "bad_name"),
        ({"name": "x" * 481}, "bad_name"),
        ({"name": "a\x00b"}, "bad_name"),
        ({"name": "\ud800"}, "bad_name"),
        ({"name": "\u200b\u2060 \u200d"}, "bad_name"),
        ({"name": None}, "malformed"),
        ({"color": "Strategies"}, "unknown_color"),
        ({"phase_id": 99}, "unknown_phase"),
        ({"strategy_id": STILL_OFFERED}, "unknown_strategy"),
        ({"strategy_id": 99_999}, "unknown_strategy"),
        ({"changed_at": moment_ago(days=-2)}, "bad_date"),
        ({"created_at": "2019-12-31T00:00:00Z"}, "bad_date"),
        ({"changed_at": "2026-12-01"}, "malformed"),
        ({"archived": 1}, "malformed"),
        ({"own_strategy_id": "-1"}, "malformed"),
        ({"extra": 1}, "malformed"),
    ],
)
def test_one_bad_strategy_is_turned_down_alone(
    api: TestClient, wrong: dict[str, Any], reason: str
) -> None:
    answer = send(api, own(WALK) | wrong, own(CALL, "Call Sam"))

    assert reasons(answer) == [(0, reason)]
    assert names(answer["strategies"]) == ["Call Sam"]


@pytest.mark.parametrize("junk", [None, 7, "walk", [], {}])
def test_junk_is_turned_down_by_its_place(api: TestClient, junk: Any) -> None:
    assert reasons(send(api, own(), junk)) == [(1, "malformed")]


def test_a_name_is_tidied_and_may_be_as_long_as_the_app_allows(
    api: TestClient,
) -> None:
    family = "\U0001f468\u200d\U0001f469\u200d\U0001f467\u200d\U0001f466"
    send(api, own(WALK, "  Dog \n walk "), own(CALL, family * 60))

    assert sorted(names(listed(api))) == sorted(["Dog walk", family * 60])


def test_the_goblin_may_read_and_use_them_but_not_change_them(api: TestClient) -> None:
    send(api, own(WALK))

    answer = send(api, own(WALK, "Mine", changed_at=moment_ago(days=1)), who=GOBLIN)
    sync(api, put(A, own_strategy_id=WALK), who=GOBLIN)

    assert reasons(answer) == [(0, "not_added_here")]
    assert names(listed(api)) == ["Dog walk"]
    assert entries(api)["entries"][0]["own_strategy_id"] == WALK


def test_there_is_room_for_500_and_changes_still_fit(api: TestClient) -> None:
    many = [own(str(uuid4()), f"Walk {number}") for number in range(500)]
    send(api, *many)
    renamed = many[0] | {"name": "Renamed", "changed_at": moment_ago(days=1)}

    answer = send(api, own(str(uuid4()), "One more"), renamed)

    assert reasons(answer) == [(0, "strategies_full")]
    assert len(answer["strategies"]) == 500
    assert "Renamed" in names(answer["strategies"])


def test_too_many_at_once_are_refused_whole(api: TestClient) -> None:
    body = {"strategies": [own(str(uuid4())) for _ in range(501)], "changes": [put(A)]}
    response = api.post(f"{URL}/sync", json=body, headers=WATCH)

    assert response.status_code == 413
    assert entries(api)["entries"] == []


def test_a_pass_that_may_only_read_sends_none(api: TestClient) -> None:
    reader = bearer(goblin_pass(scopes=("read",)))
    body = {"strategies": [own()]}

    assert api.post(f"{URL}/sync", json=body, headers=reader).status_code == 403
    assert listed(api) == []


# Taking them away


def test_erasing_takes_them_too_and_only_ones_own(api: TestClient) -> None:
    send(api, own(WALK))
    send(api, own(WALK, "Theirs"), who=SOMEONE_ELSE)

    assert api.delete(URL, headers=WATCH).status_code == 204

    assert listed(api) == []
    assert names(listed(api, SOMEONE_ELSE)) == ["Theirs"]
    with Session(database.engine) as session:
        assert len(session.exec(select(OwnStrategy)).all()) == 1


def test_the_download_names_them(api: TestClient) -> None:
    unknown = str(uuid4())
    sync(
        api,
        put(A, own_strategy_id=WALK),
        put(B, own_strategy_id=unknown),
        strategies=[own(WALK)],
    )

    export = api.get(f"{URL}/export", headers=WATCH).json()

    assert export["own_strategies"] == listed(api)
    named = {one["entry_id"]: one["own_strategy"] for one in export["entries"]}
    assert named == {A: "Dog walk", B: None}


def test_the_history_counts_them_and_never_names_them(api: TestClient) -> None:
    sync(api, put(A, own_strategy_id=WALK), strategies=[own(WALK)])

    response = api.get(f"{URL}/history", headers=GOBLIN)

    assert response.json()["self_care"]["own"] == 1
    assert "Dog walk" not in response.text


# Together


def test_watches_that_send_at_the_same_moment_take_turns(api: TestClient) -> None:
    """Both bring the same one that was retired, and only one row may stay."""

    if database.engine.dialect.name == "sqlite":
        pytest.skip("SQLite has one writer at a time, so nothing can overlap")
    send(api, own(CALL, "Call Sam"))
    taken_over = own(WALK, "Baby Waterfall Conventions", strategy_id=RETIRED)
    with Session(database.engine) as first, ThreadPoolExecutor(1) as other:
        account = first.exec(select(JournalAccount)).one()
        store_strategies(first, account.id, ChangeSource.WATCH, [taken_over], TODAY)
        again = taken_over | {"own_strategy_id": str(uuid4())}
        second = other.submit(send, api, again)
        wait_until_someone_waits_for_a_lock()
        first.commit()
        answer = second.result()

    assert reasons(answer) == []
    assert [row["own_strategy_id"] for row in answer["strategies"]] == sorted(
        [WALK, CALL]
    )


change = st.fixed_dictionaries(
    {
        "own_strategy_id": st.sampled_from([WALK, CALL]),
        "name": st.sampled_from(["One", "Two", "Three"]),
        "archived": st.booleans(),
    }
)


@settings(max_examples=25, deadline=None)
@given(st.lists(change, min_size=1, max_size=6), st.randoms(use_true_random=False))
def test_the_order_they_arrive_in_makes_no_difference(
    journal_server: TestClient, made: list[dict[str, Any]], shuffled: Any
) -> None:
    """Every change was made at its own moment, and some are sent twice."""

    sent = [
        own(**one, changed_at=moment_ago(days=2, minutes=-place))
        for place, one in enumerate(made)
    ]
    clear(journal_server, UNLIMITED)
    expected = send(journal_server, *sent)["strategies"]
    again = [*sent, *shuffled.sample(sent, k=len(sent) // 2)]
    shuffled.shuffle(again)
    clear(journal_server, UNLIMITED)
    for one in again:
        send(journal_server, one)

    def by_id(rows: Any) -> dict[str, Any]:
        return {row["own_strategy_id"]: row for row in rows}

    assert by_id(listed(journal_server)) == by_id(expected)
