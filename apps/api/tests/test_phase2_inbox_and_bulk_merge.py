"""Phase 2: inbox de-noising (AI split folding + embedding-only anti-clique) and bulk merge."""
from __future__ import annotations

import uuid

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.api.routes.graph import bulk_merge_creatives
from app.api.routes.review import review_queue
from app.config import Settings
from app.models import (
    Creative,
    CreativeAsset,
    CreativeVariant,
    JudgeSuggestion,
    SplitRuling,
)
from app.schemas.graph import MergeBulkPairIn, MergeBulkRequest
from app.services import graph_sync, missed_merge_scan
from app.services import review as review_service
from app.services.merge_judge import MergeJudgement
from app.services.missed_merge_scan import (
    RecallPair,
    prune_zero_visual_embedding_suggestions,
    scan_missed_merges,
)


def _seed_creative(db: Session, name: str, *, text: str | None = None) -> Creative:
    creative = Creative(
        id=str(uuid.uuid4()),
        name=name,
        representative_text=text or name,
    )
    asset = CreativeAsset(
        id=str(uuid.uuid4()),
        filename=f"{name}.mp4",
        file_type="video",
        storage_key=f"test/{uuid.uuid4()}",
    )
    db.add_all([creative, asset])
    db.flush()
    variant = CreativeVariant(
        id=str(uuid.uuid4()),
        creative_id=creative.id,
        asset_id=asset.id,
        name=name,
    )
    db.add(variant)
    db.flush()
    return creative


class TestAiSplitFold:
    def test_confirmed_split_moved_out_of_main_queue(
        self, db_session: Session
    ) -> None:
        # Tokens give filtered similarity ~ 1/3 = 0.333 in [0.20, 0.34)
        a = _seed_creative(db_session, "alpha-beta", text="alpha beta")
        b = _seed_creative(db_session, "alpha-gamma", text="alpha gamma")
        c = _seed_creative(db_session, "delta-epsilon", text="delta epsilon")
        d = _seed_creative(db_session, "delta-zeta", text="delta zeta")

        db_session.add(
            JudgeSuggestion(
                id=str(uuid.uuid4()),
                kind="merge_pair",
                left_id=a.id,
                right_id=b.id,
                verdict="split",
                votes=2,
                reason="骨架不同（复核确认）",
                reason_params={"recheck": {"split_confirmed": True}},
            )
        )
        db_session.flush()

        main_items, total = review_service.merge_candidates_page(db_session, limit=20)
        assert total == 1
        assert len(main_items) == 1
        assert {main_items[0].creative_id, main_items[0].related_creative_id} == {
            c.id,
            d.id,
        }

        split_items = review_service.ai_split_merge_items(db_session)
        assert len(split_items) == 1
        assert {split_items[0].creative_id, split_items[0].related_creative_id} == {
            a.id,
            b.id,
        }
        assert split_items[0].suggestion == "split"

        queue_res = review_queue(db=db_session)
        assert queue_res.data is not None
        assert queue_res.data.merge_candidates_total == 1
        assert len(queue_res.data.ai_split_merges) == 1


