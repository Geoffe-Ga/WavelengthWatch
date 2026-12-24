"""Tables for the signed-in journal.

They have their own ``MetaData``, so ``SQLModel.metadata.create_all`` for the
older tables can't create them: that happens only when the journal is on.

A journal is a list of changes that is only ever added to. A correction is a new
row, so nothing is overwritten without a record of what it said before.
"""

from __future__ import annotations

from datetime import UTC, datetime
from enum import StrEnum
from typing import Any
from uuid import UUID, uuid4

from sqlalchemy import CheckConstraint, DateTime, Dialect
from sqlalchemy import Enum as SAEnum
from sqlalchemy import Index, UniqueConstraint
from sqlalchemy.orm import registry
from sqlalchemy.types import TypeDecorator
from sqlmodel import Field, SQLModel

from ..models import InitiatedBy


class ChangeKind(StrEnum):
    """What a change does to its entry."""

    PUT = "put"
    DELETE = "delete"


class ChangeSource(StrEnum):
    """Where a change was made."""

    WATCH = "watch"
    GOBLIN = "goblin"


class UTCDateTime(TypeDecorator[datetime]):
    """A moment, always handed back in UTC.

    SQLite forgets a time's zone, so a naive value read from it is known to be
    UTC. A naive value going in could mean any zone, so it is refused.
    """

    impl = DateTime(timezone=True)
    cache_ok = True

    def process_bind_param(
        self, value: datetime | None, dialect: Dialect
    ) -> datetime | None:
        if value is None:
            return None
        if value.tzinfo is None:
            raise ValueError("a moment needs a time zone")
        return value.astimezone(UTC)

    def process_result_value(
        self, value: datetime | None, dialect: Dialect
    ) -> datetime | None:
        if value is None:
            return None
        if value.tzinfo is None:
            return value.replace(tzinfo=UTC)
        return value.astimezone(UTC)


def _stored_by_value(kind: type[StrEnum]) -> Any:
    """Store an enum as its value ("put"), in a plain text column."""

    return SAEnum(
        kind,
        native_enum=False,
        length=16,
        values_callable=lambda members: [member.value for member in members],
    )


class JournalTable(SQLModel, registry=registry()):
    """Base for the signed-in journal's tables, with a ``MetaData`` of its own."""


class JournalAccount(JournalTable, table=True):
    """Someone's journal, known by who signed them in and as whom."""

    __tablename__ = "journal_account"
    __table_args__ = (
        UniqueConstraint("issuer", "subject", name="uq_journal_account_identity"),
    )

    id: UUID = Field(default_factory=uuid4, primary_key=True)
    issuer: str
    subject: str
    time_zone: str = "UTC"
    created_at: datetime = Field(sa_type=UTCDateTime)
    # What devices know this journal by. Restoring a backup must give every
    # journal a new one and set ``restored_at``, because a device may hold
    # changes that the backup doesn't (see docs/journal-go-live.md).
    journal_id: UUID = Field(default_factory=uuid4)
    restored_at: datetime | None = Field(default=None, sa_type=UTCDateTime)
    # The highest ``seq`` ever given out. Kept here because the feelings of a
    # deleted entry are removed after 30 days, rows and all, and a number must
    # never be used twice.
    last_seq: int = 0


class JournalChange(JournalTable, table=True):
    """One thing that happened to one entry: written, corrected or deleted."""

    __tablename__ = "journal_change"
    __table_args__ = (
        UniqueConstraint("account_id", "change_id", name="uq_journal_change_id"),
        CheckConstraint(
            "kind = 'delete' OR created_at IS NOT NULL",
            name="ck_journal_change_put_has_a_moment",
        ),
        Index("ix_journal_change_entry", "account_id", "entry_id", "seq"),
    )

    account_id: UUID = Field(foreign_key="journal_account.id", primary_key=True)
    seq: int = Field(primary_key=True)
    change_id: UUID
    entry_id: UUID
    kind: ChangeKind = Field(sa_type=_stored_by_value(ChangeKind))
    # When the check-in was made, and how far that place was from UTC then.
    created_at: datetime | None = Field(default=None, sa_type=UTCDateTime)
    utc_offset_minutes: int | None = None
    # Empty for an old check-in that named no feeling: the watch still has some.
    curriculum_id: int | None = None
    secondary_curriculum_id: int | None = None
    strategy_id: int | None = None
    own_strategy_id: UUID | None = None
    initiated_by: InitiatedBy | None = Field(
        default=None, sa_type=_stored_by_value(InitiatedBy)
    )
    source: ChangeSource = Field(sa_type=_stored_by_value(ChangeSource))
    received_at: datetime = Field(sa_type=UTCDateTime)


class OwnStrategy(JournalTable, table=True):
    """A strategy that someone added, or kept when the app stopped offering it.

    Kept as it stands and not as a list of changes: an entry says what happened,
    and this only names what someone does.
    """

    __tablename__ = "journal_own_strategy"
    __table_args__ = (
        UniqueConstraint("account_id", "strategy_id", name="uq_journal_own_kept"),
    )

    account_id: UUID = Field(foreign_key="journal_account.id", primary_key=True)
    own_strategy_id: UUID = Field(primary_key=True)
    # Its number in the catalog, for one that the app used to offer.
    strategy_id: int | None = None
    name: str
    color: str
    phase_id: int
    created_at: datetime = Field(sa_type=UTCDateTime)
    # When its device last changed it. The latest change is the one that shows.
    changed_at: datetime = Field(sa_type=UTCDateTime)
    # It keeps its name, because an entry on any device may still need it.
    archived: bool = False


__all__ = [
    "ChangeKind",
    "ChangeSource",
    "JournalAccount",
    "JournalChange",
    "JournalTable",
    "OwnStrategy",
    "UTCDateTime",
]
