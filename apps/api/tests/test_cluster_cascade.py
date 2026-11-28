"""_cluster 三级级联：文本召回 → 视频测量裁决 → 文本 margin 决策。

测量层（measure_pair / 候选族视频下载）全部 mock；recall 在需要精确
控制分数时也 mock（Jaccard 精确造分太脆，级联逻辑才是被测对象）。
"""
from __future__ import annotations

import uuid
from pathlib import Path

import pytest
from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app.config import Settings
from app.models import Creative, CreativeAsset, CreativeVariant, EditLog
from app.repositories.creatives import VariantRepository
from app.repositories.settings import SettingsRepository
from app.repositories.tags import TagRepository
from app.services import pipeline
from app.services.pipeline import _cluster
from app.services.variant_diff import VariantDiff, VideoMeta


class _FakeStorage:
    def __init__(self, _settings: Settings) -> None:
        pass

    def download_to(self, _key: str, dest: str) -> None:
        Path(dest).write_bytes(b"fake-video")


def _settings(tmp_path: Path) -> Settings:
    return Settings(upload_dir=str(tmp_path))


def _new_asset(
    db: Session, *, filename: str = "new-variant.mp4", file_type: str = "video"
) -> CreativeAsset:
    asset = CreativeAsset(
        id=str(uuid.uuid4()), filename=filename, file_type=file_type,
        storage_key=f"test/{uuid.uuid4()}",
    )
    db.add(asset)
    db.flush()
    return asset


def _creative_with_video(
    db: Session, *, name: str, text: str = ""
) -> Creative:
    creative = Creative(
        id=str(uuid.uuid4()), name=name, representative_text=text or name
    )
    asset = CreativeAsset(
        id=str(uuid.uuid4()), filename=f"{name}.mp4", file_type="video",
        storage_key=f"test/{uuid.uuid4()}",
    )
    variant = CreativeVariant(
        id=str(uuid.uuid4()), creative_id=creative.id, asset_id=asset.id,
        name=name,
    )
    db.add_all([creative, asset, variant])
    db.flush()
    return creative


def _local_video(tmp_path: Path) -> str:
    path = tmp_path / "new.mp4"
    path.write_bytes(b"fake")
    return str(path)


def _meta(duration: float = 30.0) -> VideoMeta:
    return VideoMeta(width=1080, height=1920, duration=duration, has_audio=True)


def _diff(
    aligned: float, *, prefix: float = 0.0, suffix: float = 0.0
) -> VariantDiff:
    return VariantDiff(
        aligned_fraction=aligned,
        unmatched_prefix_sec=prefix,
        unmatched_suffix_sec=suffix,
    )


def _measure(aligned: float, *, prefix: float = 0.0, suffix: float = 0.0):
    def _run(_a: str, _b: str):  # noqa: ANN202
        diff = _diff(aligned, prefix=prefix, suffix=suffix)
        return _meta(), _meta(30.0 + prefix + suffix), diff

    return _run


def _cluster_logs(db: Session, creative_id: str) -> list[EditLog]:
    return list(
        db.scalars(
            select(EditLog).where(
                EditLog.entity_id == creative_id, EditLog.field == "cluster"
            )
        ).all()
    )


def _creative_count(db: Session) -> int:
    return int(db.scalar(select(func.count()).select_from(Creative)) or 0)


