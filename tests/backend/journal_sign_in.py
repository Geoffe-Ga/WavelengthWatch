"""Made-up sign-ins for tests: a stand-in for Clerk's keys, and the goblin's."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
from dataclasses import dataclass, field
from threading import Event
from typing import Any

import jwt
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from jwt.algorithms import ECAlgorithm, RSAAlgorithm

from backend.journal.auth import JournalGate
from backend.journal.settings import JournalSettings

ISSUER = "https://clerk.example.com"
WATCH_CLIENT = "watch-client"
SHARED_WITH_GOBLIN = "made-up-for-tests-" * 2
NOW = 1_800_000_000.0

EC_KEY = ec.generate_private_key(ec.SECP256R1())
RSA_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
SETTINGS = JournalSettings(
    issuer=ISSUER,
    watch_client_ids=frozenset({WATCH_CLIENT}),
    goblin_key=SHARED_WITH_GOBLIN.encode(),
)


def published(**keys: Any) -> bytes:
    """A key set holding the public half of each key, named by its ID."""

    entries = []
    for key_id, key in keys.items():
        kind = ECAlgorithm if isinstance(key, ec.EllipticCurvePrivateKey) else None
        entry = (kind or RSAAlgorithm).to_jwk(key.public_key(), as_dict=True)
        entries.append(entry | {"kid": key_id, "use": "sig"})
    return json.dumps({"keys": entries}).encode()


def watch_token(
    subject: str = "user_a",
    *,
    key: Any = EC_KEY,
    algorithm: str = "ES256",
    headers: dict[str, Any] | None = None,
    without: tuple[str, ...] = (),
    **claims: Any,
) -> str:
    """A token as Clerk would sign it for the watch, with any part changed."""

    payload = {
        "iss": ISSUER,
        "sub": subject,
        "client_id": WATCH_CLIENT,
        "iat": NOW,
        "nbf": NOW,
        "exp": NOW + 86_400,
        **claims,
    }
    for name in without:
        del payload[name]
    header = {"typ": "at+jwt", "kid": "ec", **(headers or {})}
    header = {name: value for name, value in header.items() if value is not None}
    return jwt.encode(payload, key, algorithm=algorithm, headers=header)


def goblin_pass(
    subject: str = "user_a",
    scopes: Any = ("read", "write"),
    *,
    key: str = SHARED_WITH_GOBLIN,
    version: str = "wavelength-pass-v1",
    whole: Any = None,
    **claims: Any,
) -> str:
    """A pass as the goblin's gateway makes it, with any part changed."""

    payload = {
        "aud": "wavelength-journal",
        "sub": subject,
        "scopes": list(scopes) if isinstance(scopes, tuple) else scopes,
        "iat": NOW,
        "exp": NOW + 60,
        **claims,
    }
    signed = f"{version}.{_text(json.dumps(whole or payload).encode())}"
    digest = hmac.new(key.encode(), signed.encode(), hashlib.sha256).digest()
    return f"{signed}.{_text(digest)}"


def _text(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


@dataclass
class SignInService:
    """Clerk's published keys and the time, both set by the test."""

    now: float = NOW
    keys: bytes | Exception = field(
        default_factory=lambda: published(ec=EC_KEY, rsa=RSA_KEY)
    )
    fetches: int = 0
    # Set both to hold an answer back until the test allows it.
    asked: Event | None = None
    may_answer: Event | None = None

    def fetch(self, issuer: str) -> bytes:
        assert issuer == ISSUER
        self.fetches += 1
        if self.asked is not None and self.may_answer is not None:
            self.asked.set()
            assert self.may_answer.wait(timeout=30)
        if isinstance(self.keys, Exception):
            raise self.keys
        return self.keys

    def time(self) -> float:
        return self.now

    def gate(self, settings: JournalSettings = SETTINGS) -> JournalGate:
        return JournalGate(
            settings, fetch_keys=self.fetch, clock=self.time, ticks=self.time
        )


def bearer(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}
