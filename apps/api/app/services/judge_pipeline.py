"""分析后自动判定（judge pipeline）：DNA 归族 + 合并候选预裁。

从 scripts/judge_candidates 上移的批量 LLM 预裁逻辑（service 层承载，
脚本与上传管线共用）：

- 归族：dna_id IS NULL 的 creative 走 dna_classifier（规则→LLM N=3），
  3/3 一致自动归族（edit_logs 标 auto:），2/3 写建议缓存
- 合并：review.merge_candidate_items 的候选对走 merge_judge（双卡 + 规则匹配），
  不满足自动门禁的一律只写建议缓存供收件箱一键确认；判为同一变体家族 +
  视频物证（pHash 帧对齐率 ≥ 0.90，或 tier-2 确定性裂变因子
  intro-sticker / brand-endcard）+ 无既定裁决 + merge_auto_enabled
  开启（默认开）→ 自动执行合并（edit_logs 标 auto:）
- 失败静默，不阻塞；judge_auto_enabled 总闸或对应类别闸为 false 时
  只写缓存不自动执行（judge_auto_allowed 口径）

两个 run_* 都接受 ``creative_id`` 做范围限定（上传管线只复核新素材
涉及的 creative）；不给则全量（批量脚本行为）。
"""

from __future__ import annotations

import logging
import threading
import uuid

from sqlalchemy import select, text
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from app.config import Settings, get_settings
from app.models import Creative
from app.repositories.settings import SettingsRepository
from app.services import merge_ops
from app.services import review as review_service
from app.services.dna_classifier import suggest_dna
from app.services.fingerprint_card import SharedCardCache
from app.services.judge_calibration import judge_auto_allowed
from app.services.judge_suggestions import delete_suggestion, upsert_suggestion
from app.services.merge_guard import find_db_ruling, find_prior_ruling
from app.services.merge_judge import evidence_from_analysis, judge_pair
from app.services.merge_measure import (
    MIN_ALIGNED_FRACTION_FOR_AUTO,
    measure_pair_evidence,
)
from app.services.settings import AIConfig, resolve_genre

_DEFAULT_JUDGE_PAIR = judge_pair

logger = logging.getLogger(__name__)

# 判定阶段并发槽（F3 双槽模型）：判定在分析槽（pipeline._PIPELINE_SLOTS）
# 释放后运行，用本槽独立限流——判定挂起只占判定槽，分析通道不再被拖死
# （事故时共用一个槽，判定卡住 → 分析槽不释放 → 上传任务占满线程池）
_JUDGE_SLOTS = threading.Semaphore(get_settings().judge_concurrency)


def log(db: Session, entity_id: str, field: str, new_value: str, action: str = "update") -> None:
    db.execute(
        text(
            "insert into edit_logs "
            "(id, entity_type, entity_id, action, field, old_value, new_value) "
            "values (:id, 'creative', :eid, :action, :field, '', :val)"
        ),
        {"id": str(uuid.uuid4()), "eid": entity_id, "action": action,
         "field": field, "val": new_value},
    )