class TestTextMarginPath:
    def test_clear_winner_attaches_and_logs(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="fail-retry-island")
        # 测量低对齐（0.3 < 0.90），但文本是唯一候选且过阈值 → 文本关联
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.30))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "fail-retry-island", None,
            "fail-retry-island fail retry island",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id
        logs = _cluster_logs(db_session, existing.id)
        assert len(logs) == 1
        assert logs[0].new_value.startswith("auto: cluster")
        assert "文本" in logs[0].new_value

    def test_twins_create_new_without_log(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        a = _creative_with_video(db_session, name="fail-retry-a")
        b = _creative_with_video(db_session, name="fail-retry-b")
        # 双子并列（margin < 0.05），测量都不足 0.90 → 新建，不自动归
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(a, 0.40), (b, 0.38)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.30))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "fail-retry-c", None, "fail retry",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id not in (a.id, b.id)
        assert _creative_count(db_session) == 3
        assert _cluster_logs(db_session, a.id) == []
        assert _cluster_logs(db_session, b.id) == []

    def test_no_candidates_creates_new(self, db_session: Session) -> None:
        asset = _new_asset(db_session)
        creative, previous = _cluster(
            db_session, asset, "brand-new", None, "brand new"
        )
        assert _creative_count(db_session) == 1
        assert creative.representative_text == "brand new"
        assert previous is None


class TestMeasuredOverride:
    def test_high_alignment_attaches_despite_low_text(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="measured-target")
        # 文本只有 0.25（低于阈值 0.34），但视频对齐 0.93 → 物证直接关联
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.25)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.93))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "whatever", None, "whatever",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id
        logs = _cluster_logs(db_session, existing.id)
        assert len(logs) == 1
        assert "视频帧对齐 93%" in logs[0].new_value

    def test_twins_second_candidate_wins_by_measurement(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        a = _creative_with_video(db_session, name="twin-a")
        b = _creative_with_video(db_session, name="twin-b")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(a, 0.40), (b, 0.38)][:limit],
        )

        def _measure_by_path(_src: str, dst: str):  # noqa: ANN202
            aligned = 0.95 if b.id in dst else 0.30
            return _meta(), _meta(), _diff(aligned)

        monkeypatch.setattr(pipeline, "measure_pair", _measure_by_path)
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "twin-c", None, "twin",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == b.id

    def test_low_alignment_borderline_text_creates(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="not-same-source")
        # 文本中间带（0.25）+ 对齐率 0.30 < 0.50 → 新建（收件箱机制兜底）
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.25)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.30))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "new-thing", None, "new thing",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id != existing.id
        assert _cluster_logs(db_session, existing.id) == []

    def test_intro_sticker_factor_attaches_below_alignment_gate(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        # A-B 结构：候选族代表视频多 15s 前贴、主体一致 → 对齐率 0.55
        # 够不到 0.90（数学上限），但 classify 确定性判定 intro-sticker
        # → tier-2 证据通道直接关联
        existing = _creative_with_video(db_session, name="lava-escape-bridge")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.25)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.55, prefix=15.0))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "whatever", None, "whatever",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id
        logs = _cluster_logs(db_session, existing.id)
        assert len(logs) == 1
        assert "视频帧对齐 55%" in logs[0].new_value
        assert "intro-sticker 裂变证据" in logs[0].new_value

    def test_below_half_alignment_is_not_a_derivation_creates(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        # 对齐率 0.45 < 0.50 → classify 判 not-a-derivation（无 tier-2
        # 因子），文本 0.25 也不过阈值 → 新建
        existing = _creative_with_video(db_session, name="lava-escape-cave")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.25)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.45, prefix=12.0))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "new-thing", None, "new thing",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id != existing.id
        assert _cluster_logs(db_session, existing.id) == []


