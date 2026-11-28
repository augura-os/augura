"""漏合并扫描：四路召回 + 双证据判定 + 传递闭包（安全网补洞）。

现有 merge_candidate_items 只覆盖「同文件名去市场前缀」和「文本边界带
0.20-0.34」两种召回，猪三兄弟式漏网（skinny-pigs ↔ pig-slaughterhouse
文本分 0.10，从未浮出）证明安全网有洞。本扫描器把召回做全——四路并集
（任一命中即召回），两两 creative 对：

1. 文本带内：review 的过滤相似度（名称 0.6 + 代表文本 0.4）∈ [0.20, 0.34)
2. 分析文本：双方 hook+gameplay 拼接的 token Jaccard ≥ 0.25
3. 视觉签名：双方代表视频的帧 pHash 集合交集率（Hamming ≤10 视为同帧，
   交集 / 较小集合）≥ 0.3——共享实拍片段的物证
4. 向量近邻：representative_embedding 余弦 top-k（k=EMBEDDING_RECALL_TOP_K）
   ——shadow-only：只进候选并集让 LLM 判定，永不接管 attach（E2）

排除：已有裁决（split_rulings / case-rulings）、观察对、已归档 creative；
同 DNA 不排除（DNA 是玩法模式，不是 Creative 身份）。判定沿用
merge_judge 双卡 + 规则匹配；双证据齐（same_variant_family + 视频物证：
pHash 对齐 ≥0.90 或 classify 确定性裂变因子 intro-sticker / brand-endcard）
且 merge_auto_enabled + judge_auto_allowed(merge_pair) 开才自动合并
（merge_ops），否则写收件箱建议（reason 带召回证据）。

幂等：upsert 唯一约束 + 已合并的creative不再成对。挂载点：上传管线
run_post_analysis（新 creative vs 全部，O(N)）、merge_ops 合并成功后
局部重扫（传递闭包）、批量脚本全量重扫。
"""

from __future__ import annotations

import logging
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Sequence

from sqlalchemy import select, text
from sqlalchemy.orm import Session

from app.config import Settings
from app.models import Creative, JudgeSuggestion, SplitRuling
from app.repositories.settings import SettingsRepository
from app.services import markets, merge_ops
from app.services import review as review_service
from app.services.clustering import cosine_matrix
from app.services.embedding import EMBEDDING_RECALL_TOP_K
from app.services.fingerprint_card import SharedCardCache
from app.services.judge_calibration import judge_auto_allowed
from app.services.judge_suggestions import delete_suggestion, upsert_suggestion
from app.services.merge_guard import find_prior_ruling
from app.services.merge_judge import PairEvidence, evidence_from_analysis, judge_pair
from app.services.merge_measure import (
    AUTO_MERGE_DERIVATION_FACTORS,
    MIN_ALIGNED_FRACTION_FOR_AUTO,
    cached_video_signature,
    first_video_asset,
    measure_pair_evidence,
)
from app.services.settings import AIConfig, resolve_ai_config, resolve_genre

_DEFAULT_JUDGE_PAIR = judge_pair

logger = logging.getLogger(__name__)

# 召回阈值
TEXT_LOW = review_service.BORDERLINE_LOW  # 0.20
TEXT_HIGH = review_service.BORDERLINE_HIGH  # 0.34
ANALYSIS_JACCARD_MIN = 0.25
VISUAL_OVERLAP_MIN = 0.3
# 帧哈希 Hamming ≤ 此值视为同帧（与 variant_diff 对齐阈值一致）
MAX_HAMMING_SAME_FRAME = 10
# 仅由向量通道召回（无文本/分析/视觉召回）且视频对齐率低于此门槛 + 无确定性
# 裂变因子时，视为 DNA 同机制不同创意的假合并团簇（anti-clique guard），不写入
# Creative 合并建议
MIN_EMBEDDING_ONLY_SUGGEST_ALIGNMENT = 0.15


