"""Tests for the numbers behind the wavelength history."""

from __future__ import annotations

import csv
import json
from datetime import UTC, date, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import uuid4
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient
from journal_api import GOBLIN, TODAY, WATCH, A, B, C, delete, put, sync
from journal_sign_in import bearer, goblin_pass

from backend.journal.history import (
    Catalog,
    CheckIn,
    EmptyHistory,
    History,
    Named,
    current_streak,
    longest_streak,
    work_out,
)

ROOT = Path(__file__).resolve().parents[2]
PARITY = json.loads((ROOT / "tests/fixtures/history-parity.json").read_text())
PACIFIC = "America/Los_Angeles"
NOW = datetime(2026, 12, 24, 20, 0, tzinfo=UTC)
DAY = date(2026, 12, 24)


def _rows(name: str) -> list[dict[str, str]]:
    path = ROOT / "backend/tools/data" / f"{name}.csv"
    with path.open(newline="", encoding="utf-8-sig") as handle:
        return list(csv.DictReader(handle))


FEELINGS = {
    int(row["id"]): Named(
        row["expression"],
        int(row["stage_id"]),
        int(row["phase_id"]),
        medicinal=row["dosage"] == "Medicinal",
    )
    for row in _rows("curriculum")
}
CATALOG = Catalog(
    modes={int(row["id"]): row["color"] for row in _rows("layer") if row["id"] != "0"},
    phases={int(row["id"]): row["name"] for row in _rows("phase")},
    feelings=FEELINGS,
    strategies={
        int(row["id"]): Named(
            row["strategy"], int(row["color_layer_id"]), int(row["phase_id"])
        )
        for row in _rows("strategy")
    },
)
# In the first phase and mode: 1 is medicinal, 10 is toxic. 2 is medicinal too.
GOOD, HARD, ALSO_GOOD = 1, 10, 2
IN_ANOTHER_PHASE = next(one for one, it in FEELINGS.items() if it.phase_id == 2)


def _ago(days: int, hour: int = 20, **more: Any) -> CheckIn:
    at = datetime(2026, 12, 24, hour, tzinfo=UTC) - timedelta(days=days)
    return CheckIn(at=at, **more)


def _history(*check_ins: CheckIn, days: int = 30, now: datetime = NOW) -> History:
    zone = ZoneInfo(PACIFIC)
    answer = work_out(check_ins, CATALOG, zone, PACIFIC, now, days)
    assert isinstance(answer, History)
    return answer


# The same numbers as the watch


@pytest.mark.parametrize("case", PARITY["cases"], ids=lambda case: case["name"])
def test_the_numbers_are_the_ones_the_watch_shows(case: dict[str, Any]) -> None:
    check_ins = [
        CheckIn(
            at=datetime.fromisoformat(entry["created_at"]),
            offset_minutes=entry["utc_offset_minutes"],
            feeling=entry["curriculum_id"],
            second_feeling=entry["secondary_curriculum_id"],
            strategy=entry["strategy_id"],
        )
        for entry in case["entries"]
    ]
    zone, now = case["time_zone"], datetime.fromisoformat(case["now"])

    got = work_out(check_ins, CATALOG, ZoneInfo(zone), zone, now, days=730)

    want = case["expected"]
    assert isinstance(got, History)
    overview = got.overview
    assert overview.check_ins == overview.all_time == want["total_entries"]
    assert overview.last_check_in == datetime.fromisoformat(want["last_check_in"])
    assert overview.current_streak == want["current_streak"]
    assert overview.longest_streak == want["longest_streak"]
    assert overview.medicinal_ratio == pytest.approx(want["medicinal_ratio"])
    assert overview.different_feelings == want["unique_emotions"]
    assert overview.different_strategies == want["strategies_used"]
    assert _counts((m.layer_id, m.count) for m in got.modes) == want["entries_by_layer"]
    assert (
        _counts((p.phase_id, p.count) for p in got.phases) == want["entries_by_phase"]
    )
    for phase in got.phases:
        medicinal = want["medicinal_by_phase"].get(str(phase.phase_id), 0)
        assert phase.medicinal == medicinal
    assert _counts(enumerate(got.hours)) == want["entries_by_hour"]
    felt = {FEELINGS[int(one)].name: n for one, n in want["times_felt"].items()}
    assert _most_often(felt) == [(one.name, one.count) for one in got.feelings]
    used = {
        CATALOG.strategies[int(one)].name: n for one, n in want["times_used"].items()
    }
    assert _most_often(used) == [(one.name, one.count) for one in got.self_care.top]
    assert got.self_care.with_strategy == sum(used.values())


