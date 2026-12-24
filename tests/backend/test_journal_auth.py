"""Tests for who may open a signed-in journal, and what they may do to it."""

from __future__ import annotations

import base64
import json
import logging
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from http.client import BadStatusLine, IncompleteRead
from io import BytesIO
from pathlib import Path
from threading import Event
from typing import Annotated, Any
from urllib.error import URLError
from urllib.request import Request

import jwt
import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient
from journal_sign_in import (
    EC_KEY,
    ISSUER,
    NOW,
    RSA_KEY,
    SETTINGS,
    SHARED_WITH_GOBLIN,
    SignInService,
    bearer,
    goblin_pass,
    published,
    watch_token,
)
from sqlmodel import Session, select

from backend import database
from backend.app import create_application
from backend.journal.auth import Caller, RequestLimit, may_write, signed_in
from backend.journal.models import ChangeSource, JournalAccount
from backend.journal.settings import load_journal_settings
from backend.journal.store import create_journal_tables
from backend.journal.tokens import (
    GoblinPasses,
    Identity,
    KeysUnavailable,
    Refused,
    fetch_key_set,
)

STRANGER = ec.generate_private_key(ec.SECP256R1())


@pytest.fixture
def clerk() -> SignInService:
    return SignInService()


@pytest.fixture
def api(clerk: SignInService, tmp_path) -> Iterator[TestClient]:
    """An app with one route to read a journal and one to change it."""

    engine = database.configure_engine(f"sqlite:///{tmp_path / 'journal.db'}")
    create_journal_tables(engine)
    app = FastAPI()
    app.state.journal_gate = clerk.gate()

    @app.get("/journal")
    def read(caller: Annotated[Caller, Depends(signed_in)]) -> dict[str, str]:
        return {"subject": caller.subject, "source": caller.source}

    @app.post("/journal")
    def write(caller: Annotated[Caller, Depends(may_write)]) -> dict[str, str]:
        return {"subject": caller.subject, "source": caller.source}

    yield TestClient(app)
    engine.dispose()


def _accounts() -> list[JournalAccount]:
    with Session(database.engine) as session:
        return list(session.exec(select(JournalAccount)).all())


# What is let in


@pytest.mark.parametrize(
    "token",
    [
        watch_token(),
        watch_token(key=RSA_KEY, algorithm="RS256", headers={"kid": "rsa"}),
        watch_token(without=("nbf",)),
        # Clocks differ a little.
        watch_token(iat=NOW + 5, nbf=NOW + 5),
        watch_token(exp=NOW - 4),
    ],
)
def test_the_watch_may_read_and_write(clerk: SignInService, token: str) -> None:
    identity = clerk.gate().identify(f"Bearer {token}")

    assert identity.subject == "user_a"
    assert identity.source is ChangeSource.WATCH
    assert identity.may_write


@pytest.mark.parametrize(
    ("scopes", "writes"),
    [(("read",), False), (("read", "write"), True), (("read", "other"), False)],
)
def test_the_goblin_may_do_what_its_pass_says(
    clerk: SignInService, scopes: tuple[str, ...], writes: bool
) -> None:
    identity = clerk.gate().identify(f"Bearer {goblin_pass(scopes=scopes)}")

    assert identity.subject == "user_a"
    assert identity.source is ChangeSource.GOBLIN
    assert identity.may_write is writes
    assert clerk.fetches == 0


# What is not


def _signed_with_the_public_key() -> str:
    """The classic trick: the published key used as if it were a shared secret."""

    public = EC_KEY.public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo
    )
    forged = goblin_pass(key=public.decode())
    header = {"typ": "at+jwt", "kid": "ec", "alg": "HS256"}
    first = base64.urlsafe_b64encode(json.dumps(header).encode()).rstrip(b"=")
    return ".".join([first.decode(), *forged.split(".")[1:]])


