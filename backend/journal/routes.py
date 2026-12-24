"""The signed-in journal's routes. They exist only while the journal is on."""

from __future__ import annotations

from collections.abc import Callable, Coroutine
from datetime import UTC, datetime
from functools import cache
from typing import Annotated, Any, TypeGuard
from uuid import UUID
from zoneinfo import ZoneInfo, available_timezones

from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    Query,
    Request,
    Response,
    status,
)
from fastapi.exceptions import RequestValidationError
from fastapi.routing import APIRoute
from sqlmodel import Session, col, select

from ..database import get_session
from ..models import Curriculum, Dosage, Layer, Phase, Strategy
from .auth import Caller, JournalGate, may_write, signed_in
from .history import Catalog, CheckIn, EmptyHistory, History, Named, work_out
from .models import ChangeSource, JournalAccount
from .schemas import (
    EntriesOut,
    SearchMoment,
    SyncIn,
    SyncOut,
    change_out,
    entry_out,
)
from .store import (
    Page,
    changes_after,
    current_check_ins,
    current_entry,
    entries_page,
    entry_records,
)
from .sync import store_changes

API_V2_PREFIX = "/api/v2"


class _QuietRoute(APIRoute):
    """Refuses a request that can't be read without repeating what it said.

    FastAPI's own answer quotes the request, which here may hold a feeling, and
    fails to write some of what it can quote.
    """

    def get_route_handler(self) -> Callable[[Request], Coroutine[Any, Any, Response]]:
        handle = super().get_route_handler()

        async def quietly(request: Request) -> Response:
            try:
                return await handle(request)
            except RequestValidationError:
                raise HTTPException(
                    status.HTTP_422_UNPROCESSABLE_CONTENT,
                    "This request can't be read.",
                ) from None

        return quietly


router = APIRouter(
    prefix=f"{API_V2_PREFIX}/journal",
    tags=["signed-in journal"],
    route_class=_QuietRoute,
)

SessionDep = Annotated[Session, Depends(get_session)]
Reader = Annotated[Caller, Depends(signed_in)]
Writer = Annotated[Caller, Depends(may_write)]


def _gate(request: Request) -> JournalGate:
    gate: JournalGate = request.app.state.journal_gate
    return gate


Gate = Annotated[JournalGate, Depends(_gate)]


@router.post("/sync")
def sync(sent: SyncIn, caller: Writer, session: SessionDep, gate: Gate) -> SyncOut:
    """Store a device's waiting changes and return what it hasn't seen."""

    limit = gate.settings.changes_per_sync
    if len(sent.changes) > limit:
        raise HTTPException(
            status.HTTP_413_CONTENT_TOO_LARGE, f"Send at most {limit} changes."
        )
    account = session.get_one(JournalAccount, caller.account_id)
    _check_same_journal(sent, account)
    if caller.source is ChangeSource.WATCH and _is_a_zone(sent.time_zone):
        account.time_zone = sent.time_zone
        session.add(account)
    outcome = store_changes(
        session,
        caller,
        sent.changes,
        datetime.fromtimestamp(gate.clock(), UTC),
        gate.settings.entries_per_account,
    )
    rows = changes_after(session, caller.account_id, sent.cursor, limit + 1)
    answer = SyncOut(
        journal=account.journal_id,
        accepted=outcome.accepted,
        rejected=outcome.rejected,
        changes=[change_out(row) for row in rows[:limit]],
        cursor=rows[:limit][-1].seq if rows else sent.cursor,
        more=len(rows) > limit,
    )
    session.commit()
    return answer


@cache
def _zones() -> frozenset[str]:
    """Name the zones that stand for a place, and UTC."""

    return frozenset(
        name for name in available_timezones() if "/" in name or name in ("UTC", "GMT")
    )


def _is_a_zone(name: str | None) -> TypeGuard[str]:
    """Say whether this server knows a zone. A phone may know a newer one."""

    return name in _zones()


def _check_same_journal(sent: SyncIn, account: JournalAccount) -> None:
    """Stop a device whose copy came from a journal other than this one."""

    known = sent.journal == account.journal_id
    if sent.journal is not None and not known and account.restored_at is None:
        raise HTTPException(
            status.HTTP_410_GONE,
            "This device's copy is of a journal that isn't here: it was erased, "
            "or it is someone else's.",
        )
    ahead = sent.cursor > (account.last_seq if known else 0)
    if ahead or (sent.journal is not None and not known):
        raise HTTPException(
            status.HTTP_409_CONFLICT,
            "This journal was put back from a backup. Read it again from the start.",
        )


@router.get("/entries")
def entries(
    caller: Reader,
    session: SessionDep,
    start: Annotated[SearchMoment | None, Query(alias="from")] = None,
    end: Annotated[SearchMoment | None, Query(alias="to")] = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 50,
    before: UUID | None = None,
) -> EntriesOut:
    """Return the journal as it stands, newest check-in first.

    ``from`` is included and ``to`` is not. ``before`` is the last entry of the
    page before this one.
    """

    last_seen = None
    if before is not None:
        last_seen = current_entry(session, caller.account_id, before)
        if last_seen is None:
            raise HTTPException(
                status.HTTP_404_NOT_FOUND, "There is no such entry to go on from."
            )
    page = Page(limit + 1, start=start, end=end, before=last_seen)
    rows = entries_page(session, caller.account_id, page)
    records = entry_records(
        session, caller.account_id, [row.entry_id for row in rows[:limit]]
    )
    return EntriesOut(
        entries=[
            entry_out(row, records[row.entry_id].added_by) for row in rows[:limit]
        ],
        more=len(rows) > limit,
    )


@router.get("/history")
def history(
    caller: Reader,
    session: SessionDep,
    gate: Gate,
    days: Annotated[int, Query(ge=7, le=730)] = 365,
) -> History | EmptyHistory:
    """Return the stats the watch app shows, over the last ``days`` days."""

    account = session.get_one(JournalAccount, caller.account_id)
    return work_out(
        [CheckIn(*row) for row in current_check_ins(session, caller.account_id)],
        _catalog(session),
        ZoneInfo(account.time_zone),
        account.time_zone,
        datetime.fromtimestamp(gate.clock(), UTC),
        days,
    )


def _catalog(session: Session) -> Catalog:
    feelings = {
        row.id: Named(
            row.expression,
            row.layer_id,
            row.phase_id,
            medicinal=row.dosage is Dosage.MEDICINAL,
        )
        for row in session.exec(select(Curriculum))
        if row.id is not None
    }
    strategies = session.exec(select(Strategy)).all()
    # The strategies sit in a layer of their own, which is not a mode.
    not_modes = {row.layer_id for row in strategies}
    layers = session.exec(select(Layer).order_by(col(Layer.id)))
    phases = session.exec(select(Phase).order_by(col(Phase.id)))
    return Catalog(
        modes={
            row.id: row.color
            for row in layers
            if row.id is not None and row.id not in not_modes
        },
        phases={row.id: row.name for row in phases if row.id is not None},
        feelings=feelings,
        strategies={
            row.id: Named(row.strategy, row.color_layer_id, row.phase_id)
            for row in strategies
            if row.id is not None
        },
    )
