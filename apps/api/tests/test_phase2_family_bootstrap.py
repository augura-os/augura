"""Phase 2: skeleton+embedding pre-clustering, auto bootstrap, thumbnails, DNA vector fallback."""
from __future__ import annotations

import json
import uuid
from datetime import datetime, timedelta, timezone

from sqlalchemy.orm import Session

from app.api.routes.review import review_queue
from app.models import (
    AnalysisResult,
    Creative,
    CreativeAsset,
    CreativeDNA,
    CreativeVariant,
    JudgeSuggestion,
)
from app.repositories.settings import SettingsRepository
from app.services import dna_classifier, family_bootstrap
from app.services import review as review_service
from app.services.settings import AIConfig


def _seed(
    db: Session,
    name: str,
    *,
    embedding: list[float] | None = None,
    dna_id: str | None = None,
) -> tuple[Creative, CreativeAsset]:
    creative = Creative(
        id=str(uuid.uuid4()),
        name=name,
        dna_id=dna_id,
        representative_embedding=embedding,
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
    analysis = AnalysisResult(
        id=str(uuid.uuid4()),
        asset_id=asset.id,
        hook=f"{name} hook",
        gameplay=f"{name} gameplay",
        summary=f"{name} summary",
    )
    db.add_all([variant, analysis])
    db.flush()
    return creative, asset


def _cfg(api_key: str = "test-key") -> AIConfig:
    return AIConfig(api_key=api_key, base_url="", vision_model="m", embedding_model="")


class TestPreclusterAndAutoBootstrap:
    def test_precluster_groups_by_skeleton_without_vector_chaining(
        self, db_session: Session
    ) -> None:
        # b & d share cosine ~0.85 but have no cached skeleton: must NOT chain into a/c or emit precluster
        a, _ = _seed(db_session, "alpha-1", embedding=[1.0, 0.0, 0.0])
        b, _ = _seed(db_session, "beta-2", embedding=[0.0, 1.0, 0.0])
        c, _ = _seed(db_session, "gamma-3", embedding=[0.0, 0.0, 1.0])
        d, _ = _seed(db_session, "delta-4", embedding=[0.5, 0.866, 0.0])
        # a and c share cached skeleton in JudgeSuggestion
        db_session.add(
            JudgeSuggestion(
                id=str(uuid.uuid4()),
                kind="merge_pair",
                left_id=a.id,
                right_id=c.id,
                verdict="merge",
                votes=2,
                reason="test",
                reason_params={
                    "cards": {
                        "a": {"skeleton": "slg-deliberate-fail"},
                        "b": {"skeleton": "slg-deliberate-fail"},
                    }
                },
            )
        )
        db_session.flush()

        profiles = [{"id": x.id, "name": x.name} for x in (a, b, c, d)]
        ordered = family_bootstrap._precluster_profiles(db_session, profiles)
        by_id = {p["id"]: p for p in ordered}
        # Exact skeleton group placed first with precluster label
        assert [p["id"] for p in ordered[:2]] == [a.id, c.id]
        assert by_id[a.id]["precluster"] == "skeleton:slg-deliberate-fail"
        assert by_id[c.id]["precluster"] == "skeleton:slg-deliberate-fail"
        # High-similarity non-skeleton items stay un-labeled (still ordered adjacently at tail)
        assert "precluster" not in by_id[b.id]
        assert "precluster" not in by_id[d.id]

    def test_review_queue_triggers_async_bootstrap_on_backlog(
        self, db_session: Session, monkeypatch
    ) -> None:
        for i in range(family_bootstrap.SUGGEST_THRESHOLD):
            _seed(db_session, f"backlog-{i}")
        SettingsRepository(db_session).set("openai_api_key", "sk-test-backlog")
        db_session.flush()

        spawned: list[str] = []
        monkeypatch.setattr(
            family_bootstrap,
            "spawn_bootstrap_async",
            lambda cfg: spawned.append(cfg.api_key if cfg else ""),
        )
        res = review_queue(db=db_session)
        assert res.data is not None
        assert res.data.family_bootstrap_hint.suggest is True
        assert spawned == ["sk-test-backlog"]

    def test_maybe_auto_bootstrap_gating_and_cooldown(
        self, db_session: Session, monkeypatch
    ) -> None:
        creatives = [_seed(db_session, f"c-{i}")[0] for i in range(family_bootstrap.SUGGEST_THRESHOLD)]
        monkeypatch.setattr(
            family_bootstrap,
            "complete_json",
            lambda *args, **kwargs: {
                "new_families": [
                    {
                        "name": "末日塔防",
                        "core_mechanic": "建造防线",
                        "hook_prototype": "僵尸围城",
                        "narrative_structure": "三幕升级",
                        "keywords": ["建造", "防线"],
                        "member_ids": [creatives[0].id, creatives[1].id],
                        "note": "同机制",
                    }
                ],
                "assign_to_existing": [],
            },
        )
        now = datetime.now(timezone.utc)
        assert family_bootstrap.should_auto_bootstrap(db_session, _cfg(""), now=now) is False
        assert family_bootstrap.should_auto_bootstrap(db_session, _cfg(), now=now) is True

        count = family_bootstrap.maybe_auto_bootstrap(db_session, _cfg(), commit=False, now=now)
        assert count == 1
        # Pending proposal blocks re-trigger
        assert family_bootstrap.should_auto_bootstrap(db_session, _cfg(), now=now) is False

        # Dismiss proposal, but still within cooldown and count unchanged -> gated
        db_session.query(JudgeSuggestion).delete()
        db_session.flush()
        assert (
            family_bootstrap.should_auto_bootstrap(
                db_session, _cfg(), now=now + timedelta(minutes=10)
            )
            is False
        )
        # Cooldown elapsed -> allowed again
        assert (
            family_bootstrap.should_auto_bootstrap(
                db_session,
                _cfg(),
                now=now + timedelta(hours=family_bootstrap.AUTO_BOOTSTRAP_COOLDOWN_HOURS, minutes=1),
            )
            is True
        )

    def test_family_bootstrap_items_carry_preview_assets(self, db_session: Session) -> None:
        a, asset_a = _seed(db_session, "thumb-alpha")
        b, asset_b = _seed(db_session, "thumb-beta")
        db_session.add(
            JudgeSuggestion(
                id=str(uuid.uuid4()),
                kind=family_bootstrap.KIND,
                left_id=str(uuid.uuid4()),
                right_id=None,
                verdict="测试家族",
                votes=2,
                reason=json.dumps({"name": "测试家族", "member_ids": [a.id, b.id], "note": "n"}),
            )
        )
        db_session.flush()
        items = review_service.family_bootstrap_items(db_session)
        assert len(items) == 1
        assert items[0].family is not None
        assert [m.preview_asset_id for m in items[0].family.members] == [
            asset_a.id,
            asset_b.id,
        ]


class TestDnaVectorFallback:
    def test_vector_suggests_only_with_clear_centroid_lead(self, db_session: Session) -> None:
        dna1 = CreativeDNA(id=str(uuid.uuid4()), code="D01", name="建造求生", status="active")
        dna2 = CreativeDNA(id=str(uuid.uuid4()), code="D02", name="美食摆摊", status="active")
        db_session.add_all([dna1, dna2])
        db_session.flush()
        _seed(db_session, "m1", embedding=[1.0, 0.0, 0.0], dna_id=dna1.id)
        _seed(db_session, "m2", embedding=[0.98, 0.05, 0.0], dna_id=dna1.id)
        _seed(db_session, "n1", embedding=[0.0, 1.0, 0.0], dna_id=dna2.id)
        _seed(db_session, "n2", embedding=[0.0, 0.99, 0.02], dna_id=dna2.id)

        clear_hit, _ = _seed(db_session, "unassigned-hit", embedding=[0.95, 0.1, 0.0])
        res = dna_classifier.suggest_dna(clear_hit, "unrelated", "unrelated", db_session, None)
        assert res is not None
        assert res.dna.id == dna1.id
        assert res.votes == 2
        assert "向量家族质心近邻" in res.reason

        ambiguous, _ = _seed(db_session, "unassigned-tie", embedding=[0.707, 0.707, 0.0])
        SettingsRepository(db_session)
        assert (
            dna_classifier.suggest_dna(ambiguous, "unrelated", "unrelated", db_session, None)
            is None
        )