BAD_TOKENS = {
    "nothing": "",
    "words": "let me in",
    "three parts": "a.b.c",
    "signed by a stranger": watch_token(key=STRANGER),
    "a key nobody published": watch_token(headers={"kid": "other"}),
    "no key named": watch_token(headers={"kid": None}),
    "another key's name": watch_token(headers={"kid": "rsa"}),
    "a browser's session token": watch_token(headers={"typ": "JWT"}),
    "no signature": jwt.encode({"sub": "user_a"}, None, algorithm="none"),
    "the public key as a secret": _signed_with_the_public_key(),
    "another issuer": watch_token(iss="https://clerk.example.com.evil.example"),
    "issuer with a slash": watch_token(iss=ISSUER + "/"),
    "another app": watch_token(client_id="another-client"),
    "no app": watch_token(without=("client_id",)),
    "expired": watch_token(exp=NOW - 5),
    "no end": watch_token(without=("exp",)),
    "no beginning": watch_token(without=("iat",)),
    "from the future": watch_token(iat=NOW + 6),
    "not yet": watch_token(nbf=NOW + 6),
    "times in words": watch_token(iat="now"),
    "never ends": watch_token(exp=float("inf")),
    "ends beyond counting": watch_token(exp=10**400),
    "ends at no number": watch_token(exp=float("nan")),
    "ends at true": watch_token(exp=True),
    "several apps": watch_token(client_id=["watch-client"]),
    "a person with odd letters": goblin_pass("user_\ud800"),
    "a list": goblin_pass(whole=["user_a"]),
    "an organization": watch_token("org_a"),
    "no person": watch_token(without=("sub",)),
    "acting as someone": watch_token(act={"sub": "user_admin"}),
    "too long": watch_token(padding="x" * 8192),
    "pass with another key": goblin_pass(key="x" * 40),
    "pass for another service": goblin_pass(aud="mood-journal"),
    "pass of another version": goblin_pass(version="wavelength-pass-v2"),
    "pass that lasts too long": goblin_pass(exp=NOW + 61),
    "pass that ends first": goblin_pass(exp=NOW - 1),
    "pass that is over": goblin_pass(iat=NOW - 60, exp=NOW - 5),
    "pass from the future": goblin_pass(iat=NOW + 6, exp=NOW + 60),
    "pass for nobody": goblin_pass(sub=None),
    "pass with no scopes": goblin_pass(scopes=()),
    "pass that may only write": goblin_pass(scopes=("write",)),
    "pass with a scope in words": goblin_pass(scopes="read write"),
    "pass with nothing in it": "wavelength-pass-v1..",
    "pass cut short": goblin_pass()[:-1],
}


def test_the_goblins_own_example_is_accepted() -> None:
    """The goblin's tests make this same pass, byte for byte."""

    fixture = Path(__file__).parents[1] / "fixtures" / "goblin-pass.json"
    example = json.loads(fixture.read_text("utf-8"))
    passes = GoblinPasses(example["key"].encode())

    identity = passes.check(example["pass"], example["issued_at"])

    assert identity == Identity(example["person"], ChangeSource.GOBLIN, may_write=False)
    with pytest.raises(Refused):
        passes.check(example["pass"], example["expires_at"] + 5)


@pytest.mark.parametrize("token", BAD_TOKENS.values(), ids=BAD_TOKENS.keys())
def test_everything_else_gets_the_same_refusal(
    api: TestClient, token: str, caplog: pytest.LogCaptureFixture
) -> None:
    with caplog.at_level(logging.INFO):
        response = api.get("/journal", headers=bearer(token))

    assert response.status_code == 401
    assert response.json() == {"detail": "Sign in to open your journal."}
    assert response.headers["WWW-Authenticate"] == "Bearer"
    assert _accounts() == []
    assert "user_a" not in caplog.text
    assert not token or token not in caplog.text


@pytest.mark.parametrize(
    "headers",
    [{}, {"Authorization": watch_token()}, {"Authorization": f"Basic {watch_token()}"}],
)
def test_a_request_without_a_bearer_token_is_refused(
    api: TestClient, headers: dict[str, str]
) -> None:
    response = api.get("/journal", headers=headers)

    assert response.status_code == 401
    assert response.json() == {"detail": "Sign in to open your journal."}


def test_a_changed_payload_is_refused(clerk: SignInService) -> None:
    version, _, signature = goblin_pass("user_a").split(".")
    _, payload, _ = goblin_pass("user_b").split(".")

    with pytest.raises(Refused, match="bad signature"):
        clerk.gate().identify(f"Bearer {version}.{payload}.{signature}")


# Scopes over HTTP


def test_a_request_is_for_the_person_who_signed_in(api: TestClient) -> None:
    watch = api.post("/journal", headers=bearer(watch_token())).json()
    goblin = api.get("/journal", headers=bearer(goblin_pass())).json()
    other = api.get("/journal", headers=bearer(watch_token("user_b"))).json()

    assert watch == {"subject": "user_a", "source": "watch"}
    assert goblin == {"subject": "user_a", "source": "goblin"}
    assert other == {"subject": "user_b", "source": "watch"}


