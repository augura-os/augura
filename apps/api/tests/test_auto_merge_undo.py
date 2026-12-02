"""Phase 1 tests: reversible auto-merge snapshots, DNA inheritance, and undo flow.

Verifies:
- merge_ops.merge_creatives(auto=True) records AutoMergeRecord with moved_variant_ids
- merge_ops.merge_creatives inherits source.dna_id when target.dna_id is None
- undo_auto_merge restores original Creative/DNA, records SplitRuling, counts as
  override in judge_calibration, and handles chained merges safely
- /graph/auto-merges and /graph/auto-merges/{id}/undo routes
"""

from __future__ import annotations

import uuid
from pathlib import Path

import pytest
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.api.routes.graph import get_auto_merges
from app.api.routes.graph import undo_auto_merge as undo_route
from app.config import Settings
from app.exceptions import ApiError
from app.models import (
    AutoMergeRecord,
    Creative,
    CreativeAsset,
    CreativeDNA,
    CreativeVariant,
    EditLog,
    SplitRuling,
)
from app.schemas.graph import AutoMergeUndoRequest
from app.services import graph_sync, merge_ops
from app.services.judge_calibration import calibration_by_kind
from app.services.pipeline import _cluster


class _FakeGraphRepository:
    def merge_creatives(self, *_args) -> None:  # noqa: ANN002
        pass

    def split_variants(self, *_args) -> None:  # noqa: ANN002
        pass


@pytest.fixture(autouse=True)
def _no_neo4j(monkeypatch) -> None:  # noqa: ANN001
    monkeypatch.setattr(
        graph_sync, "get_graph_repository", lambda _settings: _FakeGraphRepository()
    )
    monkeypatch.setattr(graph_sync, "sync_dna_subgraph", lambda *_a, **_kw: None)


def _creative_with_variant(
    db: Session,
    name: str,
    filename: str,
    *,
    dna_id: str | None = None,
    embedding: list[float] | None = None,
) -> tuple[Creative, CreativeVariant]:
    creative = Creative(
        id=str(uuid.uuid4()),
        name=name,
        dna_id=dna_id,
        representative_embedding=embedding,
        embedding_count=1 if embedding else 0,
        representative_text=name,
    )
    asset = CreativeAsset(
        id=str(uuid.uuid4()),
        filename=filename,
        file_type="video",
        storage_key=f"test/{uuid.uuid4()}",
    )
    db.add_all([creative, asset])
    db.flush()
    variant = CreativeVariant(
        id=str(uuid.uuid4()),
        creative_id=creative.id,
        asset_id=asset.id,
        name=Path(filename).stem,
        embedding=embedding,
    )
    db.add(variant)
    db.flush()
    return creative, variant


class TestDnaInheritanceOnMerge:
    def test_target_inherits_source_dna_when_unassigned(
        self, db_session: Session
    ) -> None:
        dna = CreativeDNA(id=str(uuid.uuid4()), code="D10", name="围栏防御")
        db_session.add(dna)
        db_session.flush()

        source, _ = _creative_with_variant(
            db_session, "src-with-dna", "KS_EN-fence.mp4", dna_id=dna.id
        )
        target, _ = _creative_with_variant(
            db_session, "tgt-no-dna", "KS_KR-fence.mp4", dna_id=None
        )

        merge_ops.merge_creatives(
            db_session, Settings(), source.id, target.id, auto=True, commit=False
        )
        db_session.flush()

        refreshed = db_session.get(Creative, target.id)
        assert refreshed is not None
        assert refreshed.dna_id == dna.id
        # 继承记录不写 field="dna_id" + "auto:"，避免污染 dna_assign 校准统计
        stats = calibration_by_kind(db_session)
        assert stats["dna_assign"].auto_total == 0
        inherit_logs = db_session.scalars(
            select(EditLog).where(EditLog.action == "inherit_dna")
        ).all()
        assert len(inherit_logs) == 1
        assert "D10" in inherit_logs[0].new_value

    def test_target_keeps_existing_dna(self, db_session: Session) -> None:
        dna_a = CreativeDNA(id=str(uuid.uuid4()), code="D11", name="家族A")
        dna_b = CreativeDNA(id=str(uuid.uuid4()), code="D12", name="家族B")
        db_session.add_all([dna_a, dna_b])
        db_session.flush()

        source, _ = _creative_with_variant(
            db_session, "src-b", "KS_EN-b.mp4", dna_id=dna_b.id
        )
        target, _ = _creative_with_variant(
            db_session, "tgt-a", "KS_KR-a.mp4", dna_id=dna_a.id
        )
        merge_ops.merge_creatives(
            db_session, Settings(), source.id, target.id, auto=False, commit=False
        )
        assert db_session.get(Creative, target.id).dna_id == dna_a.id