def test_the_shared_file_names_the_catalog_as_it_is() -> None:
    named = PARITY["catalog"]

    for one, it in named["feelings"].items():
        feeling = FEELINGS[int(one)]
        assert (it["layer_id"], it["phase_id"]) == (feeling.layer_id, feeling.phase_id)
        assert (it["dosage"] == "Medicinal") is feeling.medicinal
    for one, it in named["strategies"].items():
        assert it["phase_id"] == CATALOG.strategies[int(one)].phase_id


def _counts(pairs: Any) -> dict[str, int]:
    return {str(one): count for one, count in pairs if count}


def _most_often(counts: dict[str, int]) -> list[tuple[str, int]]:
    return sorted(counts.items(), key=lambda pair: (-pair[1], pair[0]))[:10]


# Days


def test_a_check_in_belongs_to_the_evening_it_was_made() -> None:
    """Half past eleven at night in California is already tomorrow in UTC."""

    late = CheckIn(at=datetime(2026, 12, 24, 7, 30, tzinfo=UTC), feeling=GOOD)

    history = _history(late)

    assert [day.date for day in history.days] == [date(2026, 12, 23)]
    assert history.hours[23] == 1
    assert history.overview.last_check_in.isoformat() == "2026-12-23T23:30:00-08:00"


def test_a_check_ins_own_offset_comes_first() -> None:
    at = datetime(2026, 12, 23, 20, 0, tzinfo=UTC)

    history = _history(CheckIn(at=at, offset_minutes=330))

    assert [day.date for day in history.days] == [date(2026, 12, 24)]
    assert history.hours[1] == 1


def test_a_check_in_from_further_east_is_not_left_out() -> None:
    """It is already Christmas there, and still Christmas Eve at home."""

    east = CheckIn(at=NOW, offset_minutes=840)

    history = _history(east, _ago(0), days=7)

    assert (history.start, history.end) == (date(2026, 12, 19), date(2026, 12, 25))
    assert history.overview.check_ins == 2
    assert history.overview.current_streak == 2


def test_each_day_says_how_it_went() -> None:
    history = _history(
        _ago(2, feeling=GOOD),
        _ago(0, 17, feeling=GOOD),
        _ago(0, 18, feeling=HARD),
        _ago(0, 19, feeling=IN_ANOTHER_PHASE),
        _ago(0, 20),
        _ago(5, 18, feeling=GOOD),
        _ago(5, 19, feeling=IN_ANOTHER_PHASE),
    )

    medicinal = 1 + FEELINGS[IN_ANOTHER_PHASE].medicinal
    assert [tuple(day.model_dump().values()) for day in history.days] == [
        # Two phases as often as each other: neither is the day's.
        (DAY - timedelta(days=5), 2, medicinal, 2 - medicinal, None),
        (DAY - timedelta(days=2), 1, 1, 0, 1),
        (DAY, 4, medicinal, 3 - medicinal, 1),
    ]


def test_only_the_days_asked_for_count_but_streaks_and_totals_see_it_all() -> None:
    # The first and last days of the stretch before are medicinal, and the days
    # on either side of it are not.
    old = [_ago(6, feeling=HARD, strategy=8)]
    old += [_ago(days, feeling=GOOD, strategy=3) for days in (7, 13)]
    old += [_ago(days, feeling=HARD, strategy=3) for days in (8, 9, 10, 14)]

    history = _history(_ago(0, feeling=GOOD), *old, days=7)

    assert (history.start, history.end) == (DAY - timedelta(days=6), DAY)
    overview = history.overview
    assert (overview.check_ins, overview.all_time) == (2, 8)
    assert (overview.current_streak, overview.longest_streak) == (1, 5)
    assert overview.medicinal_ratio == 0.5
    assert overview.medicinal_ratio_before == 0.4
    assert history.phases[0].count == 2
    assert [(one.name, one.count) for one in history.feelings] == [
        ("Commitment", 1),
        ("Overcommitment", 1),
    ]
    assert [one.dosage for one in history.feelings] == ["Medicinal", "Toxic"]
    assert history.self_care.with_strategy == 1
    assert sum(history.hours) == 2