@dataclass
class RecallPair:
    """一对召回的候选 creative 及四路证据分（None = 该路未命中/未测）。"""

    left: Creative
    right: Creative
    text_score: float | None = None
    analysis_score: float | None = None
    visual_score: float | None = None
    embedding_score: float | None = None

    @property
    def evidence(self) -> str:
        parts = []
        if self.text_score is not None:
            parts.append(f"文本 {self.text_score:.2f}")
        if self.analysis_score is not None:
            parts.append(f"分析 {self.analysis_score:.2f}")
        if self.visual_score is not None:
            parts.append(f"视觉 {self.visual_score:.2f}")
        if self.embedding_score is not None:
            parts.append(f"向量 {self.embedding_score:.2f}")
        return " / ".join(parts)


@dataclass
class ScanStats:
    recalled: int = 0
    judged_merge: int = 0
    judged_split: int = 0
    no_ruling: int = 0
    merged: int = 0
    suggested: int = 0
    suppressed_embedding_only: int = 0
    orphans_cleaned: int = 0
    skipped_pairs: list[str] = field(default_factory=list)


def _is_embedding_only_recall(pair: RecallPair) -> bool:
    """仅命中第 4 路向量近邻、未命中文本/分析/视觉任一通道。"""
    return (
        pair.text_score is None
        and pair.analysis_score is None
        and pair.visual_score is None
        and pair.embedding_score is not None
    )


def _analysis_texts(db: Session) -> dict[str, str]:
    """creative_id → 首个分析的 hook+gameplay 拼接文本（召回打分的口径，
    阈值按此文本调过，勿混入其他字段）。"""
    rows = db.execute(
        text(
            "select v.creative_id, a.hook, a.gameplay from analysis_results a "
            "join creative_variants v on v.asset_id = a.asset_id "
            "order by a.created_at"
        )
    ).fetchall()
    texts: dict[str, str] = {}
    for creative_id, hook, gameplay in rows:
        if creative_id not in texts:
            texts[creative_id] = f"{hook or ''} {gameplay or ''}"
    return texts


def _analysis_evidence(db: Session) -> dict[str, PairEvidence]:
    """creative_id → 首个分析的三视角证据（merge-judge-v2）。"""
    rows = db.execute(
        text(
            "select v.creative_id, a.summary, a.hook, a.conflict, a.gameplay, "
            "a.reward, a.characters, a.environment, a.emotion, a.tags, "
            "a.variant_factors from analysis_results a "
            "join creative_variants v on v.asset_id = a.asset_id "
            "order by a.created_at"
        )
    ).fetchall()
    evidence: dict[str, PairEvidence] = {}
    for row in rows:
        creative_id = row[0]
        if creative_id not in evidence:
            keys = (
                "summary", "hook", "conflict", "gameplay", "reward",
                "characters", "environment", "emotion", "tags", "variant_factors",
            )
            evidence[creative_id] = evidence_from_analysis(
                dict(zip(keys, row[1:], strict=True))
            )
    return evidence


def _visual_signatures(
    db: Session,
    settings: Settings,
    creative_ids: Sequence[str],
    emit: Callable[[str], None],
) -> dict[str, list[int]]:
    """每个 creative 代表视频的帧 pHash 序列；无视频/失败的不进字典。

    进程内 LRU 缓存不写库，与自动测量共用下载和抽帧结果；失败不缓存。
    """
    del settings  # 缓存键只含不可变素材键；存储配置由进程统一设置提供
    before = cached_video_signature.cache_info()
    signatures: dict[str, list[int]] = {}
    for creative_id in creative_ids:
        asset = first_video_asset(db, creative_id)
        if asset is None:
            continue
        storage_key, filename = asset
        try:
            signature, _meta = cached_video_signature(
                storage_key, Path(filename).suffix.lower()
            )
            signatures[creative_id] = list(signature)
        except Exception as exc:  # noqa: BLE001 — 单族失败不影响整轮扫描
            logger.warning("视觉签名失败 creative=%s: %s", creative_id, exc)
            emit(f"!! 视觉签名失败：{creative_id[:8]} {exc}")
    after = cached_video_signature.cache_info()
    logger.info(
        "视觉签名：本轮缓存命中 %d，新计算 %d（缓存 %d/%d）",
        after.hits - before.hits,
        after.misses - before.misses,
        after.currsize,
        after.maxsize,
    )
    return signatures


