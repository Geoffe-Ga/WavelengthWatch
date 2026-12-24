"""Forget what deleted entries said, 30 days after they were deleted."""

from __future__ import annotations

import asyncio
import logging
from collections.abc import Awaitable, Callable
from datetime import UTC, datetime, timedelta

from sqlalchemy.engine import Engine
from sqlalchemy.exc import SQLAlchemyError
from sqlmodel import Session

from .store import accounts_to_clean, forget_deleted

logger = logging.getLogger(__name__)

KEPT_FOR = timedelta(days=30)
ONE_DAY_SECONDS = 24 * 60 * 60


def clean_up(engine: Engine, now: datetime) -> int:
    """Forget entries deleted more than 30 days ago. Return the rows removed."""

    removed, before = 0, now - KEPT_FOR
    with Session(engine) as session:
        for account_id in accounts_to_clean(session, before):
            removed += forget_deleted(session, account_id, before)
            # One journal at a time, so that nobody waits for anyone else's.
            session.commit()
    return removed


async def clean_up_daily(
    find_engine: Callable[[], Engine],
    clock: Callable[[], float],
    pause: Callable[[float], Awaitable[None]] = asyncio.sleep,
) -> None:
    """Clean up now and once a day from here on, until cancelled."""

    while True:
        now = datetime.fromtimestamp(clock(), UTC)
        try:
            await asyncio.to_thread(clean_up, find_engine(), now)
        except SQLAlchemyError:
            # The server is more use without this than stopped. Tomorrow's run
            # takes whatever this one left.
            logger.warning("could not clean up deleted journal entries")
        await pause(ONE_DAY_SECONDS)


__all__ = ["clean_up", "clean_up_daily"]
