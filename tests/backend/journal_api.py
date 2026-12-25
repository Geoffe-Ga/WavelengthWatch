"""Ways for tests to use the signed-in journal over HTTP, as a device would."""

from __future__ import annotations

import json
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import UUID, uuid4

from fastapi.testclient import TestClient
from journal_sign_in import NOW, SignInService, bearer, goblin_pass, watch_token
from sqlmodel import Session

from backend import database
from backend.journal.settings import JournalSettings

TODAY = datetime.fromtimestamp(NOW, UTC)
WATCH = bearer(watch_token())
GOBLIN = bearer(goblin_pass())
SOMEONE_ELSE = bearer(watch_token("user_b"))
A, B, C = (str(UUID(int=number)) for number in (1, 2, 3))


def clear(running: TestClient, journal_settings: JournalSettings) -> None:
    with Session(database.engine) as session:
        for table in ("journal_own_strategy", "journal_change", "journal_account"):
            session.connection().exec_driver_sql(f"DELETE FROM {table}")
        session.commit()
    running.app.state.journal_gate = SignInService().gate(journal_settings)


def moment_ago(**ago: float) -> str:
    return (TODAY - timedelta(**ago)).isoformat()


def put(entry_id: str = A, feeling: int | None = 4, **more: Any) -> dict[str, Any]:
    return {
        "kind": "put",
        "change_id": str(uuid4()),
        "entry_id": entry_id,
        "created_at": moment_ago(hours=1),
        "curriculum_id": feeling,
        **more,
    }


def delete(entry_id: str = A, **more: Any) -> dict[str, Any]:
    return {
        "kind": "delete",
        "change_id": str(uuid4()),
        "entry_id": entry_id,
        **more,
    }


def sync(api: TestClient, *changes: Any, who: Any = WATCH, **more: Any) -> Any:
    body = {"changes": list(changes), **more}
    # Written out here because httpx can't send some of what a device might.
    headers = who | {"Content-Type": "application/json"}
    response = api.post(
        "/api/v2/journal/sync", content=json.dumps(body), headers=headers
    )
    assert response.status_code == 200, response.text
    return response.json()


def entries(api: TestClient, who: Any = WATCH, **query: Any) -> Any:
    response = api.get("/api/v2/journal/entries", params=query, headers=who)
    assert response.status_code == 200, response.text
    return response.json()


def feelings(api: TestClient, who: Any = WATCH, **query: Any) -> list[int | None]:
    return [entry["curriculum_id"] for entry in entries(api, who, **query)["entries"]]


def wait_until_someone_waits_for_a_lock() -> None:
    """Return once another connection is held up, however long that takes."""

    waiting = "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'"
    with database.engine.connect() as connection:
        for _ in range(3000):
            if connection.exec_driver_sql(waiting).scalar_one():
                return
            connection.exec_driver_sql("SELECT pg_sleep(0.01)")
            connection.commit()
    raise AssertionError("nobody waited for the lock")