def visual_overlap(source: list[int], target: list[int]) -> float:
    """两个帧哈希集合的交集率：|互相有同帧（Hamming≤10）的元素| / 较小集合。"""
    if not source or not target:
        return 0.0
    smaller, larger = (
        (source, target) if len(source) <= len(target) else (target, source)
    )
    hits = sum(
        1
        for frame in smaller
        if any(
            (frame ^ other).bit_count() <= MAX_HAMMING_SAME_FRAME
            for other in larger
        )
    )
    return hits / len(smaller)


def _excluded_pairs(db: Session, creatives: Sequence[Creative]) -> set[frozenset]:
    """裁决（split_rulings 表）+ 观察对 → 永不召回的 creative id 对。

    DNA 是玩法模式层，不是 Creative 身份；同 DNA 不排除变体合并。
    """
    id_by_name = {c.name: c.id for c in creatives}
    excluded: set[frozenset] = set()
    for ruling in db.scalars(select(SplitRuling)).all():
        left, right = id_by_name.get(ruling.name_a), id_by_name.get(ruling.name_b)
        if left and right:
            excluded.add(frozenset((left, right)))
    excluded |= review_service._observation_pair_refs()
    return excluded


def _embedding_topk_recall(
    creatives: Sequence[Creative],
    pairs: Sequence[tuple[Creative, Creative]],
    excluded: set[frozenset],
) -> list[tuple[Creative, Creative, float]]:
    """向量近邻通道（E2，shadow-only）：每个 creative 按 representative_embedding
    余弦取 top-k（k=EMBEDDING_RECALL_TOP_K）近邻，命中对 → (left, right, 余弦分)。

    不用全局阈值（E0 实测：bge 分布压缩在 [0.6,1.0]，阈值跨模型不可移植，
    能排序就别用阈值）。只认 ``pairs`` 里的候选（scoped 模式只扫 anchor 相关
    对）且尊重与其他通道一致的排除（已裁决/观察对/case-rulings）。
    """
    embedded = [c for c in creatives if c.representative_embedding]
    if len(embedded) < 2:
        return []
    matrix = cosine_matrix([c.representative_embedding for c in embedded])
    pair_by_key = {frozenset((left.id, right.id)): (left, right) for left, right in pairs}
    hits: dict[frozenset, float] = {}
    for i, left in enumerate(embedded):
        row = matrix[i]
        ranked = sorted(
            (j for j in range(len(embedded)) if j != i and row[j] > 0.0),
            key=lambda j: row[j],
            reverse=True,
        )[:EMBEDDING_RECALL_TOP_K]
        for j in ranked:
            right = embedded[j]
            key = frozenset((left.id, right.id))
            if key in excluded or key not in pair_by_key:
                continue
            if find_prior_ruling(left.name, right.name) is not None:
                continue  # case-rulings 既定拆分裁决
            hits[key] = max(row[j], hits.get(key, 0.0))
    return [(*pair_by_key[key], score) for key, score in hits.items()]


