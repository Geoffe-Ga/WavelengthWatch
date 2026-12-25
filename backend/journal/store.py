"""Read and add to a signed-in person's journal.

Nothing here commits. The caller owns the transaction, so a group of changes is
stored together or not at all.
"""

from __future__ import annotations

from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from datetime import datetime
from typing import NamedTuple
from uuid import UUID, uuid4

from sqlalchemy import and_, case, delete, distinct, func, or_
from sqlalchemy import select as core_select
from sqlalchemy.dialects import postgresql, sqlite
from sqlalchemy.engine import Engine
from sqlalchemy.orm import aliased
from sqlmodel import Session, col, select
from sqlmodel.sql.expression import SelectOfScalar

from ..models import InitiatedBy
from .models import (
    ChangeKind,
    ChangeSource,
    JournalAccount,
    JournalChange,
    JournalTable,
    OwnStrategy,
)


@dataclass(frozen=True)
class Put:
    """An entry as it should read from now on: a new one, or a correction."""

    change_id: UUID
    entry_id: UUID
    source: ChangeSource
    created_at: datetime
    curriculum_id: int | None = None
    utc_offset_minutes: int | None = None
    secondary_curriculum_id: int | None = None
    strategy_id: int | None = None
    own_strategy_id: UUID | None = None
    initiated_by: InitiatedBy = InitiatedBy.SELF


@dataclass(frozen=True)
class Delete:
    """An entry that is gone."""

    change_id: UUID
    entry_id: UUID
    source: ChangeSource


def create_journal_tables(engine: Engine) -> None:
    """Create the signed-in journal's tables where they are missing."""

    JournalTable.metadata.create_all(engine)


def find_account(session: Session, issuer: str, subject: str) -> JournalAccount | None:
    """Return the account for this sign-in, if it has one."""

    return session.exec(
        select(JournalAccount).where(
            JournalAccount.issuer == issuer, JournalAccount.subject == subject
        )
    ).first()


def open_account(
    session: Session, issuer: str, subject: str, now: datetime
) -> JournalAccount:
    """Return the account for this sign-in, making it the first time."""

    # Another request may make the account at the same moment, or erase it.
    while (account := find_account(session, issuer, subject)) is None:
        _insert_account(session, issuer, subject, now)
    return account


def _insert_account(session: Session, issuer: str, subject: str, now: datetime) -> None:
    row = {
        "id": uuid4(),
        "journal_id": uuid4(),
        "issuer": issuer,
        "subject": subject,
        "created_at": now,
    }
    identity = ["issuer", "subject"]
    connection = session.connection()
    # The same words in SQL, but SQLAlchemy keeps one builder for each database.
    if connection.dialect.name == "sqlite":
        connection.execute(
            sqlite.insert(JournalAccount)
            .values(row)
            .on_conflict_do_nothing(index_elements=identity)
        )
    else:
        connection.execute(
            postgresql.insert(JournalAccount)
            .values(row)
            .on_conflict_do_nothing(index_elements=identity)
        )


def lock_account(session: Session, account_id: UUID) -> JournalAccount:
    """Hold the account until the transaction ends, so writers take turns.

    Check anything that depends on the journal's contents after this, not
    before: until it returns, another writer may still be adding to it.
    """

    return session.exec(
        select(JournalAccount)
        .where(JournalAccount.id == account_id)
        .with_for_update()
        .execution_options(populate_existing=True)
    ).one()


def add_change(
    session: Session, account: JournalAccount, change: Put | Delete, now: datetime
) -> None:
    """Add a new change to an account locked by ``lock_account``.

    Look for it with ``stored_among`` first. The database refuses a repeat when
    the session is flushed.
    """

    account.last_seq += 1
    row = JournalChange(
        account_id=account.id,
        seq=account.last_seq,
        change_id=change.change_id,
        entry_id=change.entry_id,
        kind=ChangeKind.DELETE,
        source=change.source,
        received_at=now,
    )
    if isinstance(change, Put):
        row.kind = ChangeKind.PUT
        row.created_at = change.created_at
        row.utc_offset_minutes = change.utc_offset_minutes
        row.curriculum_id = change.curriculum_id
        row.secondary_curriculum_id = change.secondary_curriculum_id
        row.strategy_id = change.strategy_id
        row.own_strategy_id = change.own_strategy_id
        row.initiated_by = change.initiated_by
    session.add(row)


