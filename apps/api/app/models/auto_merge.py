"""AutoMergeRecord model — 可逆自动合并/自动归入审计快照。

记录每次 AI 自动执行的合并（merge_ops auto=True）或入库自动归入
（pipeline._cluster auto attach），保存被搬移的 variant_ids 与原 Creative
元信息（名称/DNA），支持将相关变体移回原 Creative 或拆出独立 Creative，并沉淀 SplitRuling。
"""

from __future__ import annotations

from datetime import datetime

from sqlalchemy import Boolean, DateTime, ForeignKey, String, Text
from sqlalchemy.dialects.postgresql import JSONB
from sqlalchemy.orm import Mapped, mapped_column

from app.models.base import Base, TimestampMixin, new_uuid


class AutoMergeRecord(TimestampMixin, Base):
    __tablename__ = "auto_merge_records"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=new_uuid)
    # "merge"（两 Creative 自动合并）| "cluster"（入库自动挂入母 Creative）
    kind: Mapped[str] = mapped_column(String(24), nullable=False, default="merge")
    target_creative_id: Mapped[str | None] = mapped_column(
        String(36), ForeignKey("creatives.id", ondelete="SET NULL"), nullable=True
    )
    target_creative_name: Mapped[str] = mapped_column(String(512), nullable=False, default="")
    # 合并前被吞并的源 Creative ID（cluster 路径为 None）与名称快照
    source_creative_id: Mapped[str | None] = mapped_column(String(36), nullable=True)
    source_creative_name: Mapped[str] = mapped_column(String(512), nullable=False, default="")
    source_dna_id: Mapped[str | None] = mapped_column(
        String(36), ForeignKey("creative_dnas.id", ondelete="SET NULL"), nullable=True
    )
    # 新记录显式保存 target 原 DNA 及本次是否发生继承；旧记录为 NULL，不做猜测性回滚。
    target_dna_id_before: Mapped[str | None] = mapped_column(String(36), nullable=True)
    dna_inherited: Mapped[bool | None] = mapped_column(Boolean, nullable=True)
    # 本次自动动作搬入 target 的 variant ID 列表（精准撤回的唯一依据）
    moved_variant_ids: Mapped[list[str]] = mapped_column(
        JSONB, nullable=False, default=list, server_default="[]"
    )
    evidence: Mapped[str] = mapped_column(Text, nullable=False, default="")
    undone_at: Mapped[datetime | None] = mapped_column(
        DateTime(timezone=True), nullable=True
    )
    undone_creative_id: Mapped[str | None] = mapped_column(
        String(36), ForeignKey("creatives.id", ondelete="SET NULL"), nullable=True
    )
    undo_reason: Mapped[str] = mapped_column(Text, nullable=False, default="")
