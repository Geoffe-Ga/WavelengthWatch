"""Tests for the signed-in journal's tables and what reads and adds to them."""

from __future__ import annotations

import traceback
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta, timezone
from pathlib import Path
from threading import Barrier
from uuid import UUID, uuid4

import pytest
from local_postgres import LocalPostgres, local_postgres, needs_postgres
from sqlalchemy import inspect
from sqlalchemy.engine import Engine
from sqlalchemy.exc import IntegrityError
from sqlmodel import Session, select

from backend import database
from backend.journal.models import (
    ChangeKind,
    ChangeSource,
    JournalAccount,
    JournalChange,
)
from backend.journal.settings import JOURNAL_ENV
from backend.journal.store import (
    Delete,
    Put,
    add_change,
    changes_after,
    create_journal_tables,
    current_entries,
    lock_account,
    open_account,
    stored_among,
)
from backend.models import InitiatedBy

NOW = datetime(2026, 12, 24, 8, 0, tzinfo=UTC)
ISSUER = "https://clerk.example.com"
NEW_TABLES = {"journal_account", "journal_change", "journal_own_strategy"}
ENTRY_A, ENTRY_B = uuid4(), uuid4()


@pytest.fixture(scope="module")
def server() -> Iterator[LocalPostgres]:
    with local_postgres() as running:
        yield running


@pytest.fixture
def postgres(
    server: LocalPostgres, monkeypatch: pytest.MonkeyPatch
) -> Iterator[Engine]:
    """An empty Postgres database, set as the app's own."""

    server.empty()
    monkeypatch.setenv("DATABASE_URL", server.engine_url)
    engine = database.configure_engine()
    yield engine
    engine.dispose()


@pytest.fixture(params=["sqlite", pytest.param("postgres", marks=needs_postgres)])
def session(request: pytest.FixtureRequest, tmp_path: Path) -> Iterator[Session]:
    """A journal on each kind of database the app runs on."""

    if request.param == "postgres":
        engine = request.getfixturevalue("postgres")
    else:
        engine = database.configure_engine(f"sqlite:///{tmp_path / 'journal.db'}")
    create_journal_tables(engine)
    with Session(engine) as open_session:
        yield open_session
    engine.dispose()


def _put(entry_id: UUID, feeling: int, at: datetime = NOW, **more: object) -> Put:
    details = {"source": ChangeSource.WATCH, "change_id": uuid4(), **more}
    return Put(entry_id=entry_id, curriculum_id=feeling, created_at=at, **details)


def _delete(entry_id: UUID) -> Delete:
    return Delete(uuid4(), entry_id, ChangeSource.WATCH)


def _add(session: Session, account: JournalAccount, *changes: Put | Delete) -> None:
    locked = lock_account(session, account.id)
    for change in changes:
        add_change(session, locked, change, NOW)
    session.commit()


def _feelings(session: Session, account: JournalAccount) -> list[int | None]:
    return [entry.curriculum_id for entry in current_entries(session, account.id)]


def _tables(engine: Engine) -> set[str]:
    return set(inspect(engine).get_table_names())


# Creating the tables


@needs_postgres
@pytest.mark.parametrize("value", [None, "", "0", "true"])
def test_nothing_new_is_created_while_the_journal_is_off(
    postgres: Engine, monkeypatch: pytest.MonkeyPatch, value: str | None
) -> None:
    monkeypatch.delenv(JOURNAL_ENV, raising=False)
    if value is not None:
        monkeypatch.setenv(JOURNAL_ENV, value)

    database.create_db_and_tables()

    assert "journal" in _tables(postgres)
    assert not NEW_TABLES & _tables(postgres)


