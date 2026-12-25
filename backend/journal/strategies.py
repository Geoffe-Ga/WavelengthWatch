"""The strategies someone added themselves.

They are only ever a few hundred short rows, so a device sends the ones it changed
and gets the whole list back. The latest change to one shows, whichever order they
arrive in, and an archived one stays archived.

Nothing here commits. The caller owns the transaction.
"""

from __future__ import annotations

from collections.abc import Collection, Sequence
from dataclasses import dataclass
from datetime import datetime
from typing import Any
from unicodedata import category
from uuid import UUID

from pydantic import StrictBool, ValidationError
from sqlmodel import Session, col, select

from ..models import Layer, Phase, Strategy
from .models import ChangeSource, OwnStrategy
from .schemas import (
    CatalogId,
    Moment,
    OwnStrategyOut,
    Reason,
    RejectedStrategy,
    Strict,
    is_plausible,
)
from .store import lock_account

MOST_KEPT = 500
# The app allows 60 characters as a person counts them, and one emoji of a family
# can be eight as a computer does.
LONGEST_NAME = 480
# Control characters, and halves of characters that Postgres can't store.
BROKEN = {"Cc", "Cs"}
# Spaces and joiners, which are part of some names but show nothing on their own.
UNSEEN = {"Cf", "Zs"}


class OwnStrategyIn(Strict):
    """A strategy as its device has it."""

    own_strategy_id: UUID
    strategy_id: CatalogId | None = None
    name: str
    color: str
    phase_id: CatalogId
    created_at: Moment
    changed_at: Moment
    archived: StrictBool = False

    def tidy_name(self) -> str:
        return " ".join(self.name.split())


@dataclass(frozen=True)
class _Places:
    """What a strategy can point at."""

    colors: Collection[str]
    phases: Collection[int]
    retired: Collection[int]


def store_strategies(
    session: Session,
    account_id: UUID,
    source: ChangeSource,
    sent: Sequence[Any],
    now: datetime,
) -> list[RejectedStrategy]:
    """Take in each good one, and say why the others weren't."""

    if not sent:
        return []
    lock_account(session, account_id)
    shelf = _Shelf(session, account_id)
    places = _places(session)
    rejected = []
    for index, raw in enumerate(sent):
        reason = (
            _take(raw, shelf, places, now)
            if source is ChangeSource.WATCH
            else Reason.NOT_ADDED_HERE
        )
        if reason is not None:
            rejected.append(RejectedStrategy(index=index, reason=reason))
    session.flush()
    return rejected


def _take(raw: Any, shelf: _Shelf, places: _Places, now: datetime) -> Reason | None:
    try:
        one = OwnStrategyIn.model_validate(raw)
    except ValidationError:
        return Reason.MALFORMED
    return _unusable(one, places, now) or shelf.keep(one)


def _places(session: Session) -> _Places:
    retired = select(Strategy.id).where(col(Strategy.retired))
    # The strategies sit in a layer of their own, which has no color to give.
    not_colors = select(Strategy.layer_id)
    colors = select(Layer.color).where(col(Layer.id).not_in(not_colors))
    return _Places(
        colors=set(session.exec(colors)),
        phases={one for one in session.exec(select(Phase.id)) if one is not None},
        retired={one for one in session.exec(retired) if one is not None},
    )


def _unusable(one: OwnStrategyIn, places: _Places, now: datetime) -> Reason | None:
    """Say what is wrong with a strategy on its own."""

    name = one.tidy_name()
    if len(name) > LONGEST_NAME or not _can_be_shown(name):
        return Reason.BAD_NAME
    if not (is_plausible(one.created_at, now) and is_plausible(one.changed_at, now)):
        return Reason.BAD_DATE
    if one.color not in places.colors:
        return Reason.UNKNOWN_COLOR
    if one.phase_id not in places.phases:
        return Reason.UNKNOWN_PHASE
    if one.strategy_id is not None and one.strategy_id not in places.retired:
        return Reason.UNKNOWN_STRATEGY
    return None


def _can_be_shown(name: str) -> bool:
    kinds = {category(character) for character in name}
    return kinds.isdisjoint(BROKEN) and not kinds <= UNSEEN


class _Shelf:
    """The strategies of one locked account."""

    def __init__(self, session: Session, account_id: UUID) -> None:
        self._session = session
        self._account_id = account_id
        held = own_strategies(session, account_id)
        self._by_id = {row.own_strategy_id: row for row in held}
        # Two watches may each have taken over the same one that was retired.
        self._retired = {row.strategy_id: row for row in held}
        self._retired.pop(None, None)

    def keep(self, one: OwnStrategyIn) -> Reason | None:
        row = self._by_id.get(one.own_strategy_id) or self._retired.get(one.strategy_id)
        if row is None:
            if len(self._by_id) >= MOST_KEPT:
                return Reason.STRATEGIES_FULL
            self._add(one)
        else:
            self._change(row, one)
        return None

    def _add(self, one: OwnStrategyIn) -> None:
        row = OwnStrategy(
            account_id=self._account_id,
            **one.model_dump(exclude={"name"}),
            name=one.tidy_name(),
        )
        self._session.add(row)
        self._by_id[row.own_strategy_id] = row
        if row.strategy_id is not None:
            self._retired[row.strategy_id] = row

    @staticmethod
    def _change(row: OwnStrategy, one: OwnStrategyIn) -> None:
        if one.changed_at > row.changed_at:
            row.name = one.tidy_name()
            row.color, row.phase_id = one.color, one.phase_id
            row.changed_at = one.changed_at
        row.archived = row.archived or one.archived


def own_strategies(session: Session, account_id: UUID) -> Sequence[OwnStrategy]:
    """Return all of someone's own, archived ones too, oldest first."""

    return session.exec(
        select(OwnStrategy)
        .where(OwnStrategy.account_id == account_id)
        .order_by(col(OwnStrategy.created_at), col(OwnStrategy.own_strategy_id))
    ).all()


def strategies_out(session: Session, account_id: UUID) -> list[OwnStrategyOut]:
    return [
        OwnStrategyOut.model_validate(row, from_attributes=True)
        for row in own_strategies(session, account_id)
    ]


__all__ = [
    "MOST_KEPT",
    "own_strategies",
    "store_strategies",
    "strategies_out",
]
