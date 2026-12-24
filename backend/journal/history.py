"""Work out someone's wavelength history from their check-ins.

Plain functions over plain values: nothing here reads a database or a clock. The
numbers are worked out as the watch app's ``LocalAnalyticsCalculator`` does, and
``tests/fixtures/history-parity.json`` holds both to the same answers.

- A feeling is a check-in's first one, except in ``feelings``, which counts the
  second one too.
- A check-in's day and hour are those of the place it was made, when that is
  known, and otherwise those of the person's own time zone.
"""

from __future__ import annotations

from collections import Counter, defaultdict
from collections.abc import Iterable, Mapping, Sequence
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone, tzinfo
from uuid import UUID

from pydantic import BaseModel, Field

MOST_LISTED = 10
ONE_DAY = timedelta(days=1)


@dataclass(frozen=True)
class CheckIn:
    """One entry as it stands."""

    at: datetime
    offset_minutes: int | None = None
    feeling: int | None = None
    second_feeling: int | None = None
    strategy: int | None = None
    own_strategy: UUID | None = None


@dataclass(frozen=True)
class Named:
    """Something in the catalog, and the mode and phase it belongs to."""

    name: str
    layer_id: int
    phase_id: int
    medicinal: bool = False

    @property
    def dosage(self) -> str:
        return "Medicinal" if self.medicinal else "Toxic"


@dataclass(frozen=True)
class Catalog:
    """What the check-ins' IDs mean. Modes and phases are in wavelength order."""

    modes: Mapping[int, str]
    phases: Mapping[int, str]
    feelings: Mapping[int, Named]
    strategies: Mapping[int, Named]


class Overview(BaseModel):
    check_ins: int
    all_time: int
    last_check_in: datetime
    current_streak: int
    longest_streak: int
    medicinal_ratio: float | None
    medicinal_ratio_before: float | None
    different_feelings: int
    different_strategies: int


class Day(BaseModel):
    date: date
    check_ins: int
    medicinal: int
    toxic: int
    phase_id: int | None


class Mode(BaseModel):
    layer_id: int
    name: str
    count: int


class Phase(BaseModel):
    phase_id: int
    name: str
    count: int
    medicinal: int


class Listed(BaseModel):
    name: str
    layer_id: int
    phase_id: int
    count: int


class Feeling(Listed):
    dosage: str


class SelfCare(BaseModel):
    """How often check-ins named a strategy. Someone's own are only counted."""

    with_strategy: int
    top: list[Listed]
    own: int


class EmptyHistory(BaseModel):
    empty: bool = True
    time_zone: str


class History(BaseModel):
    empty: bool = False
    time_zone: str
    start: date = Field(serialization_alias="from")
    end: date = Field(serialization_alias="to")
    overview: Overview
    days: list[Day]
    modes: list[Mode]
    phases: list[Phase]
    feelings: list[Feeling]
    self_care: SelfCare
    hours: list[int]


@dataclass(frozen=True)
class _Placed:
    """A check-in at the local time of the place it was made."""

    check_in: CheckIn
    local: datetime

    @property
    def day(self) -> date:
        return self.local.date()


def work_out(
    check_ins: Sequence[CheckIn],
    catalog: Catalog,
    zone: tzinfo,
    zone_name: str,
    now: datetime,
    days: int,
) -> History | EmptyHistory:
    """Return the last ``days`` days of someone's history, today included."""

    if not check_ins:
        return EmptyHistory(time_zone=zone_name)
    # By the moment itself: when clocks go back, local times come round twice.
    placed = [_place(one, zone) for one in sorted(check_ins, key=lambda one: one.at)]
    today = now.astimezone(zone).date()
    # Someone who logged further east may already have a check-in tomorrow.
    all_days = {one.day for one in placed}
    end = min(max(today, *all_days), today + ONE_DAY)
    start = end - (days - 1) * ONE_DAY
    shown = [one for one in placed if start <= one.day <= end]
    before = [one for one in placed if start - days * ONE_DAY <= one.day < start]
    counted = [one.check_in for one in shown]
    return History(
        time_zone=zone_name,
        start=start,
        end=end,
        overview=Overview(
            check_ins=len(shown),
            all_time=len(placed),
            last_check_in=placed[-1].local,
            current_streak=current_streak(all_days, today),
            longest_streak=longest_streak(all_days),
            medicinal_ratio=_medicinal_ratio(counted, catalog),
            medicinal_ratio_before=_medicinal_ratio(
                [one.check_in for one in before], catalog
            ),
            different_feelings=len(
                {one.feeling for one in counted if one.feeling is not None}
            ),
            different_strategies=len(
                {one.own_strategy or one.strategy for one in counted} - {None}
            ),
        ),
        days=_days(shown, catalog),
        modes=_modes(counted, catalog),
        phases=_phases(counted, catalog),
        feelings=_top_feelings(counted, catalog),
        self_care=_self_care(counted, catalog),
        hours=_hours(shown),
    )