def recall_pairs(
    db: Session,
    settings: Settings,
    *,
    creative_id: str | None = None,
    include_visual: bool = True,
    emit: Callable[[str], None] = lambda _msg: None,
) -> list[RecallPair]:
    """四路召回并集。``creative_id`` 给了就只扫它 vs 全部（O(N)，上传/
    合并后的局部重扫）；不给则全量两两。排除已裁决/观察对/已归档。
    """
    stmt = (
        select(Creative)
        .where(Creative.lifecycle_state != "archived")
        .order_by(Creative.name)
    )
    creatives = list(db.scalars(stmt))
    excluded = _excluded_pairs(db, creatives)
    generic_tokens = markets.resolve_generic_tokens(db)
    analysis_texts = _analysis_texts(db)

    def text_score(a: Creative, b: Creative) -> float:
        # 名字只占 0.3（前贴钩子锚定偏差，10-21 盘点约 40% 名字钩子词主导）；
        # 玩法本体看 representative_text；边界带阈值由 B2 回测重新校准
        return 0.3 * review_service._filtered_similarity(
            a.name, b.name, generic_tokens
        ) + 0.7 * review_service._filtered_similarity(
            a.representative_text or a.name,
            b.representative_text or b.name,
            generic_tokens,
        )

    def analysis_score(a: Creative, b: Creative) -> float:
        text_a, text_b = analysis_texts.get(a.id, ""), analysis_texts.get(b.id, "")
        tokens_a = review_service._signal_tokens(text_a, generic_tokens)
        tokens_b = review_service._signal_tokens(text_b, generic_tokens)
        if not tokens_a or not tokens_b:
            return 0.0
        return len(tokens_a & tokens_b) / len(tokens_a | tokens_b)

    # 候选对：scoped 时 (creative_id, 其他全部)，否则全量两两
    if creative_id is not None:
        anchor = next((c for c in creatives if c.id == creative_id), None)
        if anchor is None:
            return []
        pairs = [(anchor, c) for c in creatives if c.id != anchor.id]
    else:
        pairs = [
            (a, b)
            for index, a in enumerate(creatives)
            for b in creatives[index + 1 :]
        ]

    recalled: dict[frozenset, RecallPair] = {}
    for left, right in pairs:
        if frozenset((left.id, right.id)) in excluded:
            continue
        if find_prior_ruling(left.name, right.name) is not None:
            continue  # case-rulings 既定拆分裁决
        pair = RecallPair(left=left, right=right)
        score = text_score(left, right)
        if TEXT_LOW <= score < TEXT_HIGH:
            pair.text_score = score
        a_score = analysis_score(left, right)
        if a_score >= ANALYSIS_JACCARD_MIN:
            pair.analysis_score = a_score
        if pair.text_score is not None or pair.analysis_score is not None:
            recalled[frozenset((left.id, right.id))] = pair

    if include_visual and pairs:
        signatures = _visual_signatures(
            db, settings, [c.id for c in creatives], emit
        )
        for left, right in pairs:
            key = frozenset((left.id, right.id))
            if key in excluded:
                continue
            sig_a = signatures.get(left.id)
            sig_b = signatures.get(right.id)
            if not sig_a or not sig_b:
                continue
            overlap = visual_overlap(sig_a, sig_b)
            if overlap >= VISUAL_OVERLAP_MIN:
                pair = recalled.get(key)
                if pair is None:
                    pair = RecallPair(left=left, right=right)
                    recalled[key] = pair
                pair.visual_score = overlap

    # 第 4 路：向量近邻 top-k 并集（shadow-only：只进候选池让 LLM 判定）
    for left, right, score in _embedding_topk_recall(creatives, pairs, excluded):
        key = frozenset((left.id, right.id))
        pair = recalled.get(key)
        if pair is None:
            pair = RecallPair(left=left, right=right)
            recalled[key] = pair
        pair.embedding_score = score
    return list(recalled.values())


def cleanup_orphan_merge_suggestions(db: Session) -> int:
    """清掉 left/right 任一 creative 已不存在的 merge_pair 建议（脏数据）。"""
    creative_ids = set(db.scalars(select(Creative.id)).all())
    orphans = 0
    for row in db.scalars(
        select(JudgeSuggestion).where(JudgeSuggestion.kind == "merge_pair")
    ).all():
        if row.left_id not in creative_ids or (
            row.right_id is not None and row.right_id not in creative_ids
        ):
            db.delete(row)
            orphans += 1
    if orphans:
        db.flush()
    return orphans


