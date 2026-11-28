"""Graph DTOs (contract §3 ``/graph``, ``/graph/merge``, ``/graph/split``)."""

from __future__ import annotations

from datetime import datetime
from typing import Literal

from pydantic import BaseModel, Field

GraphNodeType = Literal["creative", "variant", "asset", "tag", "dna"]
GraphEdgeType = Literal[
    "HAS_VARIANT", "HAS_ASSET", "HAS_TAG", "SIMILAR_TO", "HAS_CREATIVE", "DERIVED_FROM"
]


class GraphNodeOut(BaseModel):
    id: str
    type: GraphNodeType
    label: str
    ref_id: str
    # creative 节点的生命周期（active/watch/archived）；其他类型为 None
    lifecycle_state: str | None = None


class GraphEdgeOut(BaseModel):
    id: str
    source: str
    target: str
    type: GraphEdgeType


class GraphOut(BaseModel):
    nodes: list[GraphNodeOut] = Field(default_factory=list)
    edges: list[GraphEdgeOut] = Field(default_factory=list)


class MergeRequest(BaseModel):
    source_creative_id: str
    target_creative_id: str
    # block 级守卫命中（推翻既定"维持拆分"裁决）时必须填写理由才能执行
    force_reason: str = ""


class MergeBulkPairIn(BaseModel):
    """批量合并的单对输入（source 并入 target）。"""

    source_creative_id: str
    target_creative_id: str


class MergeBulkRequest(BaseModel):
    """批量合并（POST /graph/merge/bulk），单批上限 50。"""

    pairs: list[MergeBulkPairIn] = Field(max_length=50)


class SimilarRequest(BaseModel):
    source_creative_id: str
    target_creative_id: str
    reason: str = ""


class SimilarPairIn(BaseModel):
    """批量观察对登记的单对输入（P0b 契约：creative_id + related_creative_id）。"""

    creative_id: str
    related_creative_id: str


class SimilarBulkRequest(BaseModel):
    """批量登记观察对（POST /graph/similar/bulk），单批上限 100。"""

    pairs: list[SimilarPairIn] = Field(max_length=100)


class SimilarCloseRequest(BaseModel):
    source_creative_id: str
    target_creative_id: str
    # 结案理由（沉淀进 split_rulings，推翻该裁决的合并必须带新理由）
    reason: str = ""


class SplitRequest(BaseModel):
    creative_id: str
    variant_ids: list[str] = Field(default_factory=list)


class AutoMergeRecordOut(BaseModel):
    """单条可逆自动合并/入库直通审计记录。"""

    id: str
    kind: Literal["merge", "cluster"]
    target_creative_id: str | None = None
    target_creative_name: str
    source_creative_name: str
    moved_variant_count: int
    evidence: str = ""
    created_at: datetime
    undone_at: datetime | None = None
    undone_creative_id: str | None = None
    undo_reason: str = ""
    can_undo: bool = False


class AutoMergeListOut(BaseModel):
    """图谱页顶部动态条与审计抽屉数据源。"""

    items: list[AutoMergeRecordOut] = Field(default_factory=list)
    total_active: int = 0
    total_variants_merged: int = 0
    target_creative_count: int = 0


class AutoMergeUndoRequest(BaseModel):
    reason: str = ""


class AutoMergeUndoOut(BaseModel):
    record: AutoMergeRecordOut
    restored_creative_id: str
    restored_creative_name: str