def _place(check_in: CheckIn, zone: tzinfo) -> _Placed:
    if check_in.offset_minutes is not None:
        zone = timezone(timedelta(minutes=check_in.offset_minutes))
    return _Placed(check_in, check_in.at.astimezone(zone))


def current_streak(days: Iterable[date], today: date) -> int:
    """Count the days in a row up to the last check-in, if that is recent.

    Today without a check-in doesn't end a streak: there is still time.
    """

    remaining = set(days)
    day = max(remaining, default=None)
    if day is None or day < today - ONE_DAY:
        return 0
    streak = 0
    while day in remaining:
        streak += 1
        day -= ONE_DAY
    return streak


def longest_streak(days: Iterable[date]) -> int:
    """Return the most days in a row that ever had a check-in."""

    longest = current = 0
    previous: date | None = None
    for day in sorted(set(days)):
        follows = previous is not None and day - previous == ONE_DAY
        current = current + 1 if follows else 1
        longest = max(longest, current)
        previous = day
    return longest


def _known(check_ins: Iterable[CheckIn], catalog: Catalog) -> list[Named]:
    """Return the first feeling of each check-in that named one."""

    return [
        catalog.feelings[one.feeling]
        for one in check_ins
        if one.feeling is not None and one.feeling in catalog.feelings
    ]


def _medicinal_ratio(check_ins: Iterable[CheckIn], catalog: Catalog) -> float | None:
    feelings = _known(check_ins, catalog)
    if not feelings:
        return None
    return sum(one.medicinal for one in feelings) / len(feelings)


def _days(shown: Iterable[_Placed], catalog: Catalog) -> list[Day]:
    by_day: defaultdict[date, list[CheckIn]] = defaultdict(list)
    for one in shown:
        by_day[one.day].append(one.check_in)
    answer = []
    for day, check_ins in sorted(by_day.items()):
        feelings = _known(check_ins, catalog)
        medicinal = sum(one.medicinal for one in feelings)
        answer.append(
            Day(
                date=day,
                check_ins=len(check_ins),
                medicinal=medicinal,
                toxic=len(feelings) - medicinal,
                phase_id=_most_common(one.phase_id for one in feelings),
            )
        )
    return answer


def _most_common(values: Iterable[int]) -> int | None:
    """Return the value seen most, or nothing when two are seen as often."""

    ranked = Counter(values).most_common(2)
    if not ranked or (len(ranked) == 2 and ranked[0][1] == ranked[1][1]):
        return None
    return ranked[0][0]


def _modes(check_ins: Iterable[CheckIn], catalog: Catalog) -> list[Mode]:
    counts = Counter(one.layer_id for one in _known(check_ins, catalog))
    return [
        Mode(layer_id=layer_id, name=name, count=counts[layer_id])
        for layer_id, name in catalog.modes.items()
    ]


def _phases(check_ins: Iterable[CheckIn], catalog: Catalog) -> list[Phase]:
    feelings = _known(check_ins, catalog)
    counts = Counter(one.phase_id for one in feelings)
    medicinal = Counter(one.phase_id for one in feelings if one.medicinal)
    return [
        Phase(
            phase_id=phase_id,
            name=name,
            count=counts[phase_id],
            medicinal=medicinal[phase_id],
        )
        for phase_id, name in catalog.phases.items()
    ]


def _most_often(
    ids: Iterable[int | None], named: Mapping[int, Named]
) -> list[tuple[Named, int]]:
    counts = Counter(one for one in ids if one is not None and one in named)
    ranked = sorted(
        counts.items(), key=lambda pair: (-pair[1], named[pair[0]].name, pair[0])
    )
    return [(named[one], count) for one, count in ranked[:MOST_LISTED]]


def _top_feelings(check_ins: Sequence[CheckIn], catalog: Catalog) -> list[Feeling]:
    ids = [one.feeling for one in check_ins]
    ids += [one.second_feeling for one in check_ins]
    return [
        Feeling(
            name=feeling.name,
            layer_id=feeling.layer_id,
            phase_id=feeling.phase_id,
            dosage=feeling.dosage,
            count=count,
        )
        for feeling, count in _most_often(ids, catalog.feelings)
    ]


def _self_care(check_ins: Sequence[CheckIn], catalog: Catalog) -> SelfCare:
    from_catalog = [one.strategy for one in check_ins if one.own_strategy is None]
    own = sum(one.own_strategy is not None for one in check_ins)
    return SelfCare(
        with_strategy=sum(one is not None for one in from_catalog) + own,
        top=[
            Listed(
                name=strategy.name,
                layer_id=strategy.layer_id,
                phase_id=strategy.phase_id,
                count=count,
            )
            for strategy, count in _most_often(from_catalog, catalog.strategies)
        ],
        own=own,
    )


def _hours(shown: Iterable[_Placed]) -> list[int]:
    counts = Counter(one.local.hour for one in shown)
    return [counts[hour] for hour in range(24)]


__all__ = [
    "Catalog",
    "CheckIn",
    "EmptyHistory",
    "History",
    "Named",
    "current_streak",
    "longest_streak",
    "work_out",
]