def run_dna_assignments(
    db: Session,
    config: AIConfig | None,
    *,
    dry_run: bool,
    auto_enabled: bool,
    creative_id: str | None = None,
    commit: bool = True,
) -> None:
    """逐条归族判定：分析取数 → suggest_dna（LLM）→ 写建议/自动归族。

    F3 事务纪律：LLM 调用绝不跨未提交写。commit=True（默认，判定阶段）
    每条 creative 的写入独立短事务立即提交，单条失败跳过本条、继续下
    一条（DB 错误回滚本条事务恢复会话；LLM 等非 DB 异常事务未坏，
    无需回滚——也避免共享 session 场景误伤调用方未提交状态）；
    commit=False 事务边界归调用方（批量脚本末尾统一提交），行为与旧版
    一致、异常原样上抛。
    """
    stmt = select(Creative).where(Creative.dna_id.is_(None))
    if creative_id is not None:
        stmt = stmt.where(Creative.id == creative_id)
    creatives = list(db.scalars(stmt))
    for creative in creatives:
        try:
            analyses = db.execute(
                text(
                    "select a.hook, a.gameplay from analysis_results a "
                    "join creative_variants v on v.asset_id = a.asset_id "
                    "where v.creative_id = :cid order by a.created_at limit 1"
                ),
                {"cid": creative.id},
            ).first()
            if analyses is None:
                continue
            suggestion = suggest_dna(creative, analyses[0] or "", analyses[1] or "", db, config)
            if suggestion is None:
                continue
            upsert_suggestion(
                db, kind="dna_assign", left_id=creative.id, right_id=suggestion.dna.id,
                verdict=f"{suggestion.dna.code} {suggestion.dna.name}",
                votes=suggestion.votes, reason=suggestion.reason,
            )
            if suggestion.votes >= 3 and auto_enabled:
                logger.info("auto  D%s <- %s", suggestion.dna.code, creative.name)
                if not dry_run:
                    db.execute(
                        text("update creatives set dna_id = :d where id = :id"),
                        {"d": suggestion.dna.id, "id": creative.id},
                    )
                    log(db, creative.id, "dna_id",
                        f"auto: {suggestion.dna.code} {suggestion.dna.name}（{suggestion.reason}）")
            else:
                logger.info(
                    "sugg  D%s (%s/3) <- %s",
                    suggestion.dna.code, suggestion.votes, creative.name,
                )
            if commit and not dry_run:
                db.commit()
        except SQLAlchemyError:
            if not commit:
                raise
            db.rollback()  # 事务已中止：回滚恢复会话，本条写入作废
            logger.exception("归族判定失败 creative=%s（跳过本条）", creative.id)
        except Exception:  # noqa: BLE001 — 非 DB 异常（LLM 等）：事务未坏无需回滚
            if not commit:
                raise
            logger.exception("归族判定失败 creative=%s（跳过本条）", creative.id)


