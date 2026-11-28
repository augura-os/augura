"""Human review queue (GET /review/queue).

Surfaces everything that needs a human ruling, so nothing the AI processed
silently waits to be found by scrolling the graph (design: GPT dialogue
workflow vol.7 "AI Review Queue"; boundary-rules §6 low-confidence badge).
Computed on read like the recommendation engine — pure read, never writes
(cleanup of stale suggestions happens on the write paths that create
them); items leave the queue once the underlying state is fixed
(assigned, merged, closed).

Four categories:
- low_confidence:    analysis confidence < 0.7
- dna_unassigned:    creatives without a DNA family
- merge_candidates:  market-pair split (same filename modulo market prefix
                     in different creatives) and borderline similarity (token
                     score in [0.20, CLUSTER_THRESHOLD) — just below the
                     auto-cluster bar, the human ruling zone)
- observation_pairs: 仅 actionable 进入默认队列；observing 在独立后台视图查询
- pending_verdicts:  裂变边待人工判定有效/无效（轻量实验复核）
- derivation_reviews: 测量层/LLM 对裂变因子的复核建议（judge_suggestions
                     kind="derivation-factor"）：疑似误链待解链、因子建议待采纳
- distribution_hints: 定性分发诊断（最新 verdict 快照的份额对比；仅建议级）
"""

from __future__ import annotations

import json
from datetime import date
from typing import TYPE_CHECKING, Sequence

from sqlalchemy import func, select, text
from sqlalchemy.orm import Session

from app.models import (
    AnalysisResult,
    Creative,
    CreativeAsset,
    CreativeVariant,
    JudgeSuggestion,
    Performance,
    SplitRuling,
)
from app.repositories.verdict_snapshots import VerdictSnapshotRepository
from app.schemas.review import (
    FamilyBootstrapHint,
    FamilyMember,
    FamilyProposal,
    ReviewItem,
    RuleKeywordProposal,
)
from app.services import family_bootstrap, markets
from app.services import recommendation as rec
from app.services.clustering import TEXT_CLUSTER_THRESHOLD

if TYPE_CHECKING:
    from app.services.creative_score import ScoreBreakdown
    from app.services.recommendation import CreativeMetrics

LOW_CONFIDENCE_THRESHOLD = 0.7
BORDERLINE_LOW = 0.20
BORDERLINE_HIGH = TEXT_CLUSTER_THRESHOLD  # 0.34
BORDERLINE_LIMIT = 20
# 分发诊断全局闸门：全库付费合计低于此值时份额无统计意义，整体静默
DISTRIBUTION_MIN_TOTAL_PAYERS = 20

def _market_key(
    filename: str, prefixes: tuple[str, ...] | None = None
) -> str:
    """Filename identity ignoring the market prefix（前缀见 services/markets）。"""
    return markets.market_key(filename, prefixes or markets.DEFAULT_MARKET_PREFIXES)


def short_label(
    filename: str, prefixes: tuple[str, ...] | None = None
) -> str:
    """Display label for a variant: market tag + the distinguishing tail.

    Filenames share a long boilerplate and differ at the end (V1/V2/B版/
    前贴类型/画幅), so the readable label is the last dash-segments:
    "KS_EN-260104-...-反复挑战重试Ai片头V1-竖.mp4" -> "EN …反复挑战重试Ai片头V1-竖".
    """
    market, stem = markets.market_tag(
        filename, prefixes or markets.DEFAULT_MARKET_PREFIXES
    )
    segments = stem.split("-")
    tail = "-".join(segments[-2:]) if len(segments) >= 2 else stem
    if len(tail) < 6 and len(segments) >= 3:
        tail = "-".join(segments[-3:])
    return f"{market} …{tail}".strip()


def low_confidence_items(db: Session) -> list[ReviewItem]:
    stmt = (
        select(AnalysisResult, CreativeAsset)
        .join(CreativeAsset, CreativeAsset.id == AnalysisResult.asset_id)
        .where(AnalysisResult.confidence < LOW_CONFIDENCE_THRESHOLD)
        .order_by(AnalysisResult.confidence)
    )
    return [
        ReviewItem(
            kind="low_confidence",
            title=asset.filename,
            # reason 保留中文旧文案作 legacy fallback；前端优先按 code 渲染
            reason=(
                f"AI 置信度 {analysis.confidence:.2f} 低于 "
                f"{LOW_CONFIDENCE_THRESHOLD}，需人工复核"
            ),
            reason_code="low_confidence",
            reason_params={
                "confidence": analysis.confidence,
                "threshold": LOW_CONFIDENCE_THRESHOLD,
            },
            asset_id=asset.id,
        )
        for analysis, asset in db.execute(stmt).all()
    ]


