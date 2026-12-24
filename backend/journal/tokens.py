"""Check the two things that can prove who is asking for a journal.

The watch sends a Clerk access token. Wavelength Goblin sends a pass, signed
with a key that it shares with this server, for one person and one minute.

Every check raises ``Refused`` with a short reason. The reason is for the log
and holds nothing from the token. The person is only ever told to sign in.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import re
import time
import urllib.request
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from http.client import HTTPException
from threading import Lock
from typing import Any

import jwt

from .models import ChangeSource

logger = logging.getLogger(__name__)

LEEWAY_SECONDS = 5
LONGEST_TOKEN = 8192
LAST_MOMENT = 2**40

WATCH_TYPE = "at+jwt"
# The one algorithm each kind of key may be used with.
_ALGORITHMS = {"RSA": "RS256", "EC": "ES256"}

# A person's ID at Clerk. An organization's starts with "org_".
_PERSON = re.compile(r"user_[A-Za-z0-9]{1,64}")

GOBLIN_VERSION = "wavelength-pass-v1"
GOBLIN_AUDIENCE = "wavelength-journal"
GOBLIN_SECONDS = 60
GOBLIN_SCOPES = frozenset({"read", "write"})

KEYS_PATH = "/.well-known/jwks.json"
REFETCH_SECONDS = 30
KEYS_STAY_FRESH_SECONDS = 3600
FETCH_TIMEOUT_SECONDS = 5
LARGEST_KEY_SET = 256 * 1024


class Refused(Exception):
    """The token or pass proves nothing."""


class KeysUnavailable(Exception):
    """Clerk's keys can't be read, so no token can be judged either way."""


@dataclass(frozen=True)
class Identity:
    """Who is asking, from where, and whether they may change the journal."""

    subject: str
    source: ChangeSource
    may_write: bool


def fetch_key_set(issuer: str) -> bytes:
    """Read the keys that an issuer publishes, giving up on a slow answer."""

    give_up_at = time.monotonic() + FETCH_TIMEOUT_SECONDS
    raw = b""
    # Some firewalls turn away the name that Python gives itself.
    request = urllib.request.Request(  # nosec B310 - settings accept only https
        issuer + KEYS_PATH, headers={"User-Agent": "WavelengthWatch"}
    )
    with urllib.request.urlopen(  # nosec B310 - as above
        request, timeout=FETCH_TIMEOUT_SECONDS
    ) as response:
        while piece := response.read1():
            raw += piece
            if len(raw) > LARGEST_KEY_SET or time.monotonic() > give_up_at:
                raise ValueError("too long or too slow")
    return raw


class PublishedKeys:
    """The issuer's signing keys, kept in memory.

    A key that isn't known may be new, so the set is read again, but never more
    than once in 30 seconds: anyone can send a token that names a made-up key.
    The set is read outside the lock, so a slow answer holds up nobody whose key
    is known.
    """

    def __init__(self, fetch: Callable[[], bytes], ticks: Callable[[], float]) -> None:
        self._fetch = fetch
        self._ticks = ticks
        self._lock = Lock()
        self._keys: dict[str, jwt.PyJWK] = {}
        self._tried_at: float | None = None
        self._reading = False

    def find(self, key_id: str) -> jwt.PyJWK:
        """Return a key, refuse one that isn't published, or say it can't tell."""

        key = self._keys.get(key_id)
        just_read = self._claim_the_read(key) and self._read()
        key = self._keys.get(key_id)
        if key is not None:
            return key
        if just_read:
            raise Refused("unknown key")
        # The set at hand is older than this token, which may name a new key.
        raise KeysUnavailable

    def _claim_the_read(self, key: jwt.PyJWK | None) -> bool:
        """Say whether the set is due to be read, and that this caller does it."""

        with self._lock:
            now = self._ticks()
            wait = REFETCH_SECONDS if key is None else KEYS_STAY_FRESH_SECONDS
            recent = self._tried_at is not None and now - self._tried_at < wait
            if self._reading or recent:
                return False
            self._reading, self._tried_at = True, now
            return True

    def _read(self) -> bool:
        """Read the set, and return whether that worked."""

        try:
            keys = _signing_keys(self._fetch())
        except (OSError, ValueError, HTTPException, RecursionError):
            keys = {}
        finally:
            self._reading = False
        if not keys:
            # Keep the keys at hand: an outage at Clerk must not sign people out.
            logger.warning("could not read the sign-in service's keys")
            return False
        self._keys = keys
        return True


def _signing_keys(raw: bytes) -> dict[str, jwt.PyJWK]:
    """Return the usable keys of a key set by ID, ignoring any other kind."""

    document = json.loads(raw)
    if not isinstance(document, dict) or not isinstance(document.get("keys"), list):
        raise ValueError("not a key set")
    keys: dict[str, jwt.PyJWK] = {}
    for entry in document["keys"]:
        if not isinstance(entry, dict) or not isinstance(entry.get("kid"), str):
            continue
        algorithm = _ALGORITHMS.get(str(entry.get("kty")))
        if algorithm is None or entry.get("use", "sig") != "sig":
            continue
        try:
            keys[entry["kid"]] = jwt.PyJWK(entry, algorithm=algorithm)
        except jwt.PyJWTError:
            # One key this can't use must not hide the ones it can.
            continue
    return keys


class WatchTokens:
    """Checks a Clerk access token made for the watch app."""

    def __init__(
        self, issuer: str, client_ids: frozenset[str], keys: PublishedKeys
    ) -> None:
        self._issuer = issuer
        self._client_ids = client_ids
        self._keys = keys

    def check(self, token: str, now: float) -> Identity:
        claims = self._signed_claims(token)
        if claims.get("iss") != self._issuer:
            raise Refused("wrong issuer")
        _check_times(claims, now)
        client = claims.get("client_id")
        if not isinstance(client, str) or client not in self._client_ids:
            raise Refused("wrong client")
        if "act" in claims:
            raise Refused("someone acting as another person")
        # Sync is free for everyone who signs in, so nothing else is asked.
        return Identity(_subject(claims), ChangeSource.WATCH, may_write=True)

    def _signed_claims(self, token: str) -> dict[str, Any]:
        try:
            header = jwt.get_unverified_header(token)
        except jwt.PyJWTError as error:
            raise Refused("not a token") from error
        # A browser's session token has another type and must not work here.
        if str(header.get("typ")).lower() != WATCH_TYPE:
            raise Refused("wrong type")
        if header.get("alg") not in _ALGORITHMS.values():
            raise Refused("wrong algorithm")
        if not isinstance(header.get("kid"), str):
            raise Refused("no key named")
        key = self._keys.find(header["kid"])
        try:
            # Only the signature: the claims are checked by hand against one
            # clock, which the tests can set.
            return jwt.decode(
                token,
                key,
                algorithms=[key.algorithm_name],
                options={
                    "verify_signature": True,
                    "verify_exp": False,
                    "verify_nbf": False,
                    "verify_iat": False,
                    "verify_aud": False,
                    "verify_iss": False,
                    "verify_sub": False,
                    "verify_jti": False,
                },
            )
        except jwt.PyJWTError as error:
            raise Refused("bad signature") from error


class GoblinPasses:
    """Checks a pass from Wavelength Goblin's gateway.

    A pass is ``version.payload.signature``. The payload is JSON in URL-safe
    base64 without padding, and the signature is HMAC-SHA256 over everything
    before the last dot, written the same way.
    """

    def __init__(self, key: bytes) -> None:
        self._key = key

    @staticmethod
    def looks_like(token: str) -> bool:
        return token.startswith(GOBLIN_VERSION + ".")

    def check(self, token: str, now: float) -> Identity:
        claims = self._signed_claims(token)
        if claims.get("aud") != GOBLIN_AUDIENCE:
            raise Refused("wrong audience")
        issued, expires = _check_times(claims, now)
        if not 0 < expires - issued <= GOBLIN_SECONDS:
            raise Refused("lasts too long")
        scopes = claims.get("scopes")
        if not isinstance(scopes, list) or not all(
            isinstance(scope, str) for scope in scopes
        ):
            raise Refused("no scopes")
        granted = GOBLIN_SCOPES.intersection(scopes)
        if "read" not in granted:
            raise Refused("no scopes")
        return Identity(
            _subject(claims), ChangeSource.GOBLIN, may_write="write" in granted
        )

    def _signed_claims(self, token: str) -> dict[str, Any]:
        signed, _, signature = token.rpartition(".")
        digest = hmac.new(self._key, signed.encode(), hashlib.sha256).digest()
        expected = base64.urlsafe_b64encode(digest).rstrip(b"=")
        if not hmac.compare_digest(expected, signature.encode()):
            raise Refused("bad signature")
        payload = signed.removeprefix(GOBLIN_VERSION + ".")
        try:
            claims = json.loads(
                base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))
            )
        except ValueError as error:
            raise Refused("not a pass") from error
        if not isinstance(claims, dict):
            raise Refused("not a pass")
        return claims


def _subject(claims: Mapping[str, Any]) -> str:
    subject = claims.get("sub")
    if not isinstance(subject, str) or not _PERSON.fullmatch(subject):
        raise Refused("not a person")
    return subject


def _check_times(claims: Mapping[str, Any], now: float) -> tuple[float, float]:
    """Return when the token was made and ends, if now is between the two."""

    issued, expires = _moment(claims, "iat"), _moment(claims, "exp")
    starts = _moment(claims, "nbf") if "nbf" in claims else issued
    if max(issued, starts) > now + LEEWAY_SECONDS:
        raise Refused("not valid yet")
    if expires <= now - LEEWAY_SECONDS:
        raise Refused("expired")
    return issued, expires


def _moment(claims: Mapping[str, Any], name: str) -> float:
    value = claims.get(name)
    if isinstance(value, bool) or not isinstance(value, int | float):
        raise Refused("no times")
    # No real time comes near this, and comparing with NaN is never true.
    if not 0 <= value < LAST_MOMENT:
        raise Refused("no such time")
    return value


__all__ = [
    "GOBLIN_AUDIENCE",
    "GOBLIN_VERSION",
    "GoblinPasses",
    "Identity",
    "KeysUnavailable",
    "PublishedKeys",
    "Refused",
    "WatchTokens",
    "fetch_key_set",
]