@needs_postgres
def test_the_tables_are_created_once_and_kept(
    postgres: Engine, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv(JOURNAL_ENV, "1")
    database.create_db_and_tables()
    assert _tables(postgres) >= NEW_TABLES
    with Session(postgres) as session:
        account = open_account(session, ISSUER, "user_a", NOW)
        _add(session, account, _put(ENTRY_A, 4))

    database.create_db_and_tables()

    with Session(postgres) as session:
        account = open_account(session, ISSUER, "user_a", NOW)
        assert _feelings(session, account) == [4]


# Accounts


def test_the_same_sign_in_always_opens_the_same_account(session: Session) -> None:
    first = open_account(session, ISSUER, "user_a", NOW)
    again = open_account(session, ISSUER, "user_a", NOW + timedelta(days=1))

    assert again.id == first.id
    assert again.created_at == NOW


def test_another_person_or_issuer_is_another_account(session: Session) -> None:
    accounts = {
        open_account(session, issuer, subject, NOW).id
        for issuer in (ISSUER, "https://other.example.com")
        for subject in ("user_a", "user_b")
    }

    assert len(accounts) == 4


# Changes


def test_every_change_is_kept_in_order_and_the_last_one_shows(
    session: Session,
) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    changes = [_put(ENTRY_A, 4), _put(ENTRY_A, 9), _put(ENTRY_B, 5)]
    _add(session, account, *changes)

    stored = changes_after(session, account.id, seq=0, limit=10)

    assert [row.seq for row in stored] == [1, 2, 3]
    assert [row.change_id for row in stored] == [c.change_id for c in changes]
    assert [row.curriculum_id for row in stored] == [4, 9, 5]
    assert sorted(_feelings(session, account)) == [5, 9]


def test_a_deleted_entry_is_gone_even_when_a_correction_comes_after(
    session: Session,
) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)

    _add(session, account, _put(ENTRY_A, 4), _put(ENTRY_B, 5), _delete(ENTRY_A))
    assert _feelings(session, account) == [5]

    _add(session, account, _put(ENTRY_A, 9))
    assert _feelings(session, account) == [5]
    assert len(changes_after(session, account.id, seq=0, limit=10)) == 4


def test_a_stored_change_is_found_by_its_id_in_its_own_account(
    session: Session,
) -> None:
    mine = open_account(session, ISSUER, "user_a", NOW)
    theirs = open_account(session, ISSUER, "user_b", NOW)
    change = _put(ENTRY_A, 4)
    _add(session, mine, change)
    ids = [change.change_id, uuid4()]

    assert stored_among(session, mine.id, ids) == {change.change_id: ENTRY_A}
    assert stored_among(session, theirs.id, ids) == {}


def test_each_account_counts_from_one_and_sees_only_its_own(session: Session) -> None:
    mine = open_account(session, ISSUER, "user_a", NOW)
    theirs = open_account(session, ISSUER, "user_b", NOW)
    change = _put(ENTRY_A, 4)
    _add(session, mine, change)
    # The same IDs in another account are another entry.
    _add(session, theirs, _put(ENTRY_A, 7, change_id=change.change_id))
    _add(session, theirs, _put(ENTRY_B, 8), _put(ENTRY_B, 9))

    assert _feelings(session, mine) == [4]
    assert sorted(_feelings(session, theirs)) == [7, 9]
    for account, feelings in ((mine, [4]), (theirs, [7, 8, 9])):
        rows = changes_after(session, account.id, seq=0, limit=10)
        assert [row.curriculum_id for row in rows] == feelings
        assert [row.seq for row in rows] == list(range(1, len(feelings) + 1))