def dna_unassigned_items(db: Session) -> list[ReviewItem]:
    creatives = list(
        db.scalars(select(Creative).where(Creative.dna_id.is_(None)).order_by(Creative.name))
    )
    suggestions = {
        row.left_id: row
        for row in db.scalars(
            select(JudgeSuggestion).where(JudgeSuggestion.kind == "dna_assign")
        ).all()
    }
    # 建议文本实时解析：right_id 指向的家族可能改名/合并过（D15 改名后
    # 建议里还留着旧名）——展示名以当前 creative_dnas 为准，写入时的
    # verdict 字符串只作存档
    from app.models import CreativeDNA

    dna_names = {
        dna.id: f"{dna.code} {dna.name}"
        for dna in db.scalars(
            select(CreativeDNA).where(CreativeDNA.status == "active")
        ).all()
    }
    items: list[ReviewItem] = []
    for creative in creatives:
        variants = [
            v for v in db.scalars(
                select(CreativeVariant).where(CreativeVariant.creative_id == creative.id)
            )
        ]
        suggestion = suggestions.get(creative.id)
        suggestion_text = suggestion.verdict if suggestion else None
        if suggestion and suggestion.right_id in dna_names:
            suggestion_text = dna_names[suggestion.right_id]
        items.append(
            ReviewItem(
                kind="dna_unassigned",
                title=creative.name,
                # legacy fallback：旧客户端直接渲染 reason
                reason=f"未归族 DNA（{len(variants)} 个 Variant），需人工确认家族",
                reason_code="dna_unassigned",
                reason_params={"variant_count": len(variants)},
                creative_id=creative.id,
                creative_name=creative.name,
                suggestion=suggestion_text,
                suggestion_votes=suggestion.votes if suggestion else None,
                suggestion_reason=suggestion.reason if suggestion else None,
                suggested_dna_id=suggestion.right_id if suggestion else None,
            )
        )
    return items


def market_conflict_items(db: Session) -> list[ReviewItem]:
    """市场存疑：文件名前缀与 AI 分析识别的市场标签冲突（低优先级提示）。

    市场词缀是命名约定不是事实（与裂变因子的教训同类）；冲突的
    creative 不进遥测基准桶（宁可缺数据不污染基准），这里提示人工
    核对文件名。仅提示，无操作按钮。
    """
    names = {c.id: c.name for c in db.scalars(select(Creative)).all()}
    items: list[ReviewItem] = []
    for creative_id, (market, confidence) in sorted(
        markets.resolve_creative_markets(db).items(), key=lambda kv: names.get(kv[0], "")
    ):
        if confidence != "conflict":
            continue
        name = names.get(creative_id)
        if name is None:
            continue
        items.append(
            ReviewItem(
                kind="market_conflict",
                title=name,
                # legacy fallback：旧客户端直接渲染 reason
                reason=(
                    f"文件名前缀市场（{market or '无'}）与 AI 分析识别的市场标签"
                    "不一致，请核对文件名；核对前该创意不计入市场基准"
                ),
                reason_code="market_conflict",
                reason_params={"market": market or None},
                creative_id=creative_id,
                creative_name=name,
            )
        )
    return items


# 品类通用词：它们让名称相似度虚高（两条素材仅因共享 "-village-builder"
# 就压线 0.20），计算前过滤——默认值在 services/markets，可按项目配置。
def _signal_tokens(name: str, generic_tokens: set[str]) -> set[str]:
    from app.services.clustering import _tokens  # 复用 CJK bigram 逻辑

    return {token for token in _tokens(name) if token not in generic_tokens}


def _filtered_similarity(name_a: str, name_b: str, generic_tokens: set[str]) -> float:
    a, b = _signal_tokens(name_a, generic_tokens), _signal_tokens(name_b, generic_tokens)
    if not a or not b:
        return 0.0
    return len(a & b) / len(a | b)


def _observation_pair_refs() -> set[frozenset[str]]:
    """Creative-id pairs already registered as observation pairs (维持拆分).

    Neo4j 不可用时返回空集——宁可让观察对短暂回到候选列表，也不阻塞队列。
    """
    try:
        from app.config import get_settings
        from app.services import graph_sync

        pairs = graph_sync.read_similar_pairs_cached(get_settings())
        return {frozenset(pair) for pair in pairs}
    except Exception:  # noqa: BLE001
        return set()


def _is_confirmed_split(suggestion: JudgeSuggestion | None) -> bool:
    """判断 merge_pair 建议是否已由 AI 确认判异（split）：可安全折叠出主队列。"""
    if suggestion is None or suggestion.verdict != "split":
        return False
    params = suggestion.reason_params if isinstance(suggestion.reason_params, dict) else None
    recheck = params.get("recheck") if isinstance(params, dict) else None
    if isinstance(recheck, dict) and recheck.get("split_confirmed") is True:
        return True
    return suggestion.votes >= 2


def _borderline_scored_pairs(
    db: Session,
    creatives: list[Creative],
    observed: set[frozenset[str]],
    ruled: set[frozenset[str]],
    generic_tokens: set[str],
) -> list[tuple[float, Creative, Creative]]:
    """计算边界带（BORDERLINE_LOW <= score < BORDERLINE_HIGH）未结案候选对。"""
    from app.services.merge_guard import find_prior_ruling

    scored: list[tuple[float, Creative, Creative]] = []
    for index, left in enumerate(creatives):
        for right in creatives[index + 1 :]:
            if frozenset({left.id, right.id}) in observed:
                continue
            if frozenset((left.name, right.name)) in ruled:
                continue
            if find_prior_ruling(left.name, right.name) is not None:
                continue
            # 名字只占 0.3：creative_name 常有"前贴钩子锚定"偏差（10-21 盘点
            # 约 40% 名字以钩子词为主），玩法本体相似度以 representative_text
            # 为主通道；权重变化后边界带阈值由 B2 回测重新校准
            score = 0.3 * _filtered_similarity(
                left.name, right.name, generic_tokens
            ) + 0.7 * (
                _filtered_similarity(
                    left.representative_text or left.name,
                    right.representative_text or right.name,
                    generic_tokens,
                )
            )
            if BORDERLINE_LOW <= score < BORDERLINE_HIGH:
                scored.append((score, left, right))
    scored.sort(key=lambda item: item[0], reverse=True)
    return scored