def test_the_last_check_in_is_the_latest_even_when_clocks_go_back() -> None:
    """1:50 comes round before 1:10 on the night the hour repeats."""

    first = datetime(2026, 11, 1, 8, 50, tzinfo=UTC)
    second = first + timedelta(minutes=20)

    history = _history(CheckIn(at=second), CheckIn(at=first), days=90)

    assert history.overview.last_check_in.astimezone(UTC) == second


def test_a_date_far_ahead_does_not_move_the_stretch_shown() -> None:
    history = _history(_ago(-3), _ago(0), days=7)

    assert history.end == DAY + timedelta(days=1)
    assert history.overview.check_ins == 1


def test_a_ratio_of_nothing_is_not_zero() -> None:
    history = _history(_ago(0))

    assert history.overview.medicinal_ratio is None
    assert history.overview.medicinal_ratio_before is None


def test_a_quiet_stretch_is_not_an_empty_journal() -> None:
    history = _history(_ago(100, feeling=GOOD), days=7)

    assert history.days == []
    assert history.overview.check_ins == 0
    assert history.overview.all_time == 1


# Streaks


@pytest.mark.parametrize(
    ("days_ago", "current", "longest"),
    [
        ([], 0, 0),
        ([0], 1, 1),
        ([1, 2, 3], 3, 3),
        ([2, 3, 4], 0, 3),
        ([0, 1, 3, 4, 5], 2, 3),
        ([0, 0, 1], 2, 2),
        ([-1, 0], 2, 2),
    ],
)
def test_streaks(days_ago: list[int], current: int, longest: int) -> None:
    days = [DAY - timedelta(days=number) for number in days_ago]

    assert current_streak(days, DAY) == current
    assert longest_streak(days) == longest


# Lists


def test_every_mode_and_phase_is_there_in_wavelength_order() -> None:
    history = _history(_ago(0, feeling=GOOD))

    assert [mode.name for mode in history.modes] == [
        "Beige",
        "Purple",
        "Red",
        "Blue",
        "Orange",
        "Green",
        "Yellow",
        "Teal",
        "Ultraviolet",
        "Clear Light",
    ]
    assert [phase.name for phase in history.phases] == [
        "Rising",
        "Peaking",
        "Withdrawal",
        "Diminishing",
        "Bottoming Out",
        "Restoration",
    ]
    assert [mode.count for mode in history.modes] == [1] + [0] * 9
    assert [phase.count for phase in history.phases] == [1] + [0] * 5


def test_ten_feelings_at_most_with_ties_in_name_order() -> None:
    check_ins = [_ago(0, feeling=one) for one in range(1, 13)]

    history = _history(*check_ins, _ago(1, feeling=GOOD, second_feeling=12))

    names = [one.name for one in history.feelings]
    rest = sorted(FEELINGS[one].name for one in range(2, 12))
    twice = sorted([FEELINGS[1].name, FEELINGS[12].name])
    assert names == twice + rest[:8]
    assert [one.count for one in history.feelings] == [2, 2] + [1] * 8
    assert history.feelings[0].dosage in ("Medicinal", "Toxic")


def test_someones_own_strategies_are_counted_and_not_named() -> None:
    mine = uuid4()

    history = _history(
        _ago(0, strategy=3),
        _ago(1, strategy=3),
        _ago(2, own_strategy=mine),
        _ago(3, own_strategy=mine),
        _ago(4, own_strategy=uuid4()),
        _ago(5),
    )

    care = history.self_care
    assert (care.with_strategy, care.own) == (5, 3)
    assert [(one.name, one.count) for one in care.top] == [("Drinking Water", 2)]
    assert history.overview.different_strategies == 3


# Over HTTP


def _get(api: TestClient, who: Any = WATCH, **query: Any) -> Any:
    response = api.get("/api/v2/journal/history", params=query, headers=who)
    assert response.status_code == 200, response.text
    return response.json()


def test_an_empty_journal_says_so(api: TestClient) -> None:
    assert _get(api) == {"empty": True, "time_zone": "UTC"}
    sync(api, put(A), delete(A))
    assert _get(api) == {"empty": True, "time_zone": "UTC"}


