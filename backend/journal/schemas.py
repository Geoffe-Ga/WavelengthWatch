"""What a device and the server say to each other about a journal."""

from __future__ import annotations

from datetime import UTC, datetime
from enum import StrEnum
from typing import Annotated, Any, Literal
from uuid import UUID

from pydantic import (
    AfterValidator,
    AwareDatetime,
    BaseModel,
    BeforeValidator,
    ConfigDict,
    Field,
    StrictInt,
    TypeAdapter,
)

from ..models import InitiatedBy
from .models import ChangeKind, ChangeSource, JournalChange
from .store import Delete, Put


class Reason(StrEnum):
    """Why a change was not stored. A device keeps the change and shows this."""

    MALFORMED = "malformed"
    CHANGE_ID_USED = "change_id_used"
    BAD_DATE = "bad_date"
    BAD_OFFSET = "bad_offset"
    UNKNOWN_FEELING = "unknown_feeling"
    UNKNOWN_STRATEGY = "unknown_strategy"
    UNKNOWN_ENTRY = "unknown_entry"
    NOT_ADDED_HERE = "not_added_here"
    JOURNAL_FULL = "journal_full"


def _written_out(value: Any) -> Any:
    """Take a moment only as text: a bare number doesn't say what it counts."""

    if not isinstance(value, str) or "T" not in value:
        raise ValueError("a moment is text with a time zone")
    return value


def _countable(value: datetime) -> datetime:
    """Refuse a year so near the ends of time that a time zone can't be applied."""

    if not 1900 <= value.year <= 9000:
        raise ValueError("not a year this can look for")
    return value


Moment = Annotated[AwareDatetime, BeforeValidator(_written_out)]
SearchMoment = Annotated[Moment, AfterValidator(_countable)]
# The catalog's IDs, and what a whole number can hold in Postgres.
CatalogId = Annotated[StrictInt, Field(ge=1, le=2**31 - 1)]


class _Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class PutIn(_Strict):
    """An entry as it should read from now on. Anything left out is empty."""

    kind: Literal["put"]
    change_id: UUID
    entry_id: UUID
    created_at: Moment
    utc_offset_minutes: StrictInt | None = None
    curriculum_id: CatalogId | None = None
    secondary_curriculum_id: CatalogId | None = None
    strategy_id: CatalogId | None = None
    own_strategy_id: UUID | None = None
    initiated_by: InitiatedBy = InitiatedBy.SELF

    def stored_from(self, source: ChangeSource) -> Put:
        return Put(source=source, **self.model_dump(exclude={"kind"}))


class DeleteIn(_Strict):
    """An entry that is gone."""

    kind: Literal["delete"]
    change_id: UUID
    entry_id: UUID

    def stored_from(self, source: ChangeSource) -> Delete:
        return Delete(self.change_id, self.entry_id, source)


ChangeIn = PutIn | DeleteIn
change_reader: TypeAdapter[ChangeIn] = TypeAdapter(
    Annotated[ChangeIn, Field(discriminator="kind")]
)


class SyncIn(_Strict):
    """A device's waiting changes, and how much of which journal it has seen.

    Each change is read on its own later, so that one bad change can't stop the
    rest.
    """

    journal: UUID | None = None
    # Where the person is, for check-ins that don't say how far from UTC.
    time_zone: str | None = None
    cursor: Annotated[StrictInt, Field(ge=0, lt=2**31)] = 0
    changes: list[Any] = Field(default_factory=list)


class Rejected(BaseModel):
    """A change that was not stored, by its place in the request."""

    index: int
    change_id: UUID | None
    reason: Reason


class EntryFields(BaseModel):
    """What was logged."""

    created_at: datetime | None
    utc_offset_minutes: int | None
    curriculum_id: int | None
    secondary_curriculum_id: int | None
    strategy_id: int | None
    own_strategy_id: UUID | None
    initiated_by: InitiatedBy | None


class ChangeOut(EntryFields):
    """One change, as every device sees it."""

    seq: int
    change_id: UUID
    entry_id: UUID
    kind: ChangeKind
    source: ChangeSource


class SyncOut(BaseModel):
    """What became of the changes sent, and what the device hasn't seen."""

    journal: UUID
    accepted: list[UUID]
    rejected: list[Rejected]
    changes: list[ChangeOut]
    cursor: int
    more: bool


class EntryOut(EntryFields):
    """One entry as it stands. ``added_by`` says who may change it."""

    entry_id: UUID
    added_by: ChangeSource


class EntriesOut(BaseModel):
    entries: list[EntryOut]
    more: bool


def _fields(row: JournalChange) -> dict[str, Any]:
    return {name: getattr(row, name) for name in EntryFields.model_fields}


def change_out(row: JournalChange) -> ChangeOut:
    return ChangeOut(
        seq=row.seq,
        change_id=row.change_id,
        entry_id=row.entry_id,
        kind=row.kind,
        source=row.source,
        **_fields(row),
    )


def entry_out(row: JournalChange, added_by: ChangeSource) -> EntryOut:
    return EntryOut(entry_id=row.entry_id, added_by=added_by, **_fields(row))


EARLIEST = datetime(2020, 1, 1, tzinfo=UTC)
# From Baker Island to Kiribati, the widest that clocks on Earth differ.
OFFSETS = range(-720, 841)