def _build_merge_candidates(
    db: Session,
    borderline_cap: int | None,
    *,
    only_ai_split: bool = False,
) -> list[ReviewItem]:
    """三通道合并候选（H1 多市场同名 + H2 边界带 + H3 扫描器召回）。

    borderline_cap：H2 边界带截断条数（None = 带内全部，供总数口径用）。
    only_ai_split=False（默认）自动折叠 AI 已确认判异（split）的边界带候选；
    only_ai_split=True 仅返回被折叠出的 AI 判异对供审计抽屉展示/人工推翻。
    """
    items: list[ReviewItem] = []

    # 已登记为观察对（维持拆分）的组合不再出现在候选里——否则用户点完
    # "维持拆分"刷新后又看到同一对，等于没处理（收件箱必须只进不出）。
    observed = _observation_pair_refs()
    # 已结案（split_rulings）的组合永久排除——结案只删 SIMILAR_TO 边，
    # 不留裁决的话同一对会跑步机式回流候选（v0.11 教训）。
    ruled: set[frozenset[str]] = set()
    for row in db.scalars(select(SplitRuling)).all():
        ruled.add(frozenset((row.name_a, row.name_b)))
        if row.creative_id_a and row.creative_id_b:
            ruled.add(frozenset((row.creative_id_a, row.creative_id_b)))
    prefixes = markets.resolve_market_prefixes(db)
    generic_tokens = markets.resolve_generic_tokens(db)
    # 合并卡片素材预览：每个 creative 取最早变体的素材 id（缩略图/播放用）
    first_preview_asset: dict[str, str] = {}
    for variant in db.scalars(
        select(CreativeVariant).order_by(CreativeVariant.created_at)
    ).all():
        first_preview_asset.setdefault(variant.creative_id, variant.asset_id)

    if not only_ai_split:
        # Heuristic 1: same filename modulo market prefix in different creatives.
        stmt = (
            select(CreativeAsset, CreativeVariant, Creative)
            .join(CreativeVariant, CreativeVariant.asset_id == CreativeAsset.id)
            .join(Creative, Creative.id == CreativeVariant.creative_id)
            .where(CreativeAsset.file_type != "excel")
            .where(Creative.lifecycle_state != "archived")
        )
        groups: dict[str, list[tuple[CreativeAsset, Creative]]] = {}
        for asset, _variant, creative in db.execute(stmt).all():
            groups.setdefault(_market_key(asset.filename, prefixes), []).append(
                (asset, creative)
            )
        for _key, members in sorted(groups.items()):
            creative_ids = {creative.id for _asset, creative in members}
            if len(creative_ids) < 2:
                continue
            first_asset, first_creative = members[0]
            others = sorted(
                {
                    (creative.id, creative.name)
                    for _asset, creative in members
                    if creative.id != first_creative.id
                }
            )
            other_id, other_name = others[0]
            if frozenset({first_creative.id, other_id}) in observed:
                continue
            if frozenset((first_creative.name, other_name)) in ruled:
                continue
            items.append(
                ReviewItem(
                    kind="merge_candidate",
                    title=f"{first_creative.name} ↔ {other_name}",
                    # legacy fallback：旧客户端直接渲染 reason
                    reason="多市场文件名相同但分属不同 Creative（语言对未合并）",
                    reason_code="multi_market_same_name",
                    creative_id=first_creative.id,
                    creative_name=first_creative.name,
                    related_creative_id=other_id,
                    related_creative_name=other_name,
                    preview_asset_id=first_preview_asset.get(first_creative.id),
                    related_preview_asset_id=first_preview_asset.get(other_id),
                )
            )

    # Heuristic 2: borderline name/text similarity just under the cluster bar.
    # archived creative 不进合并候选（已人工归档，不再折腾）
    creatives = list(
        db.scalars(
            select(Creative)
            .where(Creative.lifecycle_state != "archived")
            .order_by(Creative.name)
        ).all()
    )
    scored = _borderline_scored_pairs(db, creatives, observed, ruled, generic_tokens)
    suggestions = {
        (row.left_id, row.right_id): row
        for row in db.scalars(
            select(JudgeSuggestion).where(JudgeSuggestion.kind == "merge_pair")
        ).all()
    }
    borderline_items: list[ReviewItem] = []
    for score, left, right in scored:
        suggestion = suggestions.get((left.id, right.id)) or suggestions.get((right.id, left.id))
        is_split = _is_confirmed_split(suggestion)
        if only_ai_split and not is_split:
            continue
        if not only_ai_split and is_split:
            continue
        borderline_items.append(
            ReviewItem(
                kind="merge_candidate",
                title=f"{left.name} ↔ {right.name}",
                # legacy fallback：旧客户端直接渲染 reason
                reason=f"相似度 {score:.2f}，未达自动合并阈值 {BORDERLINE_HIGH}，疑似同创意",
                reason_code="merge_similarity",
                reason_params={"score": score, "threshold": BORDERLINE_HIGH},
                creative_id=left.id,
                creative_name=left.name,
                related_creative_id=right.id,
                related_creative_name=right.name,
                preview_asset_id=first_preview_asset.get(left.id),
                related_preview_asset_id=first_preview_asset.get(right.id),
                suggestion=suggestion.verdict if suggestion else None,
                suggestion_votes=suggestion.votes if suggestion else None,
                suggestion_reason=suggestion.reason if suggestion else None,
            )
        )
        if borderline_cap is not None and len(borderline_items) >= borderline_cap:
            break
    items.extend(borderline_items)
    if only_ai_split:
        return items

    # 漏网扫描器召回的对（视觉/分析通道，文本分可能低于带下限而从不在
    # 候选里）——有 merge 建议但不在上面候选里的必须并入，否则建议躺在
    # judge_suggestions 表里没人看见（猪三兄弟教训：slaughterhouse 对
    # 文本 0.10 从未浮出，扫描器捞出后收件箱仍不显示）
    shown = {frozenset((item.creative_id, item.related_creative_id)) for item in items}
    by_id = {creative.id: creative for creative in creatives}
    for (left_id, right_id), suggestion in suggestions.items():
        if suggestion.verdict != "merge" or right_id is None:
            continue
        pair = frozenset((left_id, right_id))
        left, right = by_id.get(left_id), by_id.get(right_id)
        if pair in shown or pair in observed or left is None or right is None:
            continue
        if frozenset((left.name, right.name)) in ruled:
            continue
        items.append(
            ReviewItem(
                kind="merge_candidate",
                title=f"{left.name} ↔ {right.name}",
                # legacy fallback：旧客户端直接渲染 reason
                reason="扫描器召回（视觉/分析证据），LLM 建议合并",
                reason_code="scanner_recall",
                creative_id=left.id,
                creative_name=left.name,
                related_creative_id=right.id,
                related_creative_name=right.name,
                preview_asset_id=first_preview_asset.get(left.id),
                related_preview_asset_id=first_preview_asset.get(right.id),
                suggestion=suggestion.verdict,
                suggestion_votes=suggestion.votes,
                suggestion_reason=suggestion.reason,
            )
        )
    return items


