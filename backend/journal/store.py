"""Read and add to a signed-in person's journal.

Nothing here commits. The caller owns the transaction, so a group of changes is
stored together or not at all.
"""

from __future__ import annotations

from collections.abc import Sequence
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID, uuid4

from sqlalchemy import case, func
from sqlalchemy.dialects import postgresql, sqlite
from sqlalchemy.engine import Engine
from sqlmodel import Session, col, select

from ..models import InitiatedBy
from .models import (
    ChangeKind,
    ChangeSource,
    JournalAccount,
    JournalChange,
    JournalTable,
)


@dataclass(frozen=True)
class Put:
    """An entry as it should read from now on: a new one, or a correction."""

    change_id: UUID
    entry_id: UUID
    source: ChangeSource
    created_at: datetime
    curriculum_id: int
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

    account = find_account(session, issuer, subject)
    if account is None:
        # Another request may make it at the same moment. Saying so here, and
        # not failing, keeps the sign-in's ID out of the database's error log.
        _insert_account(session, issuer, subject, now)
        account = find_account(session, issuer, subject)
    assert account is not None
    return account


def _insert_account(session: Session, issuer: str, subject: str, now: datetime) -> None:
    row = {"id": uuid4(), "issuer": issuer, "subject": subject, "created_at": now}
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
) -> bool:
    """Add one change to an account locked by ``lock_account``.

    Returns whether it was new. A change that was stored before is left as it
    is, however often it is sent.
    """

    if change_is_stored(session, account.id, change.change_id):
        return False
    seq = account.last_seq + 1
    account.last_seq = seq
    row = JournalChange(
        account_id=account.id,
        seq=seq,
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
    session.add(account)
    session.add(row)
    session.flush()
    return True


def change_is_stored(session: Session, account_id: UUID, change_id: UUID) -> bool:
    """Say whether this account already holds this change."""

    found = session.exec(
        select(JournalChange.seq).where(
            JournalChange.account_id == account_id,
            JournalChange.change_id == change_id,
        )
    ).first()
    return found is not None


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


def current_entries(session: Session, account_id: UUID) -> Sequence[JournalChange]:
    """Return the journal as it stands, newest check-in first.

    Each entry is its last change. An entry that was ever deleted stays gone,
    even when a correction from a device that hadn't heard arrives afterwards.
    """

    deletes = func.sum(case((col(JournalChange.kind) == ChangeKind.DELETE, 1), else_=0))
    latest = (
        select(func.max(JournalChange.seq))
        .where(JournalChange.account_id == account_id)
        .group_by(col(JournalChange.entry_id))
        .having(deletes == 0)
    )
    return session.exec(
        select(JournalChange)
        .where(
            JournalChange.account_id == account_id,
            col(JournalChange.seq).in_(latest),
        )
        .order_by(col(JournalChange.created_at).desc(), col(JournalChange.seq).desc())
    ).all()


__all__ = [
    "Delete",
    "Put",
    "add_change",
    "change_is_stored",
    "changes_after",
    "create_journal_tables",
    "current_entries",
    "find_account",
    "lock_account",
    "open_account",
]
