"""Write out everything the server holds about one person's journal.

A long journal comes to tens of megabytes, so it is written piece by piece from
plain rows that were read at one moment.
"""

from __future__ import annotations

from collections.abc import Iterable, Iterator, Sequence
from datetime import datetime
from itertools import batched

from pydantic import BaseModel

from .history import Catalog
from .models import ChangeKind, ChangeSource
from .schemas import EntryWrittenOut, change_kept, written_out
from .store import ChangeRow

AT_A_TIME = 500


class ExportHead(BaseModel):
    """What comes before the entries and the changes."""

    exported_at: datetime
    kept_since: datetime | None = None
    time_zone: str | None = None


def write_export(
    head: ExportHead, changes: Sequence[ChangeRow], catalog: Catalog
) -> Iterator[str]:
    """Yield a JSON object with the head, every entry and every change."""

    yield head.model_dump_json()[:-1]
    yield ',"entries":['
    yield from _items(_entries(changes, catalog))
    yield '],"changes":['
    yield from _items(change_kept(row) for row in changes)
    yield "]}"


def _items(items: Iterable[BaseModel]) -> Iterator[str]:
    separator = ""
    for some in batched(items, AT_A_TIME):
        yield separator + ",".join(item.model_dump_json() for item in some)
        separator = ","


def _entries(
    changes: Sequence[ChangeRow], catalog: Catalog
) -> Iterator[EntryWrittenOut]:
    """Yield each entry as it stands, newest check-in first."""

    added_by: dict[object, ChangeSource] = {}
    latest: dict[object, ChangeRow] = {}
    deleted = {row.entry_id for row in changes if row.kind is ChangeKind.DELETE}
    for row in changes:
        added_by.setdefault(row.entry_id, row.source)
        if row.entry_id not in deleted and row.created_at is not None:
            latest[row.entry_id] = row
    newest_first = sorted(
        latest.values(), key=lambda row: (row.created_at, row.seq), reverse=True
    )
    for row in newest_first:
        yield written_out(row, added_by[row.entry_id], catalog)


__all__ = ["ExportHead", "write_export"]