def scan_missed_merges(
    db: Session,
    settings: Settings,
    config: AIConfig | None,
    *,
    creative_id: str | None = None,
    dry_run: bool = False,
    recall_only: bool = False,
    emit: Callable[[str], None] = print,
    commit: bool = False,
) -> ScanStats:
    """扫描主流程：召回 → 判定 → 出件（自动合并或收件箱建议）。

    事务边界（F3 纪律：LLM 调用绝不跨未提交写）：commit=True 时每对
    判定写完（建议 upsert / 自动合并 + 建议清理）立即提交，收尾再统一
    提交一次（覆盖孤儿清理等零散写入）——上传管线与周期巩固走这条；
    commit=False（默认）不写 commit，事务边界归调用方（批量脚本末尾
    统一 commit）。dry_run 只打印；recall_only 连 LLM 判定都跳过
    （纯召回体检）。
    """
    stats = ScanStats()
    stats.orphans_cleaned = 0 if dry_run else cleanup_orphan_merge_suggestions(db)

    pairs = recall_pairs(
        db, settings, creative_id=creative_id,
        include_visual=True, emit=emit,
    )
    stats.recalled = len(pairs)
    auto_merge = (
        not dry_run
        # 总闸 AND 类别闸（merge_pair）：刹车踩下后本扫描不再自动执行
        and judge_auto_allowed(db, "merge_pair")
        and (SettingsRepository(db).get("merge_auto_enabled") or "true") != "false"  # 默认开
    )

    analysis_evidence = _analysis_evidence(db)
    project_genre = resolve_genre(db)
    card_cache: dict = SharedCardCache()  # 批次内 + 跨任务有效卡片缓存
    alive = set(db.scalars(select(Creative.id)).all())
    for pair in pairs:
        # 前面的自动合并可能已经吃掉其中一方（传递闭包链式合并）——跳过
        if pair.left.id not in alive or pair.right.id not in alive:
            stats.skipped_pairs.append(f"{pair.left.name} ↔ {pair.right.name}")
            continue
        title = f"{pair.left.name[:36]} ↔ {pair.right.name[:36]}"
        emit(f"recall {title}（{pair.evidence}）")
        if recall_only:
            continue
        # 缺分析的 creative 给空证据：judge_pair 内所有视角弃权 → 自然灰区
        evidence_a = analysis_evidence.get(pair.left.id) or PairEvidence()
        evidence_b = analysis_evidence.get(pair.right.id) or PairEvidence()
        if judge_pair is _DEFAULT_JUDGE_PAIR:
            judgement = judge_pair(
                config,
                evidence_a=evidence_a,
                evidence_b=evidence_b,
                card_cache=card_cache,
                project_genre=project_genre,
            )
        else:
            judgement = judge_pair(
                config,
                evidence_a=evidence_a,
                evidence_b=evidence_b,
                card_cache=card_cache,
            )
        if judgement is None:
            stats.no_ruling += 1
            emit("       判定: 无（LLM 不可用、打卡失败或骨架库外新结构）")
            continue
        if not judgement.same_creative:
            stats.judged_split += 1
            emit(
                f"       判定: {judgement.relation} ({judgement.votes} 视角) "
                f":: {judgement.reason[:40]}"
            )
            if not dry_run:
                upsert_suggestion(
                    db, kind="merge_pair", left_id=pair.left.id,
                    right_id=pair.right.id, verdict="split",
                    votes=judgement.votes,
                    reason=f"{judgement.reason}（{pair.evidence}）",
                    reason_params=judgement.reason_params(),
                )
                stats.suggested += 1
                if commit:
                    db.commit()  # 对级短事务：下一对的 LLM 不跨本对未提交写
            continue
        stats.judged_merge += 1
        alignment: float | None = None
        factor: str | None = None
        is_embedding_only = _is_embedding_only_recall(pair)
        # v4 的 same_creative 已要求双卡完整且代码规则判同；
        # 仅当需要自动执行门禁检查或需要抑制纯向量低视觉重合假阳性时才测视频证据。
        if auto_merge or is_embedding_only:
            evidence_pair = measure_pair_evidence(
                db, settings, pair.left.id, pair.right.id
            )
            if evidence_pair is not None:
                alignment, factor = evidence_pair
        # 视频物证二选一：tier-1 高对齐率，或 tier-2 确定性裂变因子
        # （A-B 结构对齐率有数学上限，见 merge_measure 常量注释）
        evidence_channel: str | None = None
        if alignment is not None and alignment >= MIN_ALIGNED_FRACTION_FOR_AUTO:
            evidence_channel = (
                f"对齐 {alignment:.0%} ≥ {MIN_ALIGNED_FRACTION_FOR_AUTO:.0%}"
            )
        elif factor in AUTO_MERGE_DERIVATION_FACTORS:
            evidence_channel = (
                f"裂变因子 {factor}（对齐 {alignment:.0%}）"
            )
        if auto_merge and evidence_channel is not None:
            try:
                merge_ops.merge_creatives(
                    db, settings, pair.right.id, pair.left.id,
                    auto=True, commit=False, evidence=evidence_channel,
                )
            except merge_ops.MergeBlocked as exc:
                emit(f"       blocked: {exc}")
            else:
                stats.merged += 1
                alive.discard(pair.right.id)  # source 已被并入 left
                delete_suggestion(
                    db, kind="merge_pair",
                    left_id=pair.left.id, right_id=pair.right.id,
                )
                delete_suggestion(
                    db, kind="merge_pair",
                    left_id=pair.right.id, right_id=pair.left.id,
                )
                emit(f"       判定: 自动合并（{evidence_channel}）")
                if commit:
                    db.commit()  # 对级短事务：合并结果立即落库释放行锁
                continue
        if (
            is_embedding_only
            and alignment is not None
            and alignment < MIN_EMBEDDING_ONLY_SUGGEST_ALIGNMENT
            and factor is None
        ):
            stats.suppressed_embedding_only += 1
            if not dry_run:
                delete_suggestion(
                    db, kind="merge_pair",
                    left_id=pair.left.id, right_id=pair.right.id,
                )
                delete_suggestion(
                    db, kind="merge_pair",
                    left_id=pair.right.id, right_id=pair.left.id,
                )
                if commit:
                    db.commit()
            emit(
                f"       判定: 抑制纯向量低视觉重合候选（对齐 {alignment:.0%}）"
            )
            continue
        if not dry_run:
            upsert_suggestion(
                db, kind="merge_pair", left_id=pair.left.id,
                right_id=pair.right.id, verdict="merge",
                votes=judgement.votes,
                reason=f"{judgement.reason}（{pair.evidence}）",
                reason_params=judgement.reason_params(),
            )
            stats.suggested += 1
            if commit:
                db.commit()  # 对级短事务：同上
        emit(f"       判定: merge ({judgement.votes} 视角) → 建议")
    if commit:
        db.commit()  # 收尾：孤儿清理等零散写入（零召回对时也要落库）
    return stats