def ai_split_merge_items(db: Session) -> list[ReviewItem]:
    """已由 AI 确认判异（split）而自动折叠出主队列的边界带候选（可审计与推翻）。"""
    return _build_merge_candidates(db, borderline_cap=None, only_ai_split=True)


def merge_candidate_items(db: Session) -> list[ReviewItem]:
    """现有口径（judge 管线共用）：H2 边界带只取前 BORDERLINE_LIMIT 条。"""
    return _build_merge_candidates(db, borderline_cap=BORDERLINE_LIMIT)


def merge_candidates_page(db: Session, *, limit: int) -> tuple[list[ReviewItem], int]:
    """收件箱分页口径（P0b）：三通道合计去重后的 (前 limit 条, 总对数)。

    总数 = 带内全部 + 多市场同名 + 扫描器召回，按 creative 对去重（同一对
    被多个通道命中时保留先出现通道的条目，排序不变）；H2 边界带在此口径
    不截断。
    """
    full = _build_merge_candidates(db, borderline_cap=None)
    deduped: list[ReviewItem] = []
    seen: set[frozenset[str | None]] = set()
    for item in full:
        key = frozenset((item.creative_id, item.related_creative_id))
        if key in seen:
            continue
        seen.add(key)
        deduped.append(item)
    return deduped[:limit], len(deduped)


def observation_pair_items(
    db: Session,
    *,
    max_date: date | None,
    all_performances: Sequence[Performance] | None = None,
    status: str = "actionable",
    limit: int = 100,
    offset: int = 0,
) -> list[ReviewItem]:
    from app.models import ObservationPair

    pairs = list(
        db.scalars(
            select(ObservationPair)
            .where(ObservationPair.status == status)
            .order_by(ObservationPair.created_at, ObservationPair.id)
            .offset(offset)
            .limit(limit)
        ).all()
    )
    creative_ids = {x for pair in pairs for x in (pair.creative_id_a, pair.creative_id_b)}
    creatives = {
        creative.id: creative
        for creative in db.scalars(select(Creative).where(Creative.id.in_(creative_ids))).all()
    } if creative_ids else {}
    suggestions = {
        (row.left_id, row.right_id): row
        for row in db.scalars(
            select(JudgeSuggestion).where(JudgeSuggestion.kind == "observation_pair")
        ).all()
    }

    def _brief(creative: Creative) -> tuple[str, float, float | None]:
        rows = rec.collect_creative_performance(
            db, creative, all_performances=all_performances
        )
        metrics = rec.aggregate(
            creative, None, None, rows, max_date=max_date, variant_count=1
        )
        return creative.name, metrics.spend, metrics.cpp

    items: list[ReviewItem] = []
    for pair in pairs:
        source = creatives.get(pair.creative_id_a)
        target = creatives.get(pair.creative_id_b)
        if source is None or target is None:
            continue
        suggestion = suggestions.get((source.id, target.id)) or suggestions.get(
            (target.id, source.id)
        )
        source_brief = _brief(source)
        target_brief = _brief(target)
        waiting = status == "observing"
        reason_params = {
            "source_name": source_brief[0],
            "source_spend": source_brief[1],
            "source_cpp": source_brief[2],
            "target_name": target_brief[0],
            "target_spend": target_brief[1],
            "target_cpp": target_brief[2],
            "waiting_reason": pair.waiting_reason,
        }
        items.append(
            ReviewItem(
                kind="observation_pair",
                title=f"{source.name} ↔ {target.name}",
                reason=(
                    f"后台观察（{pair.waiting_reason}）：{source.name} vs {target.name}"
                    if waiting else
                    f"观察对待裁决：{source.name}（消耗 ${source_brief[1]:,.0f}）"
                    f" vs {target.name}（消耗 ${target_brief[1]:,.0f}）"
                ),
                reason_code="observation_waiting" if waiting else "observation_open",
                reason_params=reason_params,
                creative_id=source.id,
                creative_name=source.name,
                related_creative_id=target.id,
                related_creative_name=target.name,
                suggestion=suggestion.verdict if suggestion else None,
                suggestion_votes=suggestion.votes if suggestion else None,
                suggestion_reason=suggestion.reason if suggestion else None,
                observation_status=pair.status,
                observation_waiting_reason=pair.waiting_reason,
                next_evaluation_at=pair.next_evaluation_at,
                observation_evidence=pair.evidence,
            )
        )
    return items


