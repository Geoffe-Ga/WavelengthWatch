"""What the service answers when a request carries no sign-in."""

from __future__ import annotations

from uuid import uuid4

import pytest
from fastapi.testclient import TestClient

from backend.access import ALL_ROUTES_ENV, is_public
from backend.app import API_V1_PREFIX

ENTRY = {"created_at": "2026-01-02T03:04:05Z", "user_id": 42, "curriculum_id": 1}
JOURNAL = f"{API_V1_PREFIX}/journal"


@pytest.fixture()
def public(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> TestClient:
    """Return the client as the internet sees it: the open-routes switch is off."""

    monkeypatch.delenv(ALL_ROUTES_ENV)
    return client


def test_the_watch_still_loads_the_catalog(public: TestClient) -> None:
    assert public.get(f"{API_V1_PREFIX}/catalog").status_code == 200
    assert public.get("/health").status_code == 200


def test_the_watch_still_sends_an_entry_and_can_retry_it(public: TestClient) -> None:
    headers = {"X-Idempotency-Key": str(uuid4())}
    first = public.post(JOURNAL, json=ENTRY, headers=headers)
    again = public.post(JOURNAL, json=ENTRY, headers=headers)

    assert (first.status_code, again.status_code) == (201, 200)
    assert first.json()["id"] == again.json()["id"]


@pytest.mark.parametrize(
    ("method", "path"),
    [
        ("GET", "/journal"),
        ("GET", "/journal?user_id=42"),
        ("GET", "/journal/1"),
        ("PUT", "/journal/1"),
        ("DELETE", "/journal/1"),
        ("GET", "/analytics/overview?user_id=42"),
        ("GET", "/analytics/temporal?user_id=42"),
        ("POST", "/strategy"),
        ("PUT", "/curriculum/1"),
        ("DELETE", "/layer/1"),
    ],
)
def test_records_cannot_be_read_or_changed(
    public: TestClient, method: str, path: str
) -> None:
    response = public.request(method, f"{API_V1_PREFIX}{path}", json={})

    assert response.status_code == 403


def test_a_refused_delete_leaves_the_entry_in_place(
    public: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    entry_id = public.post(JOURNAL, json=ENTRY).json()["id"]
    public.delete(f"{JOURNAL}/{entry_id}")

    monkeypatch.setenv(ALL_ROUTES_ENV, "1")
    assert public.get(f"{JOURNAL}/{entry_id}").status_code == 200


@pytest.mark.parametrize("value", ["", "0", "true", "yes"])
def test_only_the_exact_switch_opens_every_route(
    public: TestClient, monkeypatch: pytest.MonkeyPatch, value: str
) -> None:
    monkeypatch.setenv(ALL_ROUTES_ENV, value)

    assert public.get(JOURNAL).status_code == 403


def test_the_public_routes_are_exactly_these(client: TestClient) -> None:
    """A route added later is closed unless someone also changes this list."""

    public = {
        (method.upper(), path.removeprefix(API_V1_PREFIX))
        for path, operations in client.get("/openapi.json").json()["paths"].items()
        for method in operations
        if path.startswith(API_V1_PREFIX)
        and is_public(method.upper(), path.removeprefix(API_V1_PREFIX))
    }
    reads = {"curriculum", "layer", "phase", "strategy"}
    assert public == (
        {("GET", "/catalog"), ("POST", "/journal")}
        | {("GET", f"/{name}") for name in reads}
        | {("GET", f"/{name}/{{{name}_id}}") for name in reads}
    )
