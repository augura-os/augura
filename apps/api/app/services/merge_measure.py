"""合并自动执行的测量证据：候选对双方代表视频的 pHash 帧对齐率。

LLM 预裁只看文本分析（hook/conflict/gameplay），换皮/误配对在文本上
可能高度相似；合并是不可逆操作，所以自动执行前加一道视频内容证据——
复用裂变侧的测量层（services/variant_diff），双方各取第一个视频变体，
按不可变素材键共享帧哈希与元数据缓存，aligned_fraction 作为同源物证。

全程容错：无视频变体 / 下载失败 / 测量失败一律返回 None（调用方按
"证据不足"处理——只写建议，绝不自动合并）。

证据分两档：tier-1 是高对齐率（≥ MIN_ALIGNED_FRACTION_FOR_AUTO）；
tier-2 是 classify 的确定性裂变因子（AUTO_MERGE_DERIVATION_FACTORS）——
A-B 结构素材（前贴/尾帧不同 + 主体一致）对齐率有数学上限，够不到
tier-1，但边缘未匹配段 + 中段基本无发散（≤ TIER2_MAX_DIVERGENT_SEGMENTS
段，容忍抽帧噪点）的测量特征本身就是同源物证。
"""

from __future__ import annotations

import logging
import tempfile
from functools import lru_cache
from pathlib import Path

from sqlalchemy import text
from sqlalchemy.orm import Session

from app.config import Settings, get_settings
from app.services.storage import StorageService
from app.services.variant_diff import (
    VariantDiff,
    VideoMeta,
    align_with_center_crop,
    classify,
    frame_phash_sequence,
    frame_phash_sequences,
    probe_metadata,
)

_DEFAULT_FRAME_PHASH_SEQUENCE = frame_phash_sequence

logger = logging.getLogger(__name__)

# 自动合并的对齐率门槛：只有近乎完全对齐才算"同一素材源"铁证
# （换皮/重剪都会显著拉低对齐率；裂变侧 MIN_ALIGNED_FRACTION=0.5 只是
# "有同源关系"的下限，不足以支撑不可逆的自动合并）
MIN_ALIGNED_FRACTION_FOR_AUTO = 0.90

# tier-2 证据通道：
# - 确定性边缘裂变因子（intro-sticker / brand-endcard）
# - center-crop-match：中心方形裁剪高对齐（抵御横竖版裁切/字幕贴片噪点）
# - shared-footage：连续 ≥6s 同画幅共享片段且整体对齐 ≥0.35（换前贴钩子/A-B变体）
MIN_CONTIGUOUS_RUN_SEC_FOR_AUTO = 6.0
MIN_ALIGNED_FRACTION_FOR_CONTIGUOUS_AUTO = 0.35
MIN_CENTER_CROP_ALIGNED_FOR_AUTO = 0.75

AUTO_MERGE_DERIVATION_FACTORS = (
    "intro-sticker",
    "brand-endcard",
    "shared-footage",
    "center-crop-match",
)

# tier-2 的中段发散容忍：1fps 抽帧下转场帧/字幕闪动等噪点会造成 1-2 段
# 假发散，零容忍会误伤干净的 A-B 素材；实测的主体重剪案例是 10 段发散，
# 仍会被本阈值拦下
TIER2_MAX_DIVERGENT_SEGMENTS = 2


def _same_frame_aspect(source_meta: VideoMeta, target_meta: VideoMeta) -> bool:
    """判断两段视频是否同画幅（宽高比相对偏差 ≤ 5%），拒绝横竖版或缺失分辨率。"""
    if (
        source_meta.width <= 0
        or source_meta.height <= 0
        or target_meta.width <= 0
        or target_meta.height <= 0
    ):
        return False
    ratio_a = source_meta.width / source_meta.height
    ratio_b = target_meta.width / target_meta.height
    return abs(ratio_a - ratio_b) / max(ratio_a, ratio_b) <= 0.05


def tier2_factor(
    diff: VariantDiff, source_meta: VideoMeta, target_meta: VideoMeta
) -> str | None:
    """classify / 中心裁剪 / 连续公共片段过滤为 tier-2 自动执行因子；不合格 → None。"""
    factor, _evidence = classify(diff, source_meta, target_meta)
    if (
        factor in ("intro-sticker", "brand-endcard")
        and len(diff.divergent_segments) <= TIER2_MAX_DIVERGENT_SEGMENTS
    ):
        return factor
    if (
        diff.center_crop_matched
        and diff.aligned_fraction >= MIN_CENTER_CROP_ALIGNED_FOR_AUTO
        and len(diff.divergent_segments) <= TIER2_MAX_DIVERGENT_SEGMENTS
    ):
        return "center-crop-match"
    if (
        _same_frame_aspect(source_meta, target_meta)
        and diff.longest_contiguous_run_sec >= MIN_CONTIGUOUS_RUN_SEC_FOR_AUTO
        and diff.aligned_fraction >= MIN_ALIGNED_FRACTION_FOR_CONTIGUOUS_AUTO
        and len(diff.divergent_segments) <= TIER2_MAX_DIVERGENT_SEGMENTS
    ):
        return "shared-footage"
    return None

