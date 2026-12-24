"""Pydantic models for the aggregated catalog payload."""

from __future__ import annotations

from sqlmodel import SQLModel

from .models import Dosage


class CatalogStrategy(SQLModel):
    """Serializable representation of a strategy available in a phase."""

    id: int
    strategy: str
    color: str


class CatalogRetiredStrategy(CatalogStrategy):
    """A strategy that left the default set.

    Clients never offer it, but still need its name, color and phase to show
    journal entries that used it.
    """

    phase_id: int


class CatalogCurriculumEntry(SQLModel):
    """Serializable curriculum entry containing dosage metadata."""

    id: int
    dosage: Dosage
    expression: str


class CatalogPhase(SQLModel):
    """Aggregated view of curriculum entries and strategies for a phase."""

    id: int
    name: str
    medicinal: list[CatalogCurriculumEntry]
    toxic: list[CatalogCurriculumEntry]
    strategies: list[CatalogStrategy]


class CatalogLayer(SQLModel):
    """Layer representation with ordered phases for client consumption."""

    id: int
    color: str
    title: str
    subtitle: str
    phases: list[CatalogPhase]


class CatalogResponse(SQLModel):
    """Top-level catalog payload delivered to clients."""

    phase_order: list[str]
    layers: list[CatalogLayer]
    retired_strategies: list[CatalogRetiredStrategy] = []


__all__ = [
    "CatalogCurriculumEntry",
    "CatalogLayer",
    "CatalogPhase",
    "CatalogResponse",
    "CatalogRetiredStrategy",
    "CatalogStrategy",
]