def pending_verdict_items(
    db: Session, *, all_performances: Sequence[Performance] | None = None
) -> list[ReviewItem]:
    """Derivations awaiting a human verdict (lightweight experiment review)."""
    from app.models import CreativeVariant, VariantDerivation
    from app.services.evolution import variant_brief

    stmt = (
        select(VariantDerivation, CreativeVariant, Creative)
        .join(
            CreativeVariant,
            CreativeVariant.id == VariantDerivation.source_variant_id,
        )
        .join(Creative, Creative.id == CreativeVariant.creative_id)
        .where(VariantDerivation.verdict == "pending")
        .order_by(Creative.name)
    )
    variants = {
        v.id: v
        for v in db.scalars(select(CreativeVariant)).all()
    }
    suggestions = {
        row.left_id: row
        for row in db.scalars(
            select(JudgeSuggestion).where(JudgeSuggestion.kind == "verdict")
        ).all()
    }
    items: list[ReviewItem] = []
    for derivation, _source_variant, creative in db.execute(stmt).all():
        source = variants.get(derivation.source_variant_id)
        target = variants.get(derivation.target_variant_id)
        if source is None or target is None:
            continue
        source_brief = variant_brief(db, source, all_performances=all_performances)
        target_brief = variant_brief(db, target, all_performances=all_performances)
        if source_brief.cpp is not None and target_brief.cpp is not None:
            delta: float | None = target_brief.cpp - source_brief.cpp
            delta_s = f"成本差 {delta:+.2f}"
        else:
            delta = None
            delta_s = "数据不足"
        title = (
            f"{creative.name}：{source.name[:18]} "
            f"-[{derivation.factor}]-> {target.name[:18]}"
        )
        suggestion = suggestions.get(derivation.id)
        items.append(
            ReviewItem(
                kind="pending_verdict",
                title=title,
                # legacy fallback：旧客户端直接渲染 reason
                reason=f"裂变实验待判定（{delta_s}）",
                reason_code="derivation_pending_judge",
                reason_params={"cpp_delta": delta},
                creative_id=creative.id,
                creative_name=creative.name,
                derivation_id=derivation.id,
                source_label=short_label(source_brief.filename),
                target_label=short_label(target_brief.filename),
                factor=derivation.factor,
                suggestion=suggestion.verdict if suggestion else None,
                suggestion_votes=suggestion.votes if suggestion else None,
                suggestion_reason=suggestion.reason if suggestion else None,
            )
        )
    return items