def test_the_history_has_the_shape_the_dashboard_was_promised(
    api: TestClient,
) -> None:
    sync(
        api,
        put(A, GOOD, strategy_id=3, secondary_curriculum_id=ALSO_GOOD),
        put(B, HARD, own_strategy_id=str(uuid4())),
        put(C, GOOD),
        delete(C),
        time_zone=PACIFIC,
    )

    history = _get(api, bearer(goblin_pass(scopes=("read",))), days=30)

    here = TODAY.astimezone(ZoneInfo(PACIFIC))
    checked_in = here - timedelta(hours=1)
    assert history["empty"] is False
    assert history["time_zone"] == PACIFIC
    assert history["to"] == here.date().isoformat()
    assert history["from"] == (here.date() - timedelta(days=29)).isoformat()
    assert history["overview"] == {
        "check_ins": 2,
        "all_time": 2,
        "last_check_in": checked_in.isoformat(),
        "current_streak": 1,
        "longest_streak": 1,
        "medicinal_ratio": 0.5,
        "medicinal_ratio_before": None,
        "different_feelings": 2,
        "different_strategies": 2,
    }
    assert history["days"] == [
        {
            "date": checked_in.date().isoformat(),
            "check_ins": 2,
            "medicinal": 1,
            "toxic": 1,
            "phase_id": 1,
        }
    ]
    assert history["modes"][0] == {"layer_id": 1, "name": "Beige", "count": 2}
    assert len(history["modes"]) == 10
    first_phase = {"phase_id": 1, "name": "Rising", "count": 2, "medicinal": 1}
    assert history["phases"][0] == first_phase
    assert history["feelings"][0] == {
        "name": "Commitment",
        "layer_id": 1,
        "phase_id": 1,
        "count": 1,
        "dosage": "Medicinal",
    }
    water = {"name": "Drinking Water", "layer_id": 1, "phase_id": 5, "count": 1}
    felt = [one["name"] for one in history["feelings"]]
    assert felt == ["Commitment", "Inspiration", "Overcommitment"]
    assert history["self_care"] == {"with_strategy": 2, "top": [water], "own": 1}
    assert history["hours"][checked_in.hour] == 2
    assert len(history["hours"]) == 24


@pytest.mark.parametrize(
    ("who", "zone", "kept"),
    [
        (WATCH, "Asia/Kolkata", "Asia/Kolkata"),
        (WATCH, "Mars/Olympus_Mons", PACIFIC),
        (WATCH, "../../etc/passwd", PACIFIC),
        (WATCH, "localtime", PACIFIC),
        (WATCH, "x" * 5000, PACIFIC),
        (WATCH, None, PACIFIC),
        # The goblin doesn't know where the person is.
        (GOBLIN, "Asia/Kolkata", PACIFIC),
    ],
)
def test_the_watch_says_where_the_person_is(
    api: TestClient, who: Any, zone: str | None, kept: str
) -> None:
    sync(api, put(A), time_zone=PACIFIC)

    sync(api, who=who, time_zone=zone)

    assert _get(api)["time_zone"] == kept


@pytest.mark.parametrize("days", [6, 731, "x"])
def test_only_a_week_to_two_years_may_be_asked_for(api: TestClient, days: Any) -> None:
    found = api.get("/api/v2/journal/history", params={"days": days}, headers=WATCH)

    assert found.status_code == 422


def test_a_check_ins_own_offset_reaches_the_history(api: TestClient) -> None:
    sync(api, put(A, utc_offset_minutes=330), time_zone=PACIFIC)

    last = _get(api)["overview"]["last_check_in"]

    assert last.endswith("+05:30")


def test_a_year_is_shown_when_nothing_else_is_asked_for(api: TestClient) -> None:
    sync(api, put(A))

    history = _get(api)

    shown = date.fromisoformat(history["to"]) - date.fromisoformat(history["from"])
    assert shown == timedelta(days=364)


def test_nothing_to_work_out_is_an_empty_history() -> None:
    zone = ZoneInfo(PACIFIC)

    assert work_out([], CATALOG, zone, PACIFIC, NOW, 30) == EmptyHistory(
        time_zone=PACIFIC
    )