def test_signing_in_alone_keeps_nothing_about_anyone(api: TestClient) -> None:
    api.post("/journal", headers=bearer(watch_token()))

    assert _accounts() == []


def test_a_pass_to_read_cannot_write(api: TestClient) -> None:
    headers = bearer(goblin_pass(scopes=("read",)))

    assert api.get("/journal", headers=headers).status_code == 200
    refused = api.post("/journal", headers=headers)
    assert refused.status_code == 403
    assert "not change it" in refused.json()["detail"]


# Clerk's keys


def test_keys_are_read_once_and_kept(clerk: SignInService) -> None:
    gate = clerk.gate()
    for _ in range(3):
        gate.identify(f"Bearer {watch_token()}")

    assert clerk.fetches == 1


def test_the_keys_come_from_the_issuers_own_address(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    asked = []

    def urlopen(request: Request, timeout: float) -> BytesIO:
        asked.append((request.full_url, request.get_header("User-agent"), timeout))
        return BytesIO(b"x" * size)

    monkeypatch.setattr("urllib.request.urlopen", urlopen)

    size = 200_000
    assert fetch_key_set(ISSUER) == b"x" * size
    address = ISSUER + "/.well-known/jwks.json"
    assert asked == [(address, "WavelengthWatch", 5)]
    size = 300_000
    with pytest.raises(ValueError, match="too long"):
        fetch_key_set(ISSUER)


def test_a_new_key_is_found_and_made_up_ones_cause_few_reads(
    clerk: SignInService,
) -> None:
    gate = clerk.gate()
    gate.identify(f"Bearer {watch_token()}")
    clerk.keys = published(ec=EC_KEY, new=STRANGER)
    new = watch_token(key=STRANGER, headers={"kid": "new"})

    clerk.now += 29
    for _ in range(3):
        # Not a refusal: the keys at hand are older than this token.
        with pytest.raises(KeysUnavailable):
            gate.identify(f"Bearer {new}")
    assert clerk.fetches == 1

    clerk.now += 1
    assert gate.identify(f"Bearer {new}").subject == "user_a"
    assert clerk.fetches == 2


def test_a_withdrawn_key_stops_working_within_an_hour(clerk: SignInService) -> None:
    gate = clerk.gate()
    gate.identify(f"Bearer {watch_token()}")
    clerk.keys = published(rsa=RSA_KEY)

    clerk.now += 3600
    with pytest.raises(Refused, match="unknown key"):
        gate.identify(f"Bearer {watch_token()}")


@pytest.mark.parametrize(
    "broken",
    [
        URLError("down"),
        BadStatusLine("?"),
        IncompleteRead(b""),
        b"<html>",
        b"[" * 100_000,
        b"[]",
        b'{"keys": 1}',
        b'{"keys": []}',
    ],
    ids=range(8),
)
def test_an_outage_at_clerk_signs_nobody_out(clerk: SignInService, broken: Any) -> None:
    gate = clerk.gate()
    gate.identify(f"Bearer {watch_token()}")
    clerk.keys = broken

    clerk.now += 3600
    assert gate.identify(f"Bearer {watch_token()}").subject == "user_a"
    # A key it hasn't seen may be new, and nothing says otherwise.
    clerk.now += 30
    with pytest.raises(KeysUnavailable):
        gate.identify(f"Bearer {watch_token(headers={'kid': 'new'})}")
    assert clerk.fetches == 3


def test_a_slow_answer_from_clerk_holds_up_only_who_asked(
    clerk: SignInService,
) -> None:
    gate = clerk.gate()
    gate.identify(f"Bearer {watch_token()}")
    clerk.now += 30
    clerk.asked, clerk.may_answer = Event(), Event()
    made_up = watch_token(headers={"kid": "made-up"})

    with ThreadPoolExecutor(1) as pool:
        waiting = pool.submit(gate.identify, f"Bearer {made_up}")
        try:
            assert clerk.asked.wait(timeout=30)
            assert gate.identify(f"Bearer {watch_token()}").subject == "user_a"
            with pytest.raises(KeysUnavailable):
                gate.identify(f"Bearer {made_up}")
        finally:
            clerk.may_answer.set()
        with pytest.raises(Refused, match="unknown key"):
            waiting.result(timeout=30)
    assert clerk.fetches == 2


def test_with_no_keys_at_all_the_answer_is_try_again(
    clerk: SignInService, api: TestClient
) -> None:
    clerk.keys = URLError("down")

    response = api.get("/journal", headers=bearer(watch_token()))

    assert response.status_code == 503
    assert response.headers["Retry-After"] == "30"
    with pytest.raises(KeysUnavailable):
        clerk.gate().identify(f"Bearer {watch_token()}")


def test_one_unusable_key_does_not_hide_the_others(clerk: SignInService) -> None:
    keys = json.loads(published(ec=EC_KEY))["keys"]
    odd = [{"kid": "x", "kty": "EC"}, {"kid": "y", "kty": "oct"}, "z", {"kty": "RSA"}]
    odd.append(keys[0] | {"kid": "for-secrets", "use": "enc"})
    clerk.keys = json.dumps({"keys": [*odd, *keys]}).encode()

    assert clerk.gate().identify(f"Bearer {watch_token()}").subject == "user_a"
    with pytest.raises(Refused, match="unknown key"):
        clerk.gate().identify(f"Bearer {watch_token(headers={'kid': 'for-secrets'})}")


# How often


def test_an_account_gets_so_many_requests_a_minute() -> None:
    limit = RequestLimit(per_minute=2)

    assert [limit.seconds_to_wait("a", NOW) for _ in range(3)] == [0, 0, 60]
    assert limit.seconds_to_wait("b", NOW) == 0
    assert limit.seconds_to_wait("a", NOW + 59.5) == 1
    assert [limit.seconds_to_wait("a", NOW + 60) for _ in range(3)] == [0, 0, 60]


def test_too_many_requests_are_told_when_to_come_back(
    api: TestClient, clerk: SignInService
) -> None:
    api.app.state.journal_gate = clerk.gate(replace(SETTINGS, requests_per_minute=1))
    assert api.get("/journal", headers=bearer(watch_token())).status_code == 200
    clerk.now += 15

    # The watch and the goblin share one allowance.
    response = api.get("/journal", headers=bearer(goblin_pass()))

    assert response.status_code == 429
    assert response.headers["Retry-After"] == "45"


# Starting the server


@pytest.fixture
def settings(monkeypatch: pytest.MonkeyPatch) -> dict[str, str]:
    values = {
        "WAVELENGTH_JOURNAL": "1",
        "CLERK_ISSUER": ISSUER,
        "WAVELENGTH_WATCH_CLIENT_IDS": "one, two",
        "WAVELENGTH_GOBLIN_KEY": SHARED_WITH_GOBLIN,
    }
    for name, value in values.items():
        monkeypatch.setenv(name, value)
    monkeypatch.delenv("WAVELENGTH_JOURNAL_REQUESTS_PER_MINUTE", raising=False)
    return values


def test_the_server_starts_with_every_setting(settings: dict[str, str]) -> None:
    app = create_application()
    loaded = load_journal_settings()

    assert app.state.journal_gate.issuer == ISSUER
    assert loaded.watch_client_ids == {"one", "two"}
    assert loaded.requests_per_minute == 60
    assert SHARED_WITH_GOBLIN not in repr(loaded)


@pytest.mark.parametrize(
    ("name", "value"),
    [
        ("CLERK_ISSUER", None),
        ("CLERK_ISSUER", "http://clerk.example.com"),
        ("CLERK_ISSUER", ISSUER + "/"),
        ("WAVELENGTH_WATCH_CLIENT_IDS", None),
        ("WAVELENGTH_WATCH_CLIENT_IDS", " , "),
        ("WAVELENGTH_GOBLIN_KEY", None),
        ("WAVELENGTH_GOBLIN_KEY", "tooshort" * 3 + "sevench"),
        ("WAVELENGTH_JOURNAL_REQUESTS_PER_MINUTE", "0"),
        ("WAVELENGTH_JOURNAL_REQUESTS_PER_MINUTE", "many"),
    ],
)
def test_the_server_refuses_to_start_without_one(
    settings: dict[str, str],
    monkeypatch: pytest.MonkeyPatch,
    name: str,
    value: str | None,
) -> None:
    monkeypatch.delenv(name, raising=False)
    if value is not None:
        monkeypatch.setenv(name, value)

    with pytest.raises(RuntimeError, match=name) as raised:
        create_application()

    if value:
        assert value not in str(raised.value)


def test_none_of_it_is_needed_while_the_journal_is_off(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("WAVELENGTH_JOURNAL", raising=False)
    monkeypatch.delenv("CLERK_ISSUER", raising=False)

    assert not hasattr(create_application().state, "journal_gate")