def derivation_review_items(db: Session) -> list[ReviewItem]:
    """裂变因子复核建议（review_derivations.py 测量层/LLM 产出，建议级）。

    已采纳（建议因子 == 当前因子）的跳过；边已删的孤儿建议同样跳过
    （真正的清理在写路径——routes/derivations 解链时同步删除；读路径
    只读不写）。
    """
    from app.models import CreativeVariant, VariantDerivation

    suggestions = list(
        db.scalars(
            select(JudgeSuggestion)
            .where(JudgeSuggestion.kind == "derivation-factor")
            .order_by(JudgeSuggestion.created_at)
        ).all()
    )
    if not suggestions:
        return []
    derivations = {d.id: d for d in db.scalars(select(VariantDerivation)).all()}
    variants = {v.id: v for v in db.scalars(select(CreativeVariant)).all()}
    assets = {a.id: a for a in db.scalars(select(CreativeAsset)).all()}
    creatives = {c.id: c for c in db.scalars(select(Creative)).all()}

    items: list[ReviewItem] = []
    for suggestion in suggestions:
        derivation = derivations.get(suggestion.left_id)
        if derivation is None:
            continue  # 孤儿建议（边已删）：跳过，清理留给解链写路径
        if suggestion.verdict == derivation.factor:
            continue  # 建议已被采纳（PUT 改了 factor），条目随状态消除
        source = variants.get(derivation.source_variant_id)
        target = variants.get(derivation.target_variant_id)
        if source is None or target is None:
            continue
        creative = creatives.get(source.creative_id)
        source_asset = assets.get(source.asset_id)
        target_asset = assets.get(target.asset_id)
        title = (
            f"{creative.name if creative else '?'}：{source.name[:18]} "
            f"-[{derivation.factor}]-> {target.name[:18]}"
        )
        if suggestion.verdict == "not-a-derivation":
            reason_code = "mislink_suspect"
            reason_params: dict[str, object] = {"reason": suggestion.reason}
            reason = f"疑似误链：{suggestion.reason}"
        else:
            reason_code = "factor_suggestion"
            reason_params = {
                "verdict": suggestion.verdict,
                "reason": suggestion.reason,
            }
            reason = f"因子建议改为 {suggestion.verdict}：{suggestion.reason}"
        items.append(
            ReviewItem(
                kind="derivation_review",
                title=title,
                # legacy fallback：旧客户端直接渲染 reason
                reason=reason,
                reason_code=reason_code,
                reason_params=reason_params,
                creative_id=creative.id if creative else None,
                creative_name=creative.name if creative else None,
                derivation_id=derivation.id,
                source_label=(
                    short_label(source_asset.filename) if source_asset else source.name
                ),
                target_label=(
                    short_label(target_asset.filename) if target_asset else target.name
                ),
                factor=derivation.factor,
                suggestion=suggestion.verdict,
                suggestion_votes=suggestion.votes,
                suggestion_reason=suggestion.reason,
            )
        )
    return items


def creative_scores(
    db: Session, report: "rec.ReportData | None" = None
) -> dict[str, tuple[ScoreBreakdown, CreativeMetrics]]:
    """全部 creative 的评分（creative_id → (breakdown, metrics)）。

    收件箱建议归档与自动流转共用同一份计算，避免两边分数口径漂移；
    调用方已有 report（services/daily_brief）时传入复用，不重复聚合。
    """
    from app.services.creative_score import score_creative
    from app.services.settings import ScoreConfig, resolve_score_config

    if report is None:
        report = rec.build_report(db, list(db.scalars(select(Creative)).all()))
    # 效果分锚点按 creative 主市场取阈值（分市场 CPP 量级不同），
    # 同市场共享一份 ScoreConfig，避免每 creative 重读 settings 表
    score_configs: dict[str, ScoreConfig] = {}

    def _config_for(market: str) -> ScoreConfig:
        if market not in score_configs:
            score_configs[market] = resolve_score_config(db, market or None)
        return score_configs[market]

    confidence_means = {
        creative_id: float(mean)
        for creative_id, mean in db.execute(
            text(
                "select v.creative_id, avg(a.confidence) "
                "from analysis_results a "
                "join creative_variants v on v.asset_id = a.asset_id "
                "group by v.creative_id"
            )
        ).fetchall()
    }
    return {
        metrics.creative_id: (
            score_creative(
                metrics,
                confidence_means.get(metrics.creative_id),
                _config_for(metrics.main_market),
            ),
            metrics,
        )
        for metrics, _verdict in report.items
    }


def archive_suggestion_items(db: Session) -> list[ReviewItem]:
    """建议归档：score 低于阈值且长期无消耗、当前非 archived 的 creative。

    归档不静默——只进收件箱，人工确认才置 archived（Human > AI）。
    """
    from app.services import lifecycle
    from app.services.settings import resolve_score_config

    config = resolve_score_config(db)
    if not config.auto_enabled:
        return []
    states = {
        c.id: c.lifecycle_state for c in db.scalars(select(Creative)).all()
    }
    items: list[ReviewItem] = []
    for creative_id, (score, metrics) in creative_scores(db).items():
        if states.get(creative_id) == "archived":
            continue
        auto_state = lifecycle.compute_auto_state(
            score.total, metrics.days_idle, config
        )
        if auto_state != "archived":
            continue
        items.append(
            ReviewItem(
                kind="archive_suggestion",
                title=metrics.creative_name,
                # legacy fallback：旧客户端直接渲染 reason
                reason=(
                    f"评分 {score.total:.0f}（效果 {score.performance:.0f} / "
                    f"新鲜 {score.freshness:.0f} / 演化 {score.evolution:.0f} / "
                    f"置信 {score.confidence:.0f}），"
                    f"已 {metrics.days_idle} 天无消耗，建议归档"
                ),
                reason_code="archive_suggestion",
                reason_params={
                    "score": score.total,
                    "performance": score.performance,
                    "freshness": score.freshness,
                    "evolution": score.evolution,
                    "confidence": score.confidence,
                    "days_idle": metrics.days_idle,
                },
                creative_id=creative_id,
                creative_name=metrics.creative_name,
            )
        )
    items.sort(key=lambda item: item.reason)
    return items


def threshold_calibration_items(db: Session) -> list[ReviewItem]:
    """合并阈值校准建议（services/threshold_calibration 产出，只建议不改）。"""
    return [
        ReviewItem(
            kind="threshold_calibration",
            # title 中文常量 → 前端按 inbox.title.threshold_calibration 渲染；
            # reason 来自 judge_suggestions 库存文本，保持原样（旧数据兜底）
            title="合并阈值校准",
            reason=row.reason,
            reason_code="threshold_calibration",
        )
        for row in db.scalars(
            select(JudgeSuggestion).where(
                JudgeSuggestion.kind == "threshold_calibration"
            )
        ).all()
    ]