class TestAutoMergeRecordAndUndo:
    def test_auto_merge_creates_record_and_undo_restores_all(
        self, db_session: Session
    ) -> None:
        dna = CreativeDNA(id=str(uuid.uuid4()), code="D20", name="塔防守城")
        db_session.add(dna)
        db_session.flush()

        source, src_variant = _creative_with_variant(
            db_session,
            "tower-holdout-en",
            "KS_EN-tower.mp4",
            dna_id=dna.id,
            embedding=[1.0, 0.0],
        )
        target, tgt_variant = _creative_with_variant(
            db_session,
            "tower-holdout-kr",
            "KS_KR-tower.mp4",
            dna_id=None,
            embedding=[0.0, 1.0],
        )

        merge_ops.merge_creatives(
            db_session,
            Settings(),
            source.id,
            target.id,
            auto=True,
            commit=False,
            evidence="对齐 95% ≥ 90%",
        )
        records = db_session.scalars(select(AutoMergeRecord)).all()
        assert len(records) == 1
        record = records[0]
        assert record.kind == "merge"
        assert record.target_creative_id == target.id
        assert record.source_creative_name == "tower-holdout-en"
        assert record.source_dna_id == dna.id
        assert record.moved_variant_ids == [src_variant.id]
        assert record.evidence == "对齐 95% ≥ 90%"

        listing = get_auto_merges(db_session, hours=72, limit=50, include_undone=False)
        assert listing.data is not None
        assert listing.data.total_active == 1
        assert listing.data.total_variants_merged == 1
        assert listing.data.target_creative_count == 1
        assert listing.data.items[0].can_undo is True

        # 一键撤销
        undo_resp = undo_route(
            record.id,
            AutoMergeUndoRequest(reason="玩法结局不同"),
            db_session,
            Settings(),
        )
        assert undo_resp.success is True
        assert undo_resp.data is not None
        restored_id = undo_resp.data.restored_creative_id
        assert undo_resp.data.restored_creative_name == "tower-holdout-en"

        restored = db_session.get(Creative, restored_id)
        assert restored is not None
        assert restored.dna_id == dna.id
        assert db_session.get(Creative, target.id).dna_id is None
        assert db_session.get(CreativeVariant, src_variant.id).creative_id == restored_id
        assert db_session.get(CreativeVariant, tgt_variant.id).creative_id == target.id

        # 自动写入 SplitRuling 防止后续再次自动合并
        rulings = db_session.scalars(select(SplitRuling)).all()
        assert len(rulings) == 1
        assert rulings[0].source == "auto_merge_undo"
        assert rulings[0].ruling_type == "content_split"
        assert rulings[0].reason == "玩法结局不同"
        assert {rulings[0].creative_id_a, rulings[0].creative_id_b} == {
            target.id,
            restored_id,
        }

        # 计入 judge_calibration merge_pair 改判率
        stats = calibration_by_kind(db_session)["merge_pair"]
        assert stats.auto_total == 1
        assert stats.auto_overrides == 1

        # 重复撤销报 409
        with pytest.raises(ApiError) as exc_info:
            merge_ops.undo_auto_merge(db_session, Settings(), record.id)
        assert exc_info.value.status_code == 409
        assert exc_info.value.code == "auto_merge_already_undone"

    def test_manual_merge_does_not_create_auto_merge_record(
        self, db_session: Session
    ) -> None:
        source, _ = _creative_with_variant(db_session, "manual-a", "a.mp4")
        target, _ = _creative_with_variant(db_session, "manual-b", "b.mp4")
        merge_ops.merge_creatives(
            db_session, Settings(), source.id, target.id, auto=False, commit=False
        )
        assert db_session.scalars(select(AutoMergeRecord)).all() == []

    def test_undo_survives_chained_merge(self, db_session: Session) -> None:
        c1, v1 = _creative_with_variant(db_session, "chain-1", "KS_EN-c1.mp4")
        c2, _v2 = _creative_with_variant(db_session, "chain-2", "KS_KR-c2.mp4")
        c3, _v3 = _creative_with_variant(db_session, "chain-3", "KS_JP-c3.mp4")

        merge_ops.merge_creatives(
            db_session, Settings(), c1.id, c2.id, auto=True, commit=False
        )
        rec1 = db_session.scalars(
            select(AutoMergeRecord).where(
                AutoMergeRecord.source_creative_name == "chain-1"
            )
        ).one()
        # c2 随后又并入 c3：v1 现在挂在 c3 下，仍应能精准撤销 rec1
        merge_ops.merge_creatives(
            db_session, Settings(), c2.id, c3.id, auto=True, commit=False
        )
        restored, rec_out = merge_ops.undo_auto_merge(
            db_session, Settings(), rec1.id
        )
        assert rec_out.undone_at is not None
        assert db_session.get(CreativeVariant, v1.id).creative_id == restored.id
        assert len(
            db_session.scalars(
                select(CreativeVariant).where(CreativeVariant.creative_id == c3.id)
            ).all()
        ) == 2

    def test_only_the_merge_that_inherited_dna_can_revert_it(
        self, db_session: Session
    ) -> None:
        dna = CreativeDNA(id=str(uuid.uuid4()), code="D21", name="共享机制")
        db_session.add(dna)
        db_session.flush()
        source_a, _ = _creative_with_variant(
            db_session, "inherited-source", "KS_EN-inherited.mp4", dna_id=dna.id
        )
        target, _ = _creative_with_variant(
            db_session, "inheritance-target", "KS_KR-target.mp4"
        )
        source_b, _ = _creative_with_variant(
            db_session, "already-matched-source", "KS_JP-matched.mp4", dna_id=dna.id
        )

        merge_ops.merge_creatives(
            db_session, Settings(), source_a.id, target.id, auto=True, commit=False
        )
        first = db_session.scalars(
            select(AutoMergeRecord).where(
                AutoMergeRecord.source_creative_name == "inherited-source"
            )
        ).one()
        merge_ops.merge_creatives(
            db_session, Settings(), source_b.id, target.id, auto=True, commit=False
        )
        second = db_session.scalars(
            select(AutoMergeRecord).where(
                AutoMergeRecord.source_creative_name == "already-matched-source"
            )
        ).one()
        assert first.dna_inherited is True
        assert first.target_dna_id_before is None
        assert second.dna_inherited is False
        assert second.target_dna_id_before == dna.id

        merge_ops.undo_auto_merge(db_session, Settings(), second.id, commit=False)
        assert db_session.get(Creative, target.id).dna_id == dna.id

        merge_ops.undo_auto_merge(db_session, Settings(), first.id, commit=False)
        assert db_session.get(Creative, target.id).dna_id is None

    def test_undo_cluster_attach_counts_cluster_override(
        self, db_session: Session
    ) -> None:
        existing, _ = _creative_with_variant(
            db_session, "island-hero", "KS_EN-island-hero.mp4"
        )
        incoming = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_KR-island-hero.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add(incoming)
        db_session.flush()

        attached, _ = _cluster(
            db_session, incoming, "completely-different-name", None, "unrelated"
        )
        assert attached.id == existing.id

        record = db_session.scalars(select(AutoMergeRecord)).one()
        assert record.kind == "cluster"
        assert "market_key" in record.evidence

        restored, _ = merge_ops.undo_auto_merge(db_session, Settings(), record.id)
        assert restored.id != existing.id
        stats = calibration_by_kind(db_session)["cluster"]
        assert stats.auto_total == 1
        assert stats.auto_overrides == 1

    def test_undo_refuses_emptying_target(self, db_session: Session) -> None:
        source, src_v = _creative_with_variant(db_session, "only-src", "a.mp4")
        target, tgt_v = _creative_with_variant(db_session, "only-tgt", "b.mp4")
        merge_ops.merge_creatives(
            db_session, Settings(), source.id, target.id, auto=True, commit=False
        )
        record = db_session.scalars(select(AutoMergeRecord)).one()
        # 模拟 target 原先的 variant 被人工删除，只剩 src_v
        db_session.delete(tgt_v)
        db_session.flush()
        with pytest.raises(ApiError) as exc_info:
            merge_ops.undo_auto_merge(db_session, Settings(), record.id)
        assert exc_info.value.status_code == 409
        assert exc_info.value.code == "auto_merge_would_empty_target"