class TestEmbeddingAntiClique:
    def test_suppresses_embedding_only_zero_visual_recall(
        self, db_session: Session, monkeypatch
    ) -> None:
        a = _seed_creative(db_session, "jungle-chef-alpha")
        b = _seed_creative(db_session, "ocean-forge-beta")
        stale = JudgeSuggestion(
            id=str(uuid.uuid4()),
            kind="merge_pair",
            left_id=a.id,
            right_id=b.id,
            verdict="merge",
            votes=2,
            reason="同骨架（向量 0.85）",
        )
        db_session.add(stale)
        db_session.flush()

        monkeypatch.setattr(
            missed_merge_scan,
            "recall_pairs",
            lambda *args, **kwargs: [RecallPair(left=a, right=b, embedding_score=0.85)],
        )
        monkeypatch.setattr(
            missed_merge_scan,
            "judge_pair",
            lambda *args, **kwargs: MergeJudgement(
                relation="same_variant_family", votes=2, reason="同骨架"
            ),
        )
        monkeypatch.setattr(
            missed_merge_scan,
            "measure_pair_evidence",
            lambda *args, **kwargs: (0.05, None),
        )

        stats = scan_missed_merges(
            db_session, Settings(), None, emit=lambda _m: None
        )
        assert stats.suppressed_embedding_only == 1
        assert stats.suggested == 0
        assert (
            db_session.scalars(
                select(JudgeSuggestion).where(JudgeSuggestion.kind == "merge_pair")
            ).all()
            == []
        )

    def test_text_recall_with_low_visual_not_suppressed(
        self, db_session: Session, monkeypatch
    ) -> None:
        a = _seed_creative(db_session, "jungle-chef-alpha")
        b = _seed_creative(db_session, "jungle-chef-beta")

        monkeypatch.setattr(
            missed_merge_scan,
            "recall_pairs",
            lambda *args, **kwargs: [RecallPair(left=a, right=b, text_score=0.28)],
        )
        monkeypatch.setattr(
            missed_merge_scan,
            "judge_pair",
            lambda *args, **kwargs: MergeJudgement(
                relation="same_variant_family", votes=2, reason="同骨架"
            ),
        )
        monkeypatch.setattr(
            missed_merge_scan,
            "measure_pair_evidence",
            lambda *args, **kwargs: (0.05, None),
        )

        stats = scan_missed_merges(
            db_session, Settings(), None, emit=lambda _m: None
        )
        assert stats.suppressed_embedding_only == 0
        assert stats.suggested == 1

    def test_prune_zero_visual_embedding_suggestions(
        self, db_session: Session, monkeypatch
    ) -> None:
        a = _seed_creative(db_session, "alpha-one")
        b = _seed_creative(db_session, "beta-two")
        c = _seed_creative(db_session, "gamma-three")
        db_session.add_all(
            [
                JudgeSuggestion(
                    id=str(uuid.uuid4()),
                    kind="merge_pair",
                    left_id=a.id,
                    right_id=b.id,
                    verdict="merge",
                    votes=2,
                    reason="同骨架（向量 0.88）",
                ),
                JudgeSuggestion(
                    id=str(uuid.uuid4()),
                    kind="merge_pair",
                    left_id=a.id,
                    right_id=c.id,
                    verdict="merge",
                    votes=2,
                    reason="同骨架（文本 0.25 / 向量 0.88）",
                ),
            ]
        )
        db_session.flush()
        monkeypatch.setattr(
            missed_merge_scan,
            "measure_pair_evidence",
            lambda *args, **kwargs: (0.0, None),
        )
        pruned = prune_zero_visual_embedding_suggestions(db_session, Settings())
        assert pruned == 1
        remaining = db_session.scalars(select(JudgeSuggestion)).all()
        assert len(remaining) == 1
        assert remaining[0].right_id == c.id


class TestBulkMergeEndpoint:
    def test_bulk_merge_transitive_idempotent_and_isolated(
        self, db_session: Session, monkeypatch
    ) -> None:
        class _FakeGraphRepository:
            def merge_creatives(self, *_args) -> None:  # noqa: ANN002
                pass

        monkeypatch.setattr(
            graph_sync, "get_graph_repository", lambda _settings: _FakeGraphRepository()
        )
        a = _seed_creative(db_session, "target-alpha")
        b = _seed_creative(db_session, "source-beta")
        c = _seed_creative(db_session, "source-gamma")
        blocked = _seed_creative(db_session, "blocked-delta")
        db_session.add(
            SplitRuling(
                id=str(uuid.uuid4()),
                name_a=blocked.name,
                name_b=a.name,
                creative_id_a=blocked.id,
                creative_id_b=a.id,
                reason="曾确认不同创意",
            )
        )
        db_session.flush()

        payload = MergeBulkRequest(
            pairs=[
                MergeBulkPairIn(source_creative_id=b.id, target_creative_id=a.id),
                # Transitive: c -> b resolves to c -> a cleanly
                MergeBulkPairIn(source_creative_id=c.id, target_creative_id=b.id),
                # Guard blocked: isolated by savepoint
                MergeBulkPairIn(source_creative_id=blocked.id, target_creative_id=a.id),
            ]
        )
        res = bulk_merge_creatives(
            payload=payload,
            db=db_session,
            settings=Settings(),
            idempotency_key="bulk-merge-key-1",
        )
        assert res.success is True
        assert res.data is not None
        assert res.data.summary.model_dump() == {"success": 2, "skipped": 0, "failed": 1}
        assert res.data.results[2].status == "failed"
        assert res.data.results[2].reason == "blocked"

        db_session.expire_all()
        assert db_session.get(Creative, b.id) is None
        assert db_session.get(Creative, c.id) is None
        assert db_session.get(Creative, blocked.id) is not None
        assert db_session.get(Creative, a.id) is not None

        # Replay with same idempotency key
        replay = bulk_merge_creatives(
            payload=payload,
            db=db_session,
            settings=Settings(),
            idempotency_key="bulk-merge-key-1",
        )
        assert replay.data == res.data