def market_detect_items(db: Session) -> list[ReviewItem]:
    """检测到的未配置市场前缀（services/market_detect 产出，仅引导建议）。"""
    return [
        ReviewItem(
            kind="market_detect",
            # title 中文前缀 → 前端按 inbox.title.market_detect 渲染；
            # Settings 页取 reason_params.prefix（不再剥离中文前缀字符串）
            title=f"市场前缀 {row.verdict}",
            reason=row.reason,
            reason_code="market_detect",
            reason_params={"prefix": row.verdict},
        )
        for row in db.scalars(
            select(JudgeSuggestion).where(JudgeSuggestion.kind == "market_detect")
        ).all()
    ]


def auto_brake_items(db: Session) -> list[ReviewItem]:
    """刹车通知（judge_calibration 自动降级/恢复的留痕，纯告知无处置）。"""
    return [
        ReviewItem(
            kind="auto_brake",
            # title 中文常量 → 前端按 inbox.title.<reason_code> 渲染；
            # reason 来自 judge_suggestions 库存文本，保持原样（旧数据兜底）
            title=(
                "自动判定刹车生效" if row.verdict == "downgraded" else "自动判定已恢复"
            ),
            reason=row.reason,
            reason_code=(
                "auto_brake_downgraded"
                if row.verdict == "downgraded"
                else "auto_brake_recovered"
            ),
        )
        for row in db.scalars(
            select(JudgeSuggestion)
            .where(JudgeSuggestion.kind == "auto_brake")
            .order_by(JudgeSuggestion.created_at.desc())
        ).all()
    ]


_RULE_TARGET_LABELS = {"mechanic": "机制词", "hook": "钩子词", "generic": "通用词"}


def distribution_hint_items(db: Session) -> list[ReviewItem]:
    """定性分发诊断（仅建议级）：份额视角补规则引擎的绝对阈值视角。

    数据源 = 每个 creative 最新一条 verdict_snapshot 的 metrics JSONB——
    不重聚合 Performance：诊断与"快照刷新后生效"语义一致（GET 纯读，
    快照由 refresh 写路径产出），且份额口径（spend_share/payer_share，
    见 services/metrics 口径注册表）天然基于同一截面。

    全局闸门：Σpayers < DISTRIBUTION_MIN_TOTAL_PAYERS 时整体静默——
    全库付费太少时份额无统计意义，提示只会是噪声。

    两类（文案不含任何效率百分比，只给方向与建议）：
    - 疑似分发不足：payer_share ≥ 2 × spend_share 且 payers ≥ 3 且
      spend < 起量线——单位消耗产出显著高于均值但消耗份额偏低；
    - 预算吞噬待复核：spend_share ≥ 10 × payer_share 且 spend ≥ 起量线——
      与 cpp_over_red_weak_roas 互补（相对份额 vs 绝对红线）。
    """
    snapshots = VerdictSnapshotRepository(db).latest_per_creative()
    if not snapshots:
        return []
    briefs: list[tuple[str, float, int]] = []  # (creative_id, spend, payers)
    for snapshot in snapshots:
        metrics = snapshot.metrics or {}
        try:
            spend = float(metrics.get("spend") or 0.0)
            payers = int(metrics.get("payers") or 0)
        except (TypeError, ValueError):
            continue  # 旧/坏快照行不进诊断（不挡其他 creative 浮出）
        briefs.append((snapshot.creative_id, spend, payers))
    total_spend = sum(spend for _id, spend, _p in briefs)
    total_payers = sum(payers for _id, _s, payers in briefs)
    if total_payers < DISTRIBUTION_MIN_TOTAL_PAYERS or total_spend <= 0:
        return []
    names = {
        c.id: c.name for c in db.scalars(select(Creative)).all()
    }
    items: list[ReviewItem] = []
    for creative_id, spend, payers in briefs:
        name = names.get(creative_id)
        if name is None:
            continue
        spend_share = spend / total_spend
        payer_share = payers / total_payers
        if (
            payer_share >= 2 * spend_share
            and payers >= 3
            and spend < rec.SPEND_SIGNIFICANT
        ):
            items.append(
                ReviewItem(
                    kind="distribution_hint",
                    title=name,
                    # legacy fallback：旧客户端直接渲染 reason
                    reason=(
                        "单位消耗产出显著高于均值但消耗份额偏低，"
                        "可能未获充分分发，建议加注验证"
                    ),
                    reason_code="distribution_under_served",
                    reason_params={"spend": spend, "payers": payers},
                    creative_id=creative_id,
                    creative_name=name,
                )
            )
        elif (
            spend_share >= 10 * payer_share
            and spend >= rec.SPEND_SIGNIFICANT
        ):
            items.append(
                ReviewItem(
                    kind="distribution_hint",
                    title=name,
                    # legacy fallback：旧客户端直接渲染 reason
                    reason=(
                        "消耗份额远高于付费份额，预算可能被低效吞噬，"
                        "建议复核该创意的预算分配"
                    ),
                    reason_code="distribution_budget_review",
                    reason_params={"spend": spend, "payers": payers},
                    creative_id=creative_id,
                    creative_name=name,
                )
            )
    items.sort(key=lambda item: item.title)
    return items