def test_changes_come_in_pages_after_a_cursor(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    _add(session, account, *(_put(uuid4(), feeling) for feeling in range(1, 6)))

    page = changes_after(session, account.id, seq=2, limit=2)

    assert [row.seq for row in page] == [3, 4]


def test_a_number_is_never_given_out_twice(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    _add(session, account, _put(ENTRY_A, 4), _delete(ENTRY_A))
    for row in changes_after(session, account.id, seq=0, limit=10):
        session.delete(row)
    session.commit()

    _add(session, account, _put(ENTRY_B, 5))

    assert [row.seq for row in changes_after(session, account.id, 0, 10)] == [3]


def test_entries_read_newest_check_in_first(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    _add(
        session,
        account,
        _put(uuid4(), 1, NOW - timedelta(days=2)),
        _put(uuid4(), 2, NOW),
        _put(uuid4(), 3, NOW - timedelta(days=1)),
    )

    assert _feelings(session, account) == [2, 3, 1]


def test_a_put_keeps_everything_it_was_given(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    pacific = timezone(timedelta(hours=-8))
    own_strategy = uuid4()
    _add(
        session,
        account,
        _put(
            ENTRY_A,
            4,
            datetime(2026, 12, 23, 23, 30, 15, 123456, tzinfo=pacific),
            source=ChangeSource.GOBLIN,
            initiated_by=InitiatedBy.SCHEDULED,
            utc_offset_minutes=-480,
            secondary_curriculum_id=6,
            strategy_id=17,
            own_strategy_id=own_strategy,
        ),
    )
    session.expire_all()

    [entry] = current_entries(session, account.id)

    assert entry.created_at == datetime(2026, 12, 24, 7, 30, 15, 123456, tzinfo=UTC)
    assert entry.created_at.tzinfo is UTC
    assert entry.utc_offset_minutes == -480
    assert entry.kind is ChangeKind.PUT
    assert entry.source is ChangeSource.GOBLIN
    assert (entry.curriculum_id, entry.secondary_curriculum_id) == (4, 6)
    assert (entry.strategy_id, entry.own_strategy_id) == (17, own_strategy)
    assert entry.initiated_by is InitiatedBy.SCHEDULED
    assert entry.received_at == NOW


def test_a_moment_without_a_zone_is_refused(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    with pytest.raises(Exception, match="a moment needs a time zone"):
        _add(session, account, _put(ENTRY_A, 4, datetime(2026, 12, 24)))


def test_the_database_itself_refuses_a_repeated_change(session: Session) -> None:
    account = open_account(session, ISSUER, "user_a", NOW)
    _add(session, account, _put(ENTRY_A, 4))
    [stored] = changes_after(session, account.id, seq=0, limit=1)
    copy = stored.model_dump() | {"seq": 2}
    session.add(JournalChange(**copy))

    with pytest.raises(IntegrityError):
        session.flush()


def test_a_failed_write_never_quotes_the_row(session: Session) -> None:
    account_id = open_account(session, ISSUER, "user_a", NOW).id
    session.add(
        JournalChange(
            account_id=account_id,
            seq=1,
            change_id=uuid4(),
            entry_id=ENTRY_A,
            kind=ChangeKind.PUT,
            secondary_curriculum_id=987654,
            source=ChangeSource.WATCH,
            received_at=NOW,
        )
    )

    with pytest.raises(IntegrityError) as raised:
        session.flush()

    assert "ck_journal_change_put_has_a_moment" in str(raised.value)
    printed = "".join(traceback.format_exception(raised.value))
    assert "987654" not in printed
    assert str(account_id) not in printed


# Two writers at once


def _all_at_once(engine: Engine, writers: int, work) -> list:
    """Run ``work`` in several sessions that all start together."""

    together = Barrier(writers)

    def run(number: int):
        with Session(engine) as session:
            together.wait(timeout=30)
            result = work(session, number)
            session.commit()
            return result

    with ThreadPoolExecutor(writers) as pool:
        return list(pool.map(run, range(writers)))


@needs_postgres
def test_writers_at_the_same_moment_never_share_a_number(postgres: Engine) -> None:
    create_journal_tables(postgres)
    with Session(postgres) as session:
        account_id = open_account(session, ISSUER, "user_a", NOW).id
        session.commit()

    def write(session: Session, number: int) -> None:
        for _ in range(5):
            locked = lock_account(session, account_id)
            add_change(session, locked, _put(uuid4(), number + 1), NOW)
            session.commit()

    _all_at_once(postgres, 4, write)

    with Session(postgres) as session:
        rows = changes_after(session, account_id, seq=0, limit=100)
        assert [row.seq for row in rows] == list(range(1, 21))


@needs_postgres
def test_a_writer_waits_for_the_one_before_it(postgres: Engine) -> None:
    """The lock is real: a second writer can't look until the first is done."""

    create_journal_tables(postgres)
    with Session(postgres) as first, Session(postgres) as second:
        account_id = open_account(first, ISSUER, "user_a", NOW).id
        first.commit()
        add_change(first, lock_account(first, account_id), _put(ENTRY_A, 4), NOW)
        first.flush()

        second.connection().exec_driver_sql("SET LOCAL lock_timeout = '50ms'")
        with pytest.raises(Exception, match="lock timeout"):
            lock_account(second, account_id)
        second.rollback()

        first.commit()
        assert lock_account(second, account_id).last_seq == 1


@needs_postgres
def test_the_lock_reads_what_the_last_writer_left(postgres: Engine) -> None:
    create_journal_tables(postgres)
    with Session(postgres) as slow, Session(postgres) as quick:
        account_id = open_account(slow, ISSUER, "user_a", NOW).id
        slow.commit()
        held = open_account(slow, ISSUER, "user_a", NOW)
        assert held.last_seq == 0
        add_change(quick, lock_account(quick, account_id), _put(ENTRY_A, 4), NOW)
        quick.commit()

        add_change(slow, lock_account(slow, account_id), _put(ENTRY_B, 5), NOW)
        slow.commit()

        rows = changes_after(quick, account_id, seq=0, limit=10)
        assert [row.seq for row in rows] == [1, 2]


@needs_postgres
def test_first_requests_at_the_same_moment_make_one_account(postgres: Engine) -> None:
    create_journal_tables(postgres)

    ids = _all_at_once(
        postgres, 4, lambda session, _: open_account(session, ISSUER, "user_a", NOW).id
    )

    assert len(set(ids)) == 1
    with Session(postgres) as session:
        assert len(session.exec(select(JournalAccount)).all()) == 1