def run_merge_judgements(
    db: Session,
    config: AIConfig | None,
    *,
    dry_run: bool,
    auto_enabled: bool,
    settings: Settings | None = None,
    creative_id: str | None = None,
    commit: bool = True,
) -> None:
    """逐对合并预裁：分析取数 → judge_pair（LLM）→ 自动合并或写建议。

    F3 事务纪律同 run_dna_assignments：commit=True（默认）每对的写入
    （含自动合并 + 建议清理）独立短事务提交，单对失败跳过本对、继续
    下一对（DB 错误回滚本对事务）；commit=False 事务边界归调用方
    （批量脚本），异常原样上抛。
    """
    merge_auto = (
        auto_enabled
        and not dry_run
        and settings is not None
        and (SettingsRepository(db).get("merge_auto_enabled") or "true") != "false"  # 默认开
    )
    candidates = review_service.merge_candidate_items(db)
    project_genre = resolve_genre(db)
    card_cache: dict = SharedCardCache()  # 批次内 + 跨任务有效卡片缓存
    for item in candidates:
        try:
            if not item.creative_id or not item.related_creative_id:
                continue
            if creative_id is not None and creative_id not in (
                item.creative_id, item.related_creative_id
            ):
                continue  # scoped：只预裁涉及新 creative 的候选对
            if find_prior_ruling(item.creative_name or "", item.related_creative_name or ""):
                continue  # 既定裁决永不自动
            if find_db_ruling(db, item.creative_name or "", item.related_creative_name or ""):
                continue  # 收件箱结案裁决同样永不自动
            analyses = {}
            for cid in (item.creative_id, item.related_creative_id):
                row = db.execute(
                    text(
                        "select a.summary, a.hook, a.conflict, a.gameplay, a.reward, "
                        "a.characters, a.environment, a.emotion, a.tags, "
                        "a.variant_factors from analysis_results a "
                        "join creative_variants v on v.asset_id = a.asset_id "
                        "where v.creative_id = :cid order by a.created_at limit 1"
                    ),
                    {"cid": cid},
                ).first()
                if row is None:
                    break
                analyses[cid] = evidence_from_analysis(row._asdict())
            if len(analyses) != 2:
                continue
            if judge_pair is _DEFAULT_JUDGE_PAIR:
                judgement = judge_pair(
                    config,
                    evidence_a=analyses[item.creative_id],
                    evidence_b=analyses[item.related_creative_id],
                    card_cache=card_cache,
                    project_genre=project_genre,
                )
            else:
                judgement = judge_pair(
                    config,
                    evidence_a=analyses[item.creative_id],
                    evidence_b=analyses[item.related_creative_id],
                    card_cache=card_cache,
                )
            if judgement is None:
                continue
            verdict = "merge" if judgement.same_creative else "split"

            # 自动执行：v4 双卡完整 + 规则判同 + 视频物证（对齐率 ≥ 0.90，或
            # tier-2 确定性裂变因子——measure_pair_evidence 内部经
            # tier2_factor 三重过滤：intro-sticker/brand-endcard 白名单 +
            # 中段发散 ≤ TIER2_MAX_DIVERGENT_SEGMENTS 段）+ 开关开 +
            # 无既定裁决（上面已查）+ merge_guard
            # 无 block，全部满足才合并；任一不满足维持只写建议。
            # votes 是旧三视角的展示字段，不是 v4 的执行门槛。
            if merge_auto and judgement.same_creative:
                evidence = measure_pair_evidence(
                    db, settings, item.creative_id, item.related_creative_id
                )
                channel: str | None = None
                if evidence is not None:
                    alignment, factor = evidence
                    if alignment >= MIN_ALIGNED_FRACTION_FOR_AUTO:
                        channel = (
                            f"对齐 {alignment:.0%}"
                            f" ≥ {MIN_ALIGNED_FRACTION_FOR_AUTO:.0%}"
                        )
                    elif factor is not None:
                        channel = f"裂变因子 {factor}（对齐 {alignment:.0%}）"
                if channel is not None:
                    try:
                        # 方向：item.related → item.creative（候选对的首个成员保留）
                        merge_ops.merge_creatives(
                            db,
                            settings,
                            item.related_creative_id,
                            item.creative_id,
                            auto=True,
                            commit=False,  # 随本对条目级事务由下方统一提交（F2 契约）
                            evidence=channel,
                        )
                    except merge_ops.MergeBlocked as exc:
                        logger.warning("blocked %s :: %s", item.title[:50], exc)
                    else:
                        # 已结案：不写建议，并清掉此前可能残留的同对建议
                        delete_suggestion(
                            db, kind="merge_pair", left_id=item.creative_id,
                            right_id=item.related_creative_id,
                        )
                        delete_suggestion(
                            db, kind="merge_pair", left_id=item.related_creative_id,
                            right_id=item.creative_id,
                        )
                        logger.info(
                            "auto  merged %s（%s）", item.title[:50], channel
                        )
                        if commit:
                            db.commit()
                        continue
                else:
                    logger.info(
                        "measure 物证不足（对齐率 < 0.90 且无 tier-2 裂变因子，"
                        "测量结果 %r），只写建议：%s", evidence, item.title[:50]
                    )

            upsert_suggestion(
                db, kind="merge_pair", left_id=item.creative_id,
                right_id=item.related_creative_id, verdict=verdict,
                votes=judgement.votes, reason=judgement.reason,
                reason_params=judgement.reason_params(),
            )
            logger.info(
                "judge %-5s (%s 视角) %s :: %s",
                verdict, judgement.votes, item.title[:50], judgement.reason[:40],
            )
            if commit and not dry_run:
                db.commit()
        except SQLAlchemyError:
            if not commit:
                raise
            db.rollback()  # 事务已中止：回滚恢复会话，本对写入作废
            logger.exception("合并预裁失败 %s（跳过本对）", item.title[:50])
        except Exception:  # noqa: BLE001 — 非 DB 异常（LLM 等）：事务未坏无需回滚
            if not commit:
                raise
            logger.exception("合并预裁失败 %s（跳过本对）", item.title[:50])


