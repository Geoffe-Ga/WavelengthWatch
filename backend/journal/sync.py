"""Take a device's waiting changes, storing each good one once."""

from __future__ import annotations

from collections.abc import Collection, Sequence
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Any
from uuid import UUID

from pydantic import ValidationError
from sqlmodel import Session, col, select

from ..models import Curriculum, Strategy
from .auth import Caller
from .models import ChangeSource, JournalAccount
from .schemas import (
    EARLIEST,
    OFFSETS,
    ChangeIn,
    PutIn,
    Reason,
    Rejected,
    change_reader,
)
from .store import (
    EntryRecord,
    add_change,
    count_entries,
    entry_records,
    lock_account,
    stored_among,
)

# Corrections are kept too, so an account's rows need a limit of their own.
CHANGES_PER_ENTRY = 4


@dataclass
class Outcome:
    """What became of each change in one request."""

    accepted: list[UUID] = field(default_factory=list)
    rejected: list[Rejected] = field(default_factory=list)


@dataclass(frozen=True)
class _Catalog:
    """The feelings and strategies named in one request that don't exist."""

    unknown_feelings: Collection[int]
    unknown_strategies: Collection[int]


def store_changes(
    session: Session,
    caller: Caller,
    raw_changes: Sequence[Any],
    now: datetime,
    entries_allowed: int,
) -> Outcome:
    """Store each good change once, in the order given. The caller commits."""

    outcome = Outcome()
    changes = _read(raw_changes, outcome)
    if not changes:
        return outcome
    catalog = _catalog(session, [change for _, change in changes])
    account = lock_account(session, caller.account_id)
    batch = _Batch(session, account, caller.source, now, entries_allowed)
    batch.records = entry_records(
        session, account.id, {change.entry_id for _, change in changes}
    )
    stored = stored_among(session, account.id, {c.change_id for _, c in changes})
    for index, change in changes:
        reason = None
        if change.change_id not in stored:
            reason = _unreadable(change, catalog, now) or batch.store(change)
        elif stored[change.change_id] != change.entry_id:
            reason = Reason.CHANGE_ID_USED
        if reason is None:
            stored[change.change_id] = change.entry_id
            outcome.accepted.append(change.change_id)
        else:
            outcome.rejected.append(
                Rejected(index=index, change_id=change.change_id, reason=reason)
            )
    session.flush()
    outcome.rejected.sort(key=lambda rejected: rejected.index)
    return outcome


def _read(raw_changes: Sequence[Any], outcome: Outcome) -> list[tuple[int, ChangeIn]]:
    changes = []
    for index, raw in enumerate(raw_changes):
        try:
            changes.append((index, change_reader.validate_python(raw)))
        except ValidationError:
            outcome.rejected.append(
                Rejected(
                    index=index, change_id=_change_id(raw), reason=Reason.MALFORMED
                )
            )
    return changes


def _change_id(raw: Any) -> UUID | None:
    """Return the ID of a change that is wrong in some other way."""

    try:
        return UUID(raw["change_id"])
    except (KeyError, TypeError, ValueError, AttributeError):
        return None


def _catalog(session: Session, changes: Sequence[ChangeIn]) -> _Catalog:
    puts = [change for change in changes if isinstance(change, PutIn)]
    feelings = {feeling for put in puts for feeling in _feelings(put)}
    # A retired strategy still counts, because old entries name them.
    strategies = {put.strategy_id for put in puts if put.strategy_id is not None}
    known_feelings = select(Curriculum.id).where(col(Curriculum.id).in_(feelings))
    known_strategies = select(Strategy.id).where(col(Strategy.id).in_(strategies))
    return _Catalog(
        unknown_feelings=feelings.difference(session.exec(known_feelings)),
        unknown_strategies=strategies.difference(session.exec(known_strategies)),
    )


def _feelings(put: PutIn) -> set[int]:
    named = (put.curriculum_id, put.secondary_curriculum_id)
    return {feeling for feeling in named if feeling is not None}


def _unreadable(change: ChangeIn, catalog: _Catalog, now: datetime) -> Reason | None:
    """Say what is wrong with a change on its own, whatever the journal holds."""

    if not isinstance(change, PutIn):
        return None
    offset = change.utc_offset_minutes
    if not EARLIEST <= change.created_at <= now + timedelta(days=1):
        return Reason.BAD_DATE
    if offset is not None and offset not in OFFSETS:
        return Reason.BAD_OFFSET
    if not _feelings(change).isdisjoint(catalog.unknown_feelings):
        return Reason.UNKNOWN_FEELING
    if change.strategy_id in catalog.unknown_strategies:
        return Reason.UNKNOWN_STRATEGY
    return None


class _Batch:
    """One request's changes to one locked account."""

    def __init__(
        self,
        session: Session,
        account: JournalAccount,
        source: ChangeSource,
        now: datetime,
        entries_allowed: int,
    ) -> None:
        self.records: dict[UUID, EntryRecord] = {}
        self._session = session
        self._account = account
        self._source = source
        self._now = now
        self._entries_allowed = entries_allowed
        self._entries = count_entries(session, account.id)

    def store(self, change: ChangeIn) -> Reason | None:
        """Store a change that is new, or say why it can't be."""

        record = self.records.get(change.entry_id)
        reason = self._refusal(change, record)
        if reason is not None:
            return reason
        if record is not None and record.deleted:
            # A delete wins over anything that comes later. What it said is not
            # kept either, because the person asked for it to be gone.
            return None
        add_change(
            self._session, self._account, change.stored_from(self._source), self._now
        )
        self._entries += record is None
        self.records[change.entry_id] = EntryRecord(
            record.added_by if record else self._source,
            deleted=not isinstance(change, PutIn),
        )
        return None

    def _refusal(self, change: ChangeIn, record: EntryRecord | None) -> Reason | None:
        if self._source is ChangeSource.GOBLIN:
            if record is None and not isinstance(change, PutIn):
                return Reason.UNKNOWN_ENTRY
            if record is not None and record.added_by is not ChangeSource.GOBLIN:
                return Reason.NOT_ADDED_HERE
        return self._no_room(change, record)

    def _no_room(self, change: ChangeIn, record: EntryRecord | None) -> Reason | None:
        """Deleting an entry that is there always fits. The rest needs room."""

        rows_allowed = self._entries_allowed * CHANGES_PER_ENTRY
        full = self._account.last_seq >= rows_allowed or (
            record is None and self._entries >= self._entries_allowed
        )
        needs_room = record is None or isinstance(change, PutIn)
        return Reason.JOURNAL_FULL if needs_room and full else None


__all__ = ["Outcome", "store_changes"]
