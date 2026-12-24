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
from fastapi.responses import StreamingResponse
from fastapi.routing import APIRoute
from sqlalchemy.exc import NoResultFound
from sqlmodel import Session, col, select

from ..database import get_session
from ..models import Curriculum, Dosage, Layer, Phase, Strategy
from .auth import (
    Caller,
    JournalGate,
    may_erase,
    may_write,
    signed_in,
    too_many_requests,
)
from .export import ExportHead, write_export
from .history import Catalog, CheckIn, EmptyHistory, History, Named, work_out
from .models import ChangeSource, JournalAccount
from .schemas import (
    EntriesOut,
    OneEntryOut,
    OwnStrategiesOut,
    SearchMoment,
    SyncIn,
    SyncOut,
    change_out,
    entry_out,
)
from .store import (
    ChangeRow,
    Page,
    all_changes,
    changes_after,
    current_check_ins,
    current_entry,
    entries_page,
    entry_records,
    erase_account,
    lock_account,
    open_account,
)
from .strategies import MOST_KEPT, store_strategies, strategies_out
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
        raise _too_many(f"Send at most {limit} changes.")
    if len(sent.strategies or ()) > MOST_KEPT:
        raise _too_many(f"Send at most {MOST_KEPT} strategies.")
    now = datetime.fromtimestamp(gate.clock(), UTC)
    account = _journal_for(sent, caller, session, now)
    try:
        if caller.source is ChangeSource.WATCH and _is_a_zone(sent.time_zone):
            lock_account(session, account.id).time_zone = sent.time_zone
        rejected_strategies = store_strategies(
            session, account.id, caller.source, sent.strategies or (), now
        )
        outcome = store_changes(
            session,
            account.id,
            caller.source,
            sent.changes,
            now,
            gate.settings.entries_per_account,
        )
    except NoResultFound:
        # Another device erased the journal while this one waited its turn.
        raise _gone() from None
    rows = changes_after(session, account.id, sent.cursor, limit + 1)
    answer = SyncOut(
        journal=account.journal_id,
        accepted=outcome.accepted,
        rejected=outcome.rejected,
        changes=[change_out(row) for row in rows[:limit]],
        cursor=rows[:limit][-1].seq if rows else sent.cursor,
        more=len(rows) > limit,
    )
    if sent.strategies is not None:
        answer.strategies = strategies_out(session, account.id)
        answer.rejected_strategies = rejected_strategies
    session.commit()
    return answer


def _too_many(detail: str) -> HTTPException:
    return HTTPException(status.HTTP_413_CONTENT_TOO_LARGE, detail)


@cache
def _zones() -> frozenset[str]:
    """Name the zones that stand for a place, and UTC."""

    return frozenset(
        name for name in available_timezones() if "/" in name or name in ("UTC", "GMT")
    )


def _is_a_zone(name: str | None) -> TypeGuard[str]:
    """Say whether this server knows a zone. A phone may know a newer one."""

    return name in _zones()


def _gone() -> HTTPException:
    return HTTPException(
        status.HTTP_410_GONE,
        "This device's copy is of a journal that isn't here: it was erased, or it "
        "is someone else's.",
    )


def _read_again() -> HTTPException:
    return HTTPException(
        status.HTTP_409_CONFLICT,
        "This journal was put back from a backup. Read it again from the start.",
    )


