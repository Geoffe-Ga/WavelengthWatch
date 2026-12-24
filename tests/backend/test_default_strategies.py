"""Tests for the default self-care strategies and how they change over time."""

from __future__ import annotations

import csv
from collections import Counter
from collections.abc import Iterable
from pathlib import Path

import pytest
from sqlalchemy import text
from sqlmodel import Session, select

from backend import database
from backend.models import Strategy
from backend.tools.seed_data import DATA_DIR, seed_database

SOURCE_CSV = DATA_DIR.parents[1] / "data" / "a-w-strategies.csv"

# Left the default set because they only make sense with insider knowledge, or
# aren't something the app should suggest to a stranger.
INSIDER_STRATEGIES = {
    "Anti-Anxiety Meds",
    "Baby Waterfall Conventions",
    "Clairaudient Practice",
    "Clairsentient Practice with Loved Ones",
    "Dad Time",
    "Divination",
    "Dog Walkin Shamanism",
    "Husband Time",
    "I Belong Here Ritual",
    "Kirtan",
    "Kombucha",
    "Magick",
    "Meditation Retreats",
    "Pranayama (Wim Hof)",
    "Samatha Vipassana",
    "Setting an Altar",
    "Spending Time in Crowded Places",
}

# A pre-``retired`` strategy table, as a deployed database has it.
LEGACY_STRATEGY_TABLE = """
CREATE TABLE strategy (
    id INTEGER PRIMARY KEY,
    strategy VARCHAR NOT NULL,
    layer_id INTEGER NOT NULL REFERENCES layer (id),
    color_layer_id INTEGER NOT NULL REFERENCES layer (id),
    phase_id INTEGER NOT NULL REFERENCES phase (id)
)
"""

MIN_STRATEGIES_PER_PHASE = 20


def _rows(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8-sig") as csv_file:
        return list(csv.DictReader(csv_file))


def _names(items: Iterable[dict[str, object]]) -> set[object]:
    return {item["strategy"] for item in items}


def _offered(payload: dict) -> list[dict]:
    return [
        strategy
        for layer in payload["layers"]
        for phase in layer["phases"]
        for strategy in phase["strategies"]
    ]


def test_catalog_offers_no_insider_strategy(client) -> None:
    payload = client.get("/api/v1/catalog").json()

    assert _names(_offered(payload)).isdisjoint(INSIDER_STRATEGIES)
    assert _names(payload["retired_strategies"]) == INSIDER_STRATEGIES


def test_retired_strategy_keeps_what_a_past_entry_needs(client) -> None:
    payload = client.get("/api/v1/catalog").json()

    ritual = next(item for item in payload["retired_strategies"] if item["id"] == 41)
    assert ritual == {
        "id": 41,
        "strategy": "I Belong Here Ritual",
        "color": "Blue",
        "phase_id": 3,
    }


def test_entry_that_used_a_retired_strategy_still_reads_back(client) -> None:
    created = client.post(
        "/api/v1/journal",
        json={"user_id": 7, "curriculum_id": 1, "strategy_id": 41},
    )

    assert created.status_code == 201
    assert created.json()["strategy"]["strategy"] == "I Belong Here Ritual"


def test_every_phase_has_a_full_set_of_defaults() -> None:
    rows = [row for row in _rows(DATA_DIR / "strategy.csv") if row["retired"] == "0"]
    per_phase = Counter(row["phase_id"] for row in rows)

    assert len(per_phase) == 6
    assert min(per_phase.values()) >= MIN_STRATEGIES_PER_PHASE


def test_default_names_are_unique_within_a_phase() -> None:
    rows = [row for row in _rows(DATA_DIR / "strategy.csv") if row["retired"] == "0"]
    names = Counter((row["phase_id"], row["strategy"].lower()) for row in rows)

    assert [name for name, count in names.items() if count > 1] == []


def test_source_and_seed_csvs_list_the_same_defaults() -> None:
    colors = {row["id"]: row["color"] for row in _rows(DATA_DIR / "layer.csv")}
    phases = {row["id"]: row["name"] for row in _rows(DATA_DIR / "phase.csv")}
    seeded = {
        (row["strategy"], colors[row["color_layer_id"]], phases[row["phase_id"]])
        for row in _rows(DATA_DIR / "strategy.csv")
        if row["retired"] == "0"
    }
    source = {
        (row["strategy"], row["stage"], row["phase"]) for row in _rows(SOURCE_CSV)
    }

    assert source == seeded


def test_seeding_updates_a_database_that_already_has_strategies(client) -> None:
    with Session(database.engine) as session:
        stale = session.get(Strategy, 41)
        renamed = session.get(Strategy, 45)
        added = session.get(Strategy, 163)
        assert stale is not None and renamed is not None and added is not None
        stale.retired = False
        renamed.strategy = "Pranayama (Box Breathing)"
        session.delete(added)
        session.commit()

        seed_database(session)

    with Session(database.engine) as session:
        retired = session.get(Strategy, 41)
        assert retired is not None and retired.retired is True
        breathing = session.get(Strategy, 45)
        assert breathing is not None and breathing.strategy == "Box Breathing"
        stargazing = session.get(Strategy, 163)
        assert stargazing is not None and stargazing.strategy == "Stargazing"


def test_seeding_leaves_strategies_the_csv_does_not_list(client) -> None:
    created = client.post(
        "/api/v1/strategy",
        json={
            "strategy": "Extra",
            "layer_id": 0,
            "color_layer_id": 1,
            "phase_id": 1,
        },
    )

    with Session(database.engine) as session:
        seed_database(session)

    extra = client.get(f"/api/v1/strategy/{created.json()['id']}")
    assert extra.json()["strategy"] == "Extra"


@pytest.fixture()
def legacy_engine(tmp_path: Path):
    """An engine whose strategy table predates the ``retired`` column."""

    engine = database.configure_engine(f"sqlite:///{tmp_path / 'legacy.db'}")
    with engine.begin() as connection:
        connection.execute(text(LEGACY_STRATEGY_TABLE))
    database.create_db_and_tables()
    yield engine
    engine.dispose()


def test_startup_adds_the_retired_column_to_an_older_database(legacy_engine) -> None:
    database.add_strategy_retired_column(legacy_engine)
    # Startup runs it every time, so a second pass must be harmless.
    database.add_strategy_retired_column(legacy_engine)

    with Session(legacy_engine) as session:
        seed_database(session)
        retired = session.exec(select(Strategy).where(Strategy.retired)).all()

    assert {item.strategy for item in retired} == INSIDER_STRATEGIES


def test_existing_rows_default_to_not_retired(legacy_engine) -> None:
    with legacy_engine.begin() as connection:
        connection.execute(text("INSERT INTO layer VALUES (0,'a','b','c')"))
        connection.execute(text("INSERT INTO phase (id, name) VALUES (1, 'Rising')"))
        connection.execute(text("INSERT INTO strategy VALUES (900, 'Old', 0, 0, 1)"))

    database.add_strategy_retired_column(legacy_engine)

    with Session(legacy_engine) as session:
        old = session.get(Strategy, 900)
        assert old is not None and old.retired is False