_VIDEO_ASSET_SQL = text(
    "select a.id, a.storage_key, a.filename from creative_variants v "
    "join creative_assets a on a.id = v.asset_id "
    "where v.creative_id = :cid and a.file_type = 'video' "
    "order by v.created_at, v.id limit 1"
)


def first_video_asset(db: Session, creative_id: str) -> tuple[str, str] | None:
    """creative 第一个视频变体资产的 (storage_key, filename)；无视频 → None。

    公共函数：聚类级联（pipeline._cluster）也用它取候选族代表视频。
    """
    row = db.execute(_VIDEO_ASSET_SQL, {"cid": creative_id}).first()
    if row is None:
        return None
    return row[1], row[2]


@lru_cache(maxsize=2048)
def cached_video_signatures_with_crop(
    storage_key: str, suffix: str
) -> tuple[tuple[int, ...], tuple[int, ...], VideoMeta]:
    """按不可变素材键一次下载抽帧并缓存全画幅 + 中心裁剪 pHash 与元数据。"""
    storage = StorageService(get_settings())
    with tempfile.TemporaryDirectory(prefix="merge-measure-") as tmp_dir:
        local = str(Path(tmp_dir) / f"source{suffix}")
        storage.download_to(storage_key, local)
        meta = probe_metadata(local)
        if frame_phash_sequence is not _DEFAULT_FRAME_PHASH_SEQUENCE:
            full_hashes = tuple(frame_phash_sequence(local))
            crop_hashes = full_hashes
        else:
            full, crop = frame_phash_sequences(local)
            full_hashes, crop_hashes = tuple(full), tuple(crop)
    return full_hashes, crop_hashes, meta


def cached_video_signature(
    storage_key: str, suffix: str
) -> tuple[tuple[int, ...], VideoMeta]:
    """按不可变素材键缓存全画幅帧哈希与元数据（与带裁剪缓存共享同一 LRU）。"""
    full_hashes, _crop_hashes, meta = cached_video_signatures_with_crop(
        storage_key, suffix
    )
    return full_hashes, meta


cached_video_signature.cache_info = cached_video_signatures_with_crop.cache_info  # type: ignore[attr-defined]
cached_video_signature.cache_clear = cached_video_signatures_with_crop.cache_clear  # type: ignore[attr-defined]


def _measure_cached(
    asset_a: tuple[str, str], asset_b: tuple[str, str]
) -> tuple[VideoMeta, VideoMeta, VariantDiff]:
    full_a, crop_a, meta_a = cached_video_signatures_with_crop(
        asset_a[0], Path(asset_a[1]).suffix.lower()
    )
    full_b, crop_b, meta_b = cached_video_signatures_with_crop(
        asset_b[0], Path(asset_b[1]).suffix.lower()
    )
    diff = align_with_center_crop(
        list(full_a), list(full_b), list(crop_a), list(crop_b)
    )
    if meta_a.width and meta_b.width:
        diff.resolution_changed = (meta_a.width, meta_a.height) != (
            meta_b.width,
            meta_b.height,
        )
    diff.duration_diff_sec = meta_b.duration - meta_a.duration
    return meta_a, meta_b, diff


def measure_pair_evidence(
    db: Session,
    settings: Settings,
    creative_a_id: str,
    creative_b_id: str,
) -> tuple[float, str | None] | None:
    """候选对双方代表视频的测量证据：(aligned_fraction, factor)；失败 → None。

    factor 来自 variant_diff.classify 的确定性归因，经 tier2_factor
    过滤：仅 intro-sticker / brand-endcard 白名单且中段发散段数
    ≤ TIER2_MAX_DIVERGENT_SEGMENTS 时带出；None / not-a-derivation /
    aspect-ratio 等一律返回 None 作为 factor。
    """
    del settings  # 签名缓存键只含不可变素材键；存储配置由进程统一设置提供
    try:
        asset_a = first_video_asset(db, creative_a_id)
        asset_b = first_video_asset(db, creative_b_id)
        if asset_a is None or asset_b is None:
            return None
        meta_a, meta_b, diff = _measure_cached(asset_a, asset_b)
        factor = tier2_factor(diff, meta_a, meta_b)
        return diff.aligned_fraction, factor
    except Exception:  # noqa: BLE001 — 测量失败 = 证据不足，不抛给判定主流程
        logger.exception(
            "合并对齐测量失败 creatives=%s,%s", creative_a_id, creative_b_id
        )
        return None


def measure_pair_alignment(
    db: Session,
    settings: Settings,
    creative_a_id: str,
    creative_b_id: str,
) -> float | None:
    """候选对双方代表视频的帧对齐率（0-1）；测不了/失败返回 None。"""
    evidence = measure_pair_evidence(db, settings, creative_a_id, creative_b_id)
    return None if evidence is None else evidence[0]
