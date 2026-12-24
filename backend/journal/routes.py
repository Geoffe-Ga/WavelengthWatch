"""The signed-in journal's routes. They exist only while the journal is on."""

from __future__ import annotations

from collections.abc import Callable, Coroutine
from datetime import UTC, datetime
from typing import Annotated, Any
from uuid import UUID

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
from sqlmodel import Session

from ..database import get_session
from .auth import Caller, JournalGate, may_write, signed_in
from .models import JournalAccount
from .schemas import (
    EntriesOut,
    SearchMoment,
    SyncIn,
    SyncOut,
    change_out,
    entry_out,
)
from .store import Page, changes_after, current_entry, entries_page, entry_records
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