def stored_among(
    session: Session, account_id: UUID, change_ids: Iterable[UUID]
) -> dict[UUID, UUID]:
    """Return the entry of each of these changes that the account holds."""

    rows = session.exec(
        select(JournalChange.change_id, JournalChange.entry_id).where(
            JournalChange.account_id == account_id,
            col(JournalChange.change_id).in_(list(change_ids)),
        )
    )
    return dict(iter(rows))


def changes_after(
    session: Session, account_id: UUID, seq: int, limit: int
) -> Sequence[JournalChange]:
    """Return up to ``limit`` changes that came after ``seq``, in order."""

    return session.exec(
        select(JournalChange)
        .where(JournalChange.account_id == account_id, JournalChange.seq > seq)
        .order_by(col(JournalChange.seq))
        .limit(limit)
    ).all()


class ChangeRow(NamedTuple):
    """One change, as plain values."""

    seq: int
    change_id: UUID
    entry_id: UUID
    kind: ChangeKind
    source: ChangeSource
    created_at: datetime | None
    utc_offset_minutes: int | None
    curriculum_id: int | None
    secondary_curriculum_id: int | None
    strategy_id: int | None
    own_strategy_id: UUID | None
    initiated_by: InitiatedBy | None
    received_at: datetime


def all_changes(session: Session, account_id: UUID) -> list[ChangeRow]:
    """Return every change the account holds, in order."""

    columns = JournalTable.metadata.tables["journal_change"].columns
    query = (
        core_select(*(columns[name] for name in ChangeRow._fields))
        .where(columns["account_id"] == account_id)
        .order_by(columns["seq"])
    )
    return [ChangeRow._make(row) for row in session.connection().execute(query)]


def current_entries(session: Session, account_id: UUID) -> Sequence[JournalChange]:
    """Return the journal as it stands, newest check-in first.

    Each entry is its last change. An entry that was ever deleted stays gone,
    even when a correction from a device that hadn't heard arrives afterwards.
    """

    return session.exec(_newest_first(_current(account_id))).all()


class CheckInRow(NamedTuple):
    """What was logged in one entry as it stands."""

    at: datetime
    offset_minutes: int | None
    feeling: int | None
    second_feeling: int | None
    strategy: int | None
    own_strategy: UUID | None


def current_check_ins(session: Session, account_id: UUID) -> list[CheckInRow]:
    """Return what the journal as it stands says, in no special order.

    Reads plain values, because a long journal takes seconds to read as objects.
    """

    query = _current(account_id).with_only_columns(
        col(JournalChange.created_at),
        col(JournalChange.utc_offset_minutes),
        col(JournalChange.curriculum_id),
        col(JournalChange.secondary_curriculum_id),
        col(JournalChange.strategy_id),
        col(JournalChange.own_strategy_id),
    )
    rows = session.connection().execute(query)
    return [
        CheckInRow(at, offset, feeling, second, strategy, own)
        for at, offset, feeling, second, strategy, own in rows
        if at is not None
    ]


@dataclass(frozen=True)
class Page:
    """Which part of the journal to read. ``before`` is the last entry seen."""

    limit: int
    start: datetime | None = None
    end: datetime | None = None
    before: JournalChange | None = None


def entries_page(
    session: Session, account_id: UUID, page: Page
) -> Sequence[JournalChange]:
    """Return part of the journal as it stands, newest check-in first."""

    query = _current(account_id)
    created_at = col(JournalChange.created_at)
    if page.start is not None:
        query = query.where(created_at >= page.start)
    if page.end is not None:
        query = query.where(created_at < page.end)
    if page.before is not None:
        same_moment = created_at == page.before.created_at
        query = query.where(
            or_(
                created_at < page.before.created_at,
                and_(same_moment, col(JournalChange.seq) < page.before.seq),
            )
        )
    return session.exec(_newest_first(query).limit(page.limit)).all()


def current_entry(
    session: Session, account_id: UUID, entry_id: UUID
) -> JournalChange | None:
    """Return one entry as it stands, or nothing if it was deleted or never was."""

    return session.exec(
        _current(account_id).where(JournalChange.entry_id == entry_id)
    ).first()


