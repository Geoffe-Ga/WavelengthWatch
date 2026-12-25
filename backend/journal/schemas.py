"""What a device and the server say to each other about a journal."""

from __future__ import annotations

from collections.abc import Mapping
from datetime import UTC, datetime, timedelta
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
from .history import Catalog
from .models import ChangeKind, ChangeSource, JournalChange
from .store import ChangeRow, Delete, Put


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
    BAD_NAME = "bad_name"
    UNKNOWN_COLOR = "unknown_color"
    UNKNOWN_PHASE = "unknown_phase"
    STRATEGIES_FULL = "strategies_full"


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


class Strict(BaseModel):
    """What a device sends. An unknown part is refused, never dropped."""

    model_config = ConfigDict(extra="forbid")


class PutIn(Strict):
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


class DeleteIn(Strict):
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


class SyncIn(Strict):
    """A device's waiting changes, and how much of which journal it has seen.

    Each change is read on its own later, so that one bad change can't stop the
    rest.
    """

    journal: UUID | None = None
    # Where the person is, for check-ins that don't say how far from UTC.
    time_zone: str | None = None
    cursor: Annotated[StrictInt, Field(ge=0, lt=2**31)] = 0
    changes: list[Any] = Field(default_factory=list)
    # The person's own strategies that changed here. Left out by a device that
    # doesn't know of them, which then hears nothing of them either.
    strategies: list[Any] | None = None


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


class OwnStrategyOut(BaseModel):
    """A strategy that someone added, as it stands."""

    own_strategy_id: UUID
    strategy_id: int | None
    name: str
    color: str
    phase_id: int
    created_at: datetime
    changed_at: datetime
    archived: bool


class RejectedStrategy(BaseModel):
    """A strategy that was not stored, by its place in the request."""

    index: int
    reason: Reason


class SyncOut(BaseModel):
    """What became of the changes sent, and what the device hasn't seen."""

    journal: UUID
    accepted: list[UUID]
    rejected: list[Rejected]
    changes: list[ChangeOut]
    cursor: int
    more: bool
    # All of them as they stand, for a device that sent its own.
    strategies: list[OwnStrategyOut] | None = None
    rejected_strategies: list[RejectedStrategy] | None = None


class OwnStrategiesOut(BaseModel):
    """Everything the person added or kept, archived ones too."""

    strategies: list[OwnStrategyOut]


class EntryOut(EntryFields):
    """One entry as it stands. ``added_by`` says who may change it."""

    entry_id: UUID
    added_by: ChangeSource


class ChangeKept(ChangeOut):
    """One change with everything the server holds about it."""

    received_at: datetime


class FeelingOut(BaseModel):
    curriculum_id: int
    name: str
    mode: str
    phase: str
    dosage: str


class StrategyOut(BaseModel):
    strategy_id: int
    name: str


class EntryWrittenOut(EntryOut):
    """One entry as it stands, readable without the catalog."""

    feeling: FeelingOut | None
    second_feeling: FeelingOut | None
    strategy: StrategyOut | None
    own_strategy: str | None


class EntriesOut(BaseModel):
    """A page of entries. The zone is for those that don't say their offset.

    It is null when nothing has been synced yet.
    """

    time_zone: str | None
    entries: list[EntryOut]
    more: bool


class OneEntryOut(BaseModel):
    """One entry, and the zone for one that doesn't say its offset."""

    time_zone: str
    entry: EntryOut


def _fields(row: JournalChange | ChangeRow) -> dict[str, Any]:
    return {name: getattr(row, name) for name in EntryFields.model_fields}


def change_out(row: JournalChange | ChangeRow) -> ChangeOut:
    return ChangeOut(
        seq=row.seq,
        change_id=row.change_id,
        entry_id=row.entry_id,
        kind=row.kind,
        source=row.source,
        **_fields(row),
    )


def change_kept(row: ChangeRow) -> ChangeKept:
    return ChangeKept(received_at=row.received_at, **change_out(row).model_dump())


def written_out(
    row: ChangeRow,
    added_by: ChangeSource,
    catalog: Catalog,
    own_names: Mapping[UUID | None, str],
) -> EntryWrittenOut:
    strategy = catalog.strategies.get(row.strategy_id or 0)
    return EntryWrittenOut(
        **entry_out(row, added_by).model_dump(),
        feeling=_feeling(row.curriculum_id, catalog),
        second_feeling=_feeling(row.secondary_curriculum_id, catalog),
        strategy=(
            StrategyOut(strategy_id=row.strategy_id, name=strategy.name)
            if row.strategy_id is not None and strategy is not None
            else None
        ),
        own_strategy=own_names.get(row.own_strategy_id),
    )


def _feeling(curriculum_id: int | None, catalog: Catalog) -> FeelingOut | None:
    feeling = catalog.feelings.get(curriculum_id or 0)
    if curriculum_id is None or feeling is None:
        return None
    return FeelingOut(
        curriculum_id=curriculum_id,
        name=feeling.name,
        mode=catalog.modes[feeling.layer_id],
        phase=catalog.phases[feeling.phase_id],
        dosage=feeling.dosage,
    )


def entry_out(row: JournalChange | ChangeRow, added_by: ChangeSource) -> EntryOut:
    return EntryOut(entry_id=row.entry_id, added_by=added_by, **_fields(row))


EARLIEST = datetime(2020, 1, 1, tzinfo=UTC)


def is_plausible(moment: datetime, now: datetime) -> bool:
    """Say whether a device's clock can be believed, give or take a day."""

    return EARLIEST <= moment <= now + timedelta(days=1)


# From Baker Island to Kiribati, the widest that clocks on Earth differ.
OFFSETS = range(-720, 841)