class TestMeasurementFallback:
    def test_measure_failure_falls_back_to_text(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="fallback-target")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.90)][:limit],
        )

        def _boom(_a: str, _b: str):  # noqa: ANN202
            raise RuntimeError("ffmpeg 炸了")

        monkeypatch.setattr(pipeline, "measure_pair", _boom)
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "fallback-target", None, "fallback",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id
        assert "文本" in _cluster_logs(db_session, existing.id)[0].new_value

    def test_download_failure_falls_back(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="no-download")

        class _BrokenStorage(_FakeStorage):
            def download_to(self, _key: str, _dest: str) -> None:
                raise RuntimeError("S3 down")

        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.90)][:limit],
        )
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "no-download", None, "no download",
            settings=_settings(tmp_path),
            storage=_BrokenStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id

    def test_below_borderline_not_measured(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="too-weak")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.10)][:limit],
        )
        calls: list[str] = []

        def _spy(a: str, b: str):  # noqa: ANN202
            calls.append(a)
            return _meta(), _meta(), _diff(0.99)

        monkeypatch.setattr(pipeline, "measure_pair", _spy)
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "too-weak", None, "too weak",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert calls == []  # 0.10 < BORDERLINE_LOW，不花测量成本
        assert creative.id != existing.id

    def test_non_video_asset_skips_measurement(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = _creative_with_video(db_session, name="image-target")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.90)][:limit],
        )

        def _forbidden(_a: str, _b: str):  # noqa: ANN202
            raise AssertionError("非视频素材不应触发测量")

        monkeypatch.setattr(pipeline, "measure_pair", _forbidden)
        asset = _new_asset(
            db_session, filename="cover.png", file_type="image"
        )
        creative, _ = _cluster(
            db_session, asset, "image-target", None, "image",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=None,
        )
        assert creative.id == existing.id


class TestRepresentativeDrift:
    def test_embedding_running_mean_on_attach(
        self, db_session: Session, tmp_path: Path
    ) -> None:
        creative = Creative(
            id=str(uuid.uuid4()), name="emb-creative",
            representative_embedding=[1.0, 0.0], representative_text="old text",
            # P0-3 口径：representative_embedding 已有 1 条向量参与均值
            embedding_count=1,
        )
        old_asset = CreativeAsset(
            id=str(uuid.uuid4()), filename="old.png", file_type="image",
            storage_key=f"test/{uuid.uuid4()}",
        )
        old_variant = CreativeVariant(
            id=str(uuid.uuid4()), creative_id=creative.id,
            asset_id=old_asset.id, name="old",
        )
        db_session.add_all([creative, old_asset, old_variant])
        db_session.flush()

        asset = _new_asset(db_session, filename="new.png", file_type="image")
        result, _ = _cluster(
            db_session, asset, "emb-creative", [0.9, 0.1], "new text",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
        )
        assert result.id == creative.id
        # running mean：([1.0, 0.0] * 1 + [0.9, 0.1]) / 2（count 口径 =
        # 参与过均值的向量条数 embedding_count，不是全部 variant 数）
        assert creative.representative_embedding == pytest.approx([0.95, 0.05])
        assert creative.embedding_count == 2
        assert creative.representative_text == "new text"