def _is_embedding_only_suggestion_reason(reason: str) -> bool:
    """历史 scanner_recall 建议若仅由向量通道召回（含 向量 且无 文本/分析/视觉）。"""
    if "（向量 " not in reason:
        return False
    return not any(token in reason for token in ("文本 ", "分析 ", "视觉 "))


def prune_zero_visual_embedding_suggestions(
    db: Session, settings: Settings
) -> int:
    """清理历史纯向量召回且视频视觉低重合的 merge 假阳性建议（anti-clique 补扫）。"""
    pruned = 0
    rows = list(
        db.scalars(
            select(JudgeSuggestion).where(
                JudgeSuggestion.kind == "merge_pair",
                JudgeSuggestion.verdict == "merge",
            )
        ).all()
    )
    for row in rows:
        if not row.right_id or not _is_embedding_only_suggestion_reason(row.reason or ""):
            continue
        evidence = measure_pair_evidence(db, settings, row.left_id, row.right_id)
        if evidence is None:
            continue
        alignment, factor = evidence
        if alignment < MIN_EMBEDDING_ONLY_SUGGEST_ALIGNMENT and factor is None:
            db.delete(row)
            pruned += 1
    if pruned:
        db.flush()
    return pruned


def scan_for_creative(
    db: Session, settings: Settings, creative_id: str, *, commit: bool = True
) -> None:
    """局部重扫入口（合并后传递闭包 / 上传管线）：只扫该 creative vs 全部。

    自行 resolve AI 配置；失败静默。commit 穿透给 scan_missed_merges：
    commit=True 对级短事务提交（默认）；commit=False 把提交留给调用方
    （merge_creatives(commit=False) 跑在调用方的事务边界里，F2 契约）。
    """
    config = resolve_ai_config(db, settings)
    stats = scan_missed_merges(
        db, settings, config, creative_id=creative_id,
        emit=lambda _msg: None, commit=commit,
    )
    logger.info(
        "局部重扫 creative=%s: 召回 %d，合并 %d，建议 %d",
        creative_id, stats.recalled, stats.merged, stats.suggested,
    )