def _journal_for(
    sent: SyncIn, caller: Caller, session: Session, now: datetime
) -> JournalAccount:
    """Return the caller's journal, or stop a device whose copy isn't of it.

    A journal is made only for a device that has never had one. Otherwise a
    watch left in a drawer would bring back an account that someone erased.
    """

    account = None
    if caller.account_id is not None:
        account = session.get(JournalAccount, caller.account_id)
    if account is None:
        if sent.journal is not None or sent.cursor > 0:
            raise _gone()
        return open_account(session, caller.issuer, caller.subject, now)
    known = sent.journal == account.journal_id
    if sent.journal is not None and not known:
        raise _gone() if account.restored_at is None else _read_again()
    if sent.cursor > (account.last_seq if known else 0):
        raise _read_again()
    return account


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

    account_id, last_seen = caller.account_id, None
    if before is not None:
        if account_id is not None:
            last_seen = current_entry(session, account_id, before)
        if last_seen is None:
            raise HTTPException(
                status.HTTP_404_NOT_FOUND, "There is no such entry to go on from."
            )
    account = _account(caller, session)
    if account_id is None or account is None:
        return EntriesOut(time_zone=None, entries=[], more=False)
    time_zone = account.time_zone
    page = Page(limit + 1, start=start, end=end, before=last_seen)
    rows = entries_page(session, account_id, page)
    records = entry_records(session, account_id, [row.entry_id for row in rows[:limit]])
    return EntriesOut(
        time_zone=time_zone,
        entries=[
            entry_out(row, records[row.entry_id].added_by)
            for row in rows[:limit]
            # Unless the journal was erased since the line above.
            if row.entry_id in records
        ],
        more=len(rows) > limit,
    )


@router.get("/entries/{entry_id}")
def one_entry(entry_id: UUID, caller: Reader, session: SessionDep) -> OneEntryOut:
    """Return one entry as it stands."""

    account = _account(caller, session)
    if account is not None:
        time_zone = account.time_zone
        row = current_entry(session, account.id, entry_id)
        record = entry_records(session, account.id, [entry_id]).get(entry_id)
        if row is not None and record is not None:
            entry = entry_out(row, record.added_by)
            return OneEntryOut(time_zone=time_zone, entry=entry)
    raise HTTPException(status.HTTP_404_NOT_FOUND, "There is no such entry.")


@router.get("/strategies")
def strategies(caller: Reader, session: SessionDep) -> OwnStrategiesOut:
    """Return the strategies the person added or kept, archived ones too."""

    account = _account(caller, session)
    held = [] if account is None else strategies_out(session, account.id)
    return OwnStrategiesOut(strategies=held)


@router.get("/history")
def history(
    caller: Reader,
    session: SessionDep,
    gate: Gate,
    days: Annotated[int, Query(ge=7, le=730)] = 365,
) -> History | EmptyHistory:
    """Return the stats the watch app shows, over the last ``days`` days."""

    account = _account(caller, session)
    if account is None:
        return EmptyHistory(time_zone="UTC")
    return work_out(
        [CheckIn(*row) for row in current_check_ins(session, account.id)],
        _catalog(session),
        ZoneInfo(account.time_zone),
        account.time_zone,
        datetime.fromtimestamp(gate.clock(), UTC),
        days,
    )


def _account(caller: Caller, session: Session) -> JournalAccount | None:
    if caller.account_id is None:
        return None
    return session.get(JournalAccount, caller.account_id)


@router.get("/export")
def export(caller: Reader, session: SessionDep, gate: Gate) -> StreamingResponse:
    """Return everything the server holds about someone's journal, as a file."""

    wait = gate.exports.seconds_to_wait(caller.subject, gate.ticks())
    if wait:
        raise too_many_requests(wait)
    account = _account(caller, session)
    head = ExportHead(exported_at=datetime.fromtimestamp(gate.clock(), UTC))
    changes: list[ChangeRow] = []
    if account is not None:
        head.kept_since, head.time_zone = account.created_at, account.time_zone
        changes = all_changes(session, account.id)
        head.own_strategies = strategies_out(session, account.id)
    catalog = _catalog(session)
    # Everything is read. A slow download must not hold a database connection.
    session.close()
    return StreamingResponse(
        write_export(head, changes, catalog),
        media_type="application/json",
        headers={"Content-Disposition": 'attachment; filename="journal.json"'},
    )


@router.delete("", status_code=status.HTTP_204_NO_CONTENT)
def erase(
    caller: Annotated[Caller, Depends(may_erase)], session: SessionDep
) -> Response:
    """Remove someone's journal and account at once and for good."""

    if caller.account_id is not None:
        erase_account(session, caller.account_id)
        session.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)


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