def _current(account_id: UUID) -> SelectOfScalar[JournalChange]:
    deletes = func.sum(case((col(JournalChange.kind) == ChangeKind.DELETE, 1), else_=0))
    latest = (
        select(func.max(JournalChange.seq))
        .where(JournalChange.account_id == account_id)
        .group_by(col(JournalChange.entry_id))
        .having(deletes == 0)
    )
    return select(JournalChange).where(
        JournalChange.account_id == account_id, col(JournalChange.seq).in_(latest)
    )


def _newest_first(
    query: SelectOfScalar[JournalChange],
) -> SelectOfScalar[JournalChange]:
    return query.order_by(
        col(JournalChange.created_at).desc(), col(JournalChange.seq).desc()
    )


@dataclass(frozen=True)
class EntryRecord:
    """Where an entry was first written, and whether it has been deleted."""

    added_by: ChangeSource
    deleted: bool


def entry_records(
    session: Session, account_id: UUID, entry_ids: Iterable[UUID]
) -> dict[UUID, EntryRecord]:
    """Return a record for each of these entries that the account holds."""

    rows = session.exec(
        select(JournalChange.entry_id, JournalChange.source, JournalChange.kind)
        .where(
            JournalChange.account_id == account_id,
            col(JournalChange.entry_id).in_(list(entry_ids)),
        )
        .order_by(col(JournalChange.seq))
    )
    records: dict[UUID, EntryRecord] = {}
    for entry_id, source, kind in rows:
        known = records.get(entry_id, EntryRecord(ChangeSource(source), deleted=False))
        records[entry_id] = EntryRecord(
            known.added_by, known.deleted or kind is ChangeKind.DELETE
        )
    return records


def erase_account(session: Session, account_id: UUID) -> None:
    """Remove an account and everything in its journal. This can't be undone."""

    # Waits for a sync that is under way, so that it can't add to what is gone.
    held = select(JournalAccount.id).where(JournalAccount.id == account_id)
    session.exec(held.with_for_update()).first()
    connection = session.connection()
    for table in (JournalChange, OwnStrategy):
        connection.execute(delete(table).where(col(table.account_id) == account_id))
    connection.execute(
        delete(JournalAccount).where(col(JournalAccount.id) == account_id)
    )


def accounts_to_clean(session: Session, before: datetime) -> Sequence[UUID]:
    """Return the accounts that hold a delete received before a moment."""

    return session.exec(
        select(JournalChange.account_id)
        .where(
            col(JournalChange.kind) == ChangeKind.DELETE,
            JournalChange.received_at < before,
        )
        .distinct()
    ).all()


def forget_deleted(session: Session, account_id: UUID, before: datetime) -> int:
    """Remove what an account's deleted entries said, a while after the delete.

    The delete itself stays: random IDs, where it came from and a date. Without
    it, a correction from a device that has been away for months would bring the
    entry back.
    """

    # Take turns with a sync or an erase of the same journal.
    held = select(JournalAccount.id).where(JournalAccount.id == account_id)
    session.exec(held.with_for_update()).first()
    deleted = aliased(JournalChange)
    gone = select(deleted.entry_id).where(
        deleted.account_id == account_id,
        col(deleted.kind) == ChangeKind.DELETE,
        deleted.received_at < before,
    )
    result = session.connection().execute(
        delete(JournalChange).where(
            col(JournalChange.account_id) == account_id,
            col(JournalChange.kind) == ChangeKind.PUT,
            col(JournalChange.entry_id).in_(gone),
        )
    )
    return result.rowcount


def count_entries(session: Session, account_id: UUID) -> int:
    """Return how many entries the account has ever held, deleted ones included."""

    return session.exec(
        select(func.count(distinct(col(JournalChange.entry_id)))).where(
            JournalChange.account_id == account_id
        )
    ).one()


__all__ = [
    "ChangeRow",
    "Delete",
    "EntryRecord",
    "Page",
    "Put",
    "accounts_to_clean",
    "add_change",
    "all_changes",
    "CheckInRow",
    "changes_after",
    "count_entries",
    "create_journal_tables",
    "current_check_ins",
    "current_entries",
    "current_entry",
    "entries_page",
    "entry_records",
    "erase_account",
    "find_account",
    "forget_deleted",
    "lock_account",
    "open_account",
    "stored_among",
]