class TestClusterGate:
    """P0-2 两层刹车：cluster 类别闸（或总闸）关闭时 _cluster 不做自动归入——
    新素材落散点新建 creative，且连视频测量成本都不花。"""

    def test_category_gate_blocks_attach(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        SettingsRepository(db_session).set("judge_auto_enabled:cluster", "false")
        existing = _creative_with_video(db_session, name="gated-target")
        # 文本唯一候选且远超阈值（0.90），不加闸必 attach
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.90)][:limit],
        )

        def _forbidden(_a: str, _b: str):  # noqa: ANN202
            raise AssertionError("刹车期间不应触发视频测量")

        monkeypatch.setattr(pipeline, "measure_pair", _forbidden)
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "gated-target", None, "gated-target",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id != existing.id
        assert _cluster_logs(db_session, existing.id) == []

    def test_master_gate_blocks_attach(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        SettingsRepository(db_session).set("judge_auto_enabled", "false")
        existing = _creative_with_video(db_session, name="master-gated")
        monkeypatch.setattr(
            pipeline, "top_creative_matches_by_text",
            lambda _n, _t, _cs, limit=2: [(existing, 0.90)][:limit],
        )
        monkeypatch.setattr(pipeline, "measure_pair", _measure(0.99))
        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "master-gated", None, "master-gated",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        # 即便视频测量会对齐 0.99，总闸关闭时也不测量、不归入
        assert creative.id != existing.id
        assert _cluster_logs(db_session, existing.id) == []


class TestCompetitorIsolation:
    """竞品参考隔离（Creative Lab）：

    - 带 competitor-reference 标签的 asset 永远独立成族：跳过匹配直接新建，
      不进任何已有家族；
    - 自有 asset 的候选族排除含竞品参考 variant 的家族，竞品家族不污染
      自有素材的归入判定。

    时序保证：sticky 标签在 /lab/references 请求内写入，worker 之后异步
    跑分析管线时必能读到（重分析由 _set_tags_preserving_sources 保留）。
    """

    @staticmethod
    def _tag_competitor(db: Session, asset_id: str) -> None:
        TagRepository(db).set_asset_tags(asset_id, ["competitor-reference"])

    def test_competitor_asset_creates_own_family(self, db_session: Session) -> None:
        owned = _creative_with_video(db_session, name="shared-name-family")
        asset = _new_asset(db_session)
        self._tag_competitor(db_session, asset.id)

        # 名字/文本与自有家族完全一致——不做隔离的话文本分 1.0 必自动归入
        creative, previous = _cluster(
            db_session, asset, "shared-name-family", None, "shared-name-family"
        )

        assert creative.id != owned.id
        assert previous is None
        variant = VariantRepository(db_session).get_by_asset(asset.id)
        assert variant is not None and variant.creative_id == creative.id
        # 自有家族未被污染：仍只有原来 1 个 variant，无自动归入日志
        assert len(VariantRepository(db_session).list_by_creative(owned.id)) == 1
        assert _cluster_logs(db_session, owned.id) == []

    def test_owned_asset_excludes_competitor_family(
        self, db_session: Session
    ) -> None:
        competitor = _creative_with_video(db_session, name="comp-lookalike-family")
        comp_variant = VariantRepository(db_session).list_by_creative(competitor.id)[0]
        self._tag_competitor(db_session, comp_variant.asset_id)

        asset = _new_asset(db_session)
        # 文本与竞品家族完全一致——候选不排除的话必自动归入竞品家族
        creative, _ = _cluster(
            db_session, asset, "comp-lookalike-family", None, "comp-lookalike-family"
        )

        assert creative.id != competitor.id
        # 竞品家族未被混入自有素材
        members = VariantRepository(db_session).list_by_creative(competitor.id)
        assert [v.id for v in members] == [comp_variant.id]
        assert _cluster_logs(db_session, competitor.id) == []

    def test_owned_asset_still_attaches_to_owned_family(
        self, db_session: Session
    ) -> None:
        # 竞品家族文本分更高（1.0），自有家族 0.75：不排除竞品时新素材会
        # 错归竞品家族；排除后正常归入自有家族（隔离不破坏正常 attach）
        competitor = _creative_with_video(db_session, name="iso-target-family")
        comp_variant = VariantRepository(db_session).list_by_creative(competitor.id)[0]
        self._tag_competitor(db_session, comp_variant.asset_id)
        owned = _creative_with_video(db_session, name="iso-target-family-extended")

        asset = _new_asset(db_session)
        creative, _ = _cluster(
            db_session, asset, "iso-target-family", None, "iso-target-family"
        )

        assert creative.id == owned.id
        assert _cluster_logs(db_session, competitor.id) == []


class TestMarketKeyFastPath:
    """H0 多市场同名直通：去市场前缀同名直接挂入母创意，遵守全部安全边界。"""

    def test_market_key_attaches_despite_zero_text_similarity(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = Creative(
            id=str(uuid.uuid4()), name="alpha-en-concept", representative_text="alpha"
        )
        existing_asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_EN-260104-hero-run-v1.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([existing, existing_asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=existing.id,
                asset_id=existing_asset.id,
                name="KS_EN-260104-hero-run-v1",
            )
        )
        db_session.flush()

        def _forbidden_measure(_a: str, _b: str):  # noqa: ANN202
            raise AssertionError("market_key 直通不应触发完整视频帧对齐测量")

        monkeypatch.setattr(pipeline, "measure_pair", _forbidden_measure)
        incoming = _new_asset(db_session, filename="KS_KR-260104-hero-run-v1.mp4")
        creative, _ = _cluster(
            db_session,
            incoming,
            "totally-unrelated-korean-title",
            None,
            "unrelated korean text",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id == existing.id
        logs = _cluster_logs(db_session, existing.id)
        assert len(logs) == 1
        assert "多市场同名直通" in logs[0].new_value

    def test_market_key_requires_prefix_on_at_least_one_side(
        self, db_session: Session
    ) -> None:
        existing = Creative(
            id=str(uuid.uuid4()), name="plain-a", representative_text="plain a"
        )
        existing_asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="generic-video-01.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([existing, existing_asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=existing.id,
                asset_id=existing_asset.id,
                name="generic-video-01",
            )
        )
        db_session.flush()

        incoming = _new_asset(db_session, filename="generic-video-01.mp4")
        creative, _ = _cluster(
            db_session, incoming, "completely-different", None, "completely different"
        )
        assert creative.id != existing.id

    def test_market_key_respects_cluster_gate(self, db_session: Session) -> None:
        SettingsRepository(db_session).set("judge_auto_enabled:cluster", "false")
        existing = Creative(
            id=str(uuid.uuid4()), name="gated-en", representative_text="gated"
        )
        existing_asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_EN-gated-promo.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([existing, existing_asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=existing.id,
                asset_id=existing_asset.id,
                name="KS_EN-gated-promo",
            )
        )
        db_session.flush()

        incoming = _new_asset(db_session, filename="KS_KR-gated-promo.mp4")
        creative, _ = _cluster(
            db_session, incoming, "different", None, "different"
        )
        assert creative.id != existing.id

    def test_market_key_respects_split_ruling(self, db_session: Session) -> None:
        from app.models import SplitRuling

        existing = Creative(
            id=str(uuid.uuid4()), name="concept-en", representative_text="en"
        )
        existing_asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_EN-ruled-pair.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([existing, existing_asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=existing.id,
                asset_id=existing_asset.id,
                name="KS_EN-ruled-pair",
            )
        )
        low, high = sorted(("concept-en", "concept-kr"))
        db_session.add(
            SplitRuling(name_a=low, name_b=high, reason="人工裁决拆分")
        )
        db_session.flush()

        incoming = _new_asset(db_session, filename="KS_KR-ruled-pair.mp4")
        creative, _ = _cluster(
            db_session, incoming, "concept-kr", None, "kr"
        )
        assert creative.id != existing.id

    def test_market_key_vetoed_by_extreme_duration_mismatch(
        self, db_session: Session, tmp_path: Path, monkeypatch
    ) -> None:
        existing = Creative(
            id=str(uuid.uuid4()), name="dur-en", representative_text="en"
        )
        existing_asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_EN-dur-check.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([existing, existing_asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=existing.id,
                asset_id=existing_asset.id,
                name="KS_EN-dur-check",
            )
        )
        db_session.flush()

        def _fake_probe(path: str) -> VideoMeta:
            return _meta(duration=10.0 if "new.mp4" in path else 45.0)

        monkeypatch.setattr(pipeline, "probe_metadata", _fake_probe)
        incoming = _new_asset(db_session, filename="KS_KR-dur-check.mp4")
        creative, _ = _cluster(
            db_session,
            incoming,
            "unrelated-kr",
            None,
            "unrelated kr",
            settings=_settings(tmp_path),
            storage=_FakeStorage(_settings(tmp_path)),
            local_video=_local_video(tmp_path),
        )
        assert creative.id != existing.id
