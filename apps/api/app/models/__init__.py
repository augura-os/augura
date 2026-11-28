"""All ORM models — importing this package registers every table on Base."""

from app.models.asset import AnalysisResult, CreativeAsset, Performance
from app.models.auto_merge import AutoMergeRecord
from app.models.base import Base, TimestampMixin, new_uuid
from app.models.creative import Creative, CreativeVariant
from app.models.creative_diagnosis import CreativeDiagnosis
from app.models.derivation import VariantDerivation
from app.models.dna import CreativeDNA
from app.models.edit_log import EditLog
from app.models.graph import GraphEdge, GraphNode
from app.models.idempotency import IdempotencyKey
from app.models.job import AnalysisJob
from app.models.judge import JudgeSuggestion
from app.models.observation import ObservationEvaluation, ObservationPair
from app.models.project import Project
from app.models.ruling import SplitRuling
from app.models.setting import Setting
from app.models.tag import Tag, TagAssignment
from app.models.verdict_snapshot import VerdictSnapshot

__all__ = [
    "AnalysisJob",
    "AnalysisResult",
    "AutoMergeRecord",
    "Base",
    "Creative",
    "CreativeAsset",
    "CreativeDNA",
    "CreativeDiagnosis",
    "CreativeVariant",
    "EditLog",
    "GraphEdge",
    "GraphNode",
    "IdempotencyKey",
    "JudgeSuggestion",
    "ObservationEvaluation",
    "ObservationPair",
    "Performance",
    "Project",
    "Setting",
    "SplitRuling",
    "Tag",
    "TagAssignment",
    "TimestampMixin",
    "VariantDerivation",
    "VerdictSnapshot",
    "new_uuid",
]