def run_post_analysis(
    db: Session,
    config: AIConfig | None,
    creative_id: str,
    settings: Settings | None = None,
) -> None:
    """分析成功后的自动判定：归族 + 涉及该 creative 的合并预裁。

    F3 事务纪律（长事务事故修复）：不再用一个大 begin_nested 包住全部
    判定——那会把 edit_logs/judge_suggestions/creatives 的行锁持有时间
    拉长到整个 LLM 判定过程（实测校准的 UPDATE settings 等了 46 分钟）。
    改为各阶段独立容错 + 阶段内条目级/对级短事务（run_* / scan 自行
    commit），LLM 调用绝不跨未提交写。判定运行在管线提交 completed
    之后，任何失败只记日志（Human > AI：判定只是建议/自动级辅助）；
    失败路径不 rollback——共享 session 场景下会误伤调用方未提交状态
    （同 derivation_review 口径）。
    """
    try:
        # 自动路径必须读类别闸：刹车踩下后该类别不再自动执行。
        # 与 CLI 同口径——judge_auto_allowed = 总闸 AND 类别闸
        run_dna_assignments(
            db, config, dry_run=False,
            auto_enabled=judge_auto_allowed(db, "dna_assign"),
            creative_id=creative_id,
        )
    except Exception:  # noqa: BLE001 — 单阶段失败不波及其他阶段
        logger.exception("post-analysis 归族阶段失败 creative=%s", creative_id)
    try:
        run_merge_judgements(
            db, config, dry_run=False,
            auto_enabled=judge_auto_allowed(db, "merge_pair"),
            settings=settings, creative_id=creative_id,
        )
    except Exception:  # noqa: BLE001
        logger.exception("post-analysis 合并预裁阶段失败 creative=%s", creative_id)
    if settings is None:
        return
    # 漏网补洞：新 creative 的四路召回局部扫描（文本带外的对也覆盖）
    try:
        from app.services.missed_merge_scan import scan_missed_merges

        scan_missed_merges(
            db, settings, config, creative_id=creative_id,
            emit=lambda _msg: None, commit=True,
        )
    except Exception:  # noqa: BLE001
        logger.exception("post-analysis 漏网扫描失败 creative=%s", creative_id)
    # 周期性巩固：距上次全扫 ≥7 天或新增 ≥50 条 → 全量扫描+校准。
    # 计数（轻量短事务）留在判定通道内同步做；重活全扫挪到守护线程——
    # 曾在 judge 槽内同步跑数小时，堵死批量上传的判定通道并烧穿额度窗口
    from app.services.consolidation import (
        note_analysis_completed,
        spawn_consolidation_async,
    )

    note_analysis_completed(db)
    spawn_consolidation_async(settings, config)
    try:
        from app.services.family_bootstrap import (
            should_auto_bootstrap,
            spawn_bootstrap_async,
        )

        if should_auto_bootstrap(db, config):
            spawn_bootstrap_async(config)
    except Exception:  # noqa: BLE001 — 预提案检查失败不阻断判定收尾
        logger.debug("post-analysis 智能建族触发检查失败", exc_info=True)
    # 市场前缀引导：新用户上传即发现命名约定（只建议不配置）
    try:
        from app.services.market_detect import suggest_detected_prefixes

        suggest_detected_prefixes(db)
        db.commit()
    except Exception:  # noqa: BLE001
        logger.exception("post-analysis 市场前缀检测失败 creative=%s", creative_id)