def rule_keyword_items(db: Session) -> list[ReviewItem]:
    """规则词建议（rule_feedback 从人工改判挖出的候选词，确认才落 settings）。

    reason 列存 JSON 负载（不改表结构，与 family_bootstrap 同模式）；
    负载坏了的条目静默跳过（不挡其他建议浮出）。
    """
    rows = db.scalars(
        select(JudgeSuggestion)
        .where(JudgeSuggestion.kind == "rule_keyword")
        .order_by(JudgeSuggestion.created_at)
    ).all()
    items: list[ReviewItem] = []
    for row in rows:
        try:
            payload = json.loads(row.reason)
        except (TypeError, ValueError):
            continue
        if not isinstance(payload, dict):
            continue
        evidence = payload.get("evidence") or {}
        proposal = RuleKeywordProposal(
            suggestion_id=row.id,
            target=str(payload.get("target") or "hook"),
            word=str(payload.get("word") or row.verdict),
            score=float(payload.get("score") or 0.0),
            same_pair_rate=float(evidence.get("same_pair_rate") or 0.0),
            cross_pair_rate=float(evidence.get("cross_pair_rate") or 0.0),
            support=int(evidence.get("support") or row.votes or 0),
            learned_at=str(payload.get("learned_at") or ""),
        )
        label = _RULE_TARGET_LABELS.get(proposal.target, proposal.target)
        items.append(
            ReviewItem(
                kind="rule_keyword",
                # legacy fallback：旧客户端直接渲染 title/reason
                title=f"{proposal.word}（{label}）",
                reason=(
                    f"判别力 {proposal.score:.2f}：同族对命中率 "
                    f"{proposal.same_pair_rate:.0%} / 跨族对 "
                    f"{proposal.cross_pair_rate:.0%}，样本 {proposal.support} 条"
                ),
                reason_code="rule_keyword",
                reason_params={
                    "word": proposal.word,
                    "target": proposal.target,
                    "score": proposal.score,
                    "same_pair_rate": proposal.same_pair_rate,
                    "cross_pair_rate": proposal.cross_pair_rate,
                    "support": proposal.support,
                },
                rule_keyword=proposal,
            )
        )
    return items


def family_bootstrap_hint(db: Session) -> FamilyBootstrapHint:
    """稳态增量扩族提示：散点 ≥ SUGGEST_THRESHOLD（约一批）且无未处理提案时
    suggest=True——已有提案浮在收件箱时不催，避免重复打扰。"""
    unassigned = family_bootstrap.count_unassigned(db)
    pending = int(
        db.scalar(
            select(func.count(JudgeSuggestion.id)).where(
                JudgeSuggestion.kind == family_bootstrap.KIND
            )
        )
        or 0
    )
    return FamilyBootstrapHint(
        unassigned=unassigned,
        pending_proposals=pending,
        suggest=unassigned >= family_bootstrap.SUGGEST_THRESHOLD and pending == 0,
    )


def family_bootstrap_items(db: Session) -> list[ReviewItem]:
    """智能建族提案（services/family_bootstrap 产出，人工逐族确认/跳过）。

    reason 列存 JSON 负载（不改表结构）；成员只列仍是散点的 creative
    （提案生成后可能已被其他流程归族），成员空了的提案不再浮出。
    """
    rows = list(
        db.scalars(
            select(JudgeSuggestion)
            .where(JudgeSuggestion.kind == "family_bootstrap")
            .order_by(JudgeSuggestion.created_at)
        ).all()
    )
    creatives = {
        c.id: c
        for c in db.scalars(select(Creative).where(Creative.dna_id.is_(None))).all()
    }
    first_preview_asset: dict[str, str] = {}
    if creatives:
        for variant in db.scalars(
            select(CreativeVariant)
            .where(CreativeVariant.creative_id.in_(creatives))
            .order_by(CreativeVariant.created_at)
        ).all():
            first_preview_asset.setdefault(variant.creative_id, variant.asset_id)
    items: list[ReviewItem] = []
    for row in rows:
        try:
            payload = json.loads(row.reason)
        except (TypeError, ValueError):
            continue
        member_ids = payload.get("member_ids")
        if not isinstance(member_ids, list):
            continue
        members = [
            FamilyMember(
                id=mid,
                name=creatives[mid].name,
                preview_asset_id=first_preview_asset.get(mid),
            )
            for mid in member_ids
            if isinstance(mid, str) and mid in creatives
        ]
        if not members:
            continue
        name = str(payload.get("name") or row.verdict)
        existing_code = str(payload.get("existing_dna_code") or "").strip() or None
        title = f"并入 {existing_code} · {name}" if existing_code else name
        items.append(
            ReviewItem(
                kind="family_bootstrap",
                title=title,
                reason=str(payload.get("note") or ""),
                family=FamilyProposal(
                    suggestion_id=row.id,
                    name=name,
                    core_mechanic=str(payload.get("core_mechanic") or ""),
                    hook_prototype=str(payload.get("hook_prototype") or ""),
                    narrative_structure=str(payload.get("narrative_structure") or ""),
                    keywords=[
                        str(word) for word in payload.get("keywords") or []
                        if isinstance(word, str) and word.strip()
                    ],
                    members=members,
                    existing_dna_code=existing_code,
                ),
            )
        )
    return items
