"""Open a journal only for the person whose token or pass says it is theirs.

Nothing in a request but its ``Authorization`` header says who is asking. Every
failure gets the same answer, so it tells a stranger nothing.
"""

from __future__ import annotations

import logging
import time
from collections.abc import Callable
from dataclasses import dataclass
from functools import partial
from math import ceil
from threading import Lock
from typing import Annotated
from uuid import UUID

from fastapi import Depends, HTTPException, Request, status
from sqlmodel import Session

from ..database import get_session
from .models import ChangeSource
from .settings import JournalSettings
from .store import find_account
from .tokens import (
    LONGEST_TOKEN,
    GoblinPasses,
    Identity,
    KeysUnavailable,
    PublishedKeys,
    Refused,
    WatchTokens,
    fetch_key_set,
)

logger = logging.getLogger(__name__)

WINDOW_SECONDS = 60
EXPORTS_PER_MINUTE = 5


@dataclass(frozen=True)
class Caller:
    """The signed-in person, and what this request may do to their journal.

    ``account_id`` is empty for someone who has no journal, because they never
    synced or have erased it. Only a sync makes one.
    """

    issuer: str
    subject: str
    account_id: UUID | None
    source: ChangeSource
    may_write: bool


class RequestLimit:
    """Counts each account's requests in memory, a minute at a time.

    The service runs as one copy. A second copy would count on its own.
    """

    def __init__(self, per_minute: int) -> None:
        self._per_minute = per_minute
        self._lock = Lock()
        self._windows: dict[str, tuple[float, int]] = {}

    def seconds_to_wait(self, subject: str, now: float) -> int:
        """Count one request. Return 0, or how long to wait before the next."""

        with self._lock:
            started, count = self._windows.get(subject, (now, 0))
            if now - started >= WINDOW_SECONDS:
                self._forget_old(now)
                started, count = now, 0
            if count >= self._per_minute:
                return max(1, ceil(started + WINDOW_SECONDS - now))
            self._windows[subject] = (started, count + 1)
            return 0

    def _forget_old(self, now: float) -> None:
        self._windows = {
            subject: window
            for subject, window in self._windows.items()
            if now - window[0] < WINDOW_SECONDS
        }


class JournalGate:
    """Everything needed to tell who is asking. One lives on ``app.state``."""

    def __init__(
        self,
        settings: JournalSettings,
        fetch_keys: Callable[[str], bytes] = fetch_key_set,
        clock: Callable[[], float] = time.time,
        ticks: Callable[[], float] = time.monotonic,
    ) -> None:
        """``clock`` tells the time. ``ticks`` measures waits, and never jumps."""

        self.issuer = settings.issuer
        self.settings = settings
        self.clock = clock
        self.ticks = ticks
        self.limit = RequestLimit(settings.requests_per_minute)
        # A download of a long journal is far more work than anything else.
        self.exports = RequestLimit(EXPORTS_PER_MINUTE)
        self._passes = GoblinPasses(settings.goblin_key)
        self._tokens = WatchTokens(
            settings.issuer,
            settings.watch_client_ids,
            PublishedKeys(partial(fetch_keys, settings.issuer), ticks),
        )

    def identify(self, authorization: str | None) -> Identity:
        """Return who an ``Authorization`` header belongs to, or refuse it."""

        scheme, _, token = (authorization or "").partition(" ")
        if scheme.lower() != "bearer" or not token or not token.isascii():
            raise Refused("no token")
        if len(token) > LONGEST_TOKEN:
            raise Refused("too long")
        if self._passes.looks_like(token):
            return self._passes.check(token, self.clock())
        return self._tokens.check(token, self.clock())


def _identify(request: Request) -> Identity:
    gate: JournalGate = request.app.state.journal_gate
    try:
        return gate.identify(request.headers.get("Authorization"))
    except Refused as refusal:
        logger.info("journal sign-in refused: %s", refusal)
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Sign in to open your journal.",
            headers={"WWW-Authenticate": "Bearer"},
        ) from None
    except KeysUnavailable:
        # Not a refusal: a watch must not take this as being signed out.
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Sign-in can't be checked right now. Try again soon.",
            headers={"Retry-After": "30"},
        ) from None


def too_many_requests(wait: int) -> HTTPException:
    return HTTPException(
        status_code=status.HTTP_429_TOO_MANY_REQUESTS,
        detail="Too many requests. Wait a moment.",
        headers={"Retry-After": str(wait)},
    )


def signed_in(
    request: Request,
    identity: Annotated[Identity, Depends(_identify)],
    session: Annotated[Session, Depends(get_session)],
) -> Caller:
    """Let a request read the journal of the person it proves to come from."""

    gate: JournalGate = request.app.state.journal_gate
    wait = gate.limit.seconds_to_wait(identity.subject, gate.ticks())
    if wait:
        raise too_many_requests(wait)
    account = find_account(session, gate.issuer, identity.subject)
    return Caller(
        issuer=gate.issuer,
        subject=identity.subject,
        account_id=account.id if account else None,
        source=identity.source,
        may_write=identity.may_write,
    )


def may_write(caller: Annotated[Caller, Depends(signed_in)]) -> Caller:
    """Let a request change the journal, if its sign-in allows changes."""

    if not caller.may_write:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This sign-in can read your journal but not change it.",
        )
    return caller


def may_erase(caller: Annotated[Caller, Depends(may_write)]) -> Caller:
    """Let a request erase the journal, only from the person's own app."""

    if caller.source is not ChangeSource.WATCH:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Only the watch app can erase your journal.",
        )
    return caller


__all__ = [
    "Caller",
    "JournalGate",
    "RequestLimit",
    "may_erase",
    "may_write",
    "signed_in",
    "too_many_requests",
]
