"""合并执行层：POST /graph/merge 路由与 judge_pipeline 自动合并共用。

从 graph 路由抽出的合并执行体（守卫校验 → 移动变体 → 继承 DNA → 删 source →
edit_logs → 自动合并可逆快照 → Neo4j 同步 → 重建镜像），两个入口共享同一份语义：

- 人工（auto=False）：merge_guard 有 block 时必须带 force_reason（推翻
  既定裁决要留理由，案例 13 教训）
- 自动（auto=True）：merge_guard 有 block 一律不执行（抛 MergeBlocked，
  无 force 概念）；edit_logs 的 new_value 带 ``auto:`` 前缀
  （judge_calibration 的改判率统计依赖这个前缀识别自动判定），同时落一条
  ``auto_merge_records`` 快照供一键拆分撤销（Auto-Act with Undo）
"""

from __future__ import annotations

import logging
from datetime import datetime, timedelta, timezone
from typing import Literal, Sequence, cast

from sqlalchemy import delete, or_, select
from sqlalchemy.orm import Session

from app.config import Settings
from app.exceptions import ApiError
from app.models import (
    AutoMergeRecord,
    Creative,
    CreativeDNA,
    CreativeVariant,
    EditLog,
    JudgeSuggestion,
    SplitRuling,
)
from app.repositories.creatives import CreativeRepository, VariantRepository
from app.repositories.dna import DnaRepository
from app.repositories.edit_logs import EditLogRepository
from app.repositories.graph_mirror import rebuild_mirror
from app.repositories.tags import TagRepository
from app.schemas.batch import BatchItemResult, BatchResult, collect
from app.schemas.graph import AutoMergeListOut, AutoMergeRecordOut
from app.services import graph_sync
from app.services.clustering import mean_embeddings
from app.services.embedding import recompute_creative_representative
from app.services.merge_guard import GuardHit, check_merge

logger = logging.getLogger(__name__)


class MergeBlocked(Exception):
    """自动合并被 merge_guard 拦截（调用方按"只写建议"降级处理）。"""


def record_auto_cluster(
    db: Session,
    *,
    target: Creative,
    variant_id: str,
    source_name: str,
    evidence: str,
    source_creative_id: str | None = None,
    source_dna_id: str | None = None,
) -> AutoMergeRecord:
    """记录入库 _cluster() 自动归入的可逆审计快照（不 commit，随调用方事务）。"""
    record = AutoMergeRecord(
        kind="cluster",
        target_creative_id=target.id,
        target_creative_name=target.name,
        source_creative_id=source_creative_id,
        source_creative_name=source_name,
        source_dna_id=source_dna_id,
        moved_variant_ids=[variant_id],
        evidence=evidence,
    )
    db.add(record)
    db.flush()
    return record


def merge_creatives(
    db: Session,
    settings: Settings,
    source_creative_id: str,
    target_creative_id: str,
    *,
    auto: bool,
    force_reason: str = "",
    commit: bool = True,
    evidence: str = "",
    skip_mirror: bool = False,
    skip_rescan: bool = False,
) -> list[GuardHit]:
    """把 source 合并进 target（source 删除），返回全部守卫命中（含 warn）。

    校验失败/守卫拦截抛 ApiError（人工）或 MergeBlocked（自动）。
    commit=False 时不落 commit——自动合并跑在调用方的事务边界里，由
    调用方统一提交（judge_pipeline 逐条 / missed_merge_scan 逐对提交，
    F3 短事务纪律）。
    """
    if source_creative_id == target_creative_id:
        raise ApiError(
            400, "不能与自身合并（source 与 target 相同）", code="merge_self"
        )
    creative_repo = CreativeRepository(db)
    source = creative_repo.get(source_creative_id)
    if source is None:
        raise ApiError(
            404,
            f"Creative 不存在：{source_creative_id}",
            code="creative_not_found",
            params={"id": source_creative_id},
        )
    target = creative_repo.get(target_creative_id)
    if target is None:
        raise ApiError(
            404,
            f"Creative 不存在：{target_creative_id}",
            code="creative_not_found",
            params={"id": target_creative_id},
        )

    # Merge guard（案例 13 教训）：既定"维持拆分"裁决被推翻时必须带理由。
    hits = check_merge(source, target, db)
    blocks = [hit for hit in hits if hit.level == "block"]
    if blocks:
        detail = "；".join(hit.message for hit in blocks)
        if auto:
            # 自动合并无 force 概念：任何 block 都直接不执行
            raise MergeBlocked(detail)
        if not force_reason.strip():
            # code 供前端识别"守卫拦截"（替代中文子串匹配）；
            # message 保留中文旧文案作 legacy 兜底
            raise ApiError(
                400,
                "合并被守卫拦截：" + detail,
                code="merge_guard_blocked",
                params={"detail": detail},
            )

    source_id = source.id
    source_name = source.name
    source_dna_id = source.dna_id
    target_dna_id_before = target.dna_id
    variant_repo = VariantRepository(db)
    source_variants = variant_repo.list_by_creative(source_id)
    moved_variant_ids = [variant.id for variant in source_variants]

    for variant in source_variants:
        variant_repo.move_to_creative(variant, target.id)

    # DNA 继承修复：当 target 未归族而 source 已有归族时，保留原归属而不是丢弃
    inherited_dna: CreativeDNA | None = None
    if target.dna_id is None and source_dna_id is not None:
        dna_row = db.get(CreativeDNA, source_dna_id)
        if dna_row is not None and dna_row.status == "active":
            target.dna_id = dna_row.id
            inherited_dna = dna_row
            EditLogRepository(db).record(
                entity_type="creative",
                entity_id=target.id,
                action="inherit_dna",
                field="dna_id_inherit",
                old_value="",
                new_value=(
                    f"{dna_row.code} {dna_row.name}（合并自 {source_name}）"
                ),
            )

    # 成员构成变了 → 按成员向量重算族代表向量（E2 写站点口径：
    # 均值与顺序无关，不做 running_mean 增量，与回填/拆族同一语义）
    recompute_creative_representative(db, target)
    creative_repo.delete(source)
    # Human graph curation is Similarity-agent learning material (§5).
    forced_note = f" [forced: {force_reason}]" if blocks else ""
    new_value = f"{target.name} ({target.id}){forced_note}"
    if auto:
        new_value = f"auto: {new_value}"
    EditLogRepository(db).record(
        entity_type="creative",
        entity_id=target.id,
        action="merge",
        old_value=f"{source_name} ({source_id})",
        new_value=new_value,
    )
    if auto:
        db.add(
            AutoMergeRecord(
                kind="merge",
                target_creative_id=target.id,
                target_creative_name=target.name,
                source_creative_id=source_id,
                source_creative_name=source_name,
                source_dna_id=source_dna_id,
                target_dna_id_before=target_dna_id_before,
                dna_inherited=inherited_dna is not None,
                moved_variant_ids=moved_variant_ids,
                evidence=evidence,
            )
        )
        db.flush()
    if commit:
        db.commit()

    try:
        graph_sync.get_graph_repository(settings).merge_creatives(
            source_id, target.id
        )
    except Exception as exc:  # noqa: BLE001
        logger.warning("Neo4j merge 同步失败: %s", exc)
    if inherited_dna is not None:
        try:
            dna_repo = DnaRepository(db)
            graph_sync.sync_dna_subgraph(
                settings,
                dna=inherited_dna,
                creatives=dna_repo.list_creatives(inherited_dna.id),
            )
        except Exception as exc:  # noqa: BLE001
            logger.warning("Neo4j 继承 DNA 同步失败: %s", exc)
    if not skip_mirror:
        rebuild_mirror(db, commit=commit)

    # 传递闭包：合并后 target 的特征变了（变体并入），原本相似度不够的
    # 漏网对可能因此浮出——对 target 局部重扫（O(N)，失败静默）。
    # 懒 import：missed_merge_scan 也调 merge_creatives，顶层会循环依赖。
    if not skip_rescan:
        try:
            from app.services.missed_merge_scan import scan_for_creative

            scan_for_creative(db, settings, target.id, commit=commit)
        except Exception as exc:  # noqa: BLE001
            logger.warning("合并后局部重扫失败 target=%s: %s", target.id, exc)
    return hits


def run_bulk_merge(
    db: Session,
    settings: Settings,
    pairs: Sequence[tuple[str, str]],
) -> BatchResult:
    """批量人工合并：逐对 savepoint 隔离并支持同批传递定向，末尾由路由统一 rebuild_mirror。"""
    redirect: dict[str, str] = {}

    def _resolve(cid: str) -> str:
        cur = cid
        seen: set[str] = set()
        while cur in redirect and cur not in seen:
            seen.add(cur)
            cur = redirect[cur]
        return cur

    items: list[BatchItemResult] = []
    for source_id, target_id in pairs:
        item_id = f"{source_id}:{target_id}"
        src = _resolve(source_id)
        tgt = _resolve(target_id)
        if src == tgt:
            items.append(
                BatchItemResult(
                    id=item_id,
                    status="skipped",
                    reason="already_done",
                    message="已在同一创意内",
                )
            )
            continue
        try:
            with db.begin_nested():
                merge_creatives(
                    db,
                    settings,
                    src,
                    tgt,
                    auto=False,
                    commit=False,
                    skip_mirror=True,
                    skip_rescan=True,
                )
                db.execute(
                    delete(JudgeSuggestion).where(
                        JudgeSuggestion.kind == "merge_pair",
                        or_(
                            JudgeSuggestion.left_id == src,
                            JudgeSuggestion.right_id == src,
                        ),
                    )
                )
            redirect[src] = tgt
            items.append(
                BatchItemResult(
                    id=item_id,
                    status="success",
                    data={"source_creative_id": src, "target_creative_id": tgt},
                )
            )
        except ApiError as exc:
            if exc.status_code == 404:
                reason = "not_found"
            elif exc.code == "merge_guard_blocked":
                reason = "blocked"
            else:
                reason = "error"
            items.append(
                BatchItemResult(
                    id=item_id,
                    status="failed",
                    reason=reason,
                    message=exc.message,
                )
            )
        except Exception as exc:  # noqa: BLE001
            logger.warning("批量合并 %s 失败: %s", item_id, exc)
            items.append(
                BatchItemResult(
                    id=item_id,
                    status="failed",
                    reason="error",
                    message=str(exc),
                )
            )
    return collect(items)


def _resolve_undo_state(
    db: Session, record: AutoMergeRecord
) -> tuple[Creative | None, list[CreativeVariant], int]:
    """解析某条自动合并记录当前是否可精准拆分还原。

    即使原 target 之后又被链式合并进别的 Creative，只要搬移的 variants 仍集中
    在同一个存续 Creative 下且拆走后不会掏空该 Creative，仍允许还原。
    """
    if record.undone_at is not None or not record.moved_variant_ids:
        return None, [], 0
    expected_ids = list(dict.fromkeys(record.moved_variant_ids))
    variants = VariantRepository(db).get_many(expected_ids)
    if len(variants) != len(expected_ids):
        return None, [], 0
    creative_ids = {variant.creative_id for variant in variants}
    if len(creative_ids) != 1:
        return None, variants, 0
    current_target_id = next(iter(creative_ids))
    current_target = CreativeRepository(db).get(current_target_id)
    if current_target is None:
        return None, variants, 0
    total_variants = CreativeRepository(db).variant_count(current_target.id)
    return current_target, variants, total_variants


def _record_to_dto(
    db: Session, record: AutoMergeRecord
) -> AutoMergeRecordOut:
    current_target, variants, total_variants = _resolve_undo_state(db, record)
    can_undo = (
        record.undone_at is None
        and current_target is not None
        and len(variants) > 0
        and total_variants > len(variants)
    )
    kind: Literal["merge", "cluster"] = (
        "cluster" if record.kind == "cluster" else "merge"
    )
    return AutoMergeRecordOut(
        id=record.id,
        kind=kind,
        target_creative_id=current_target.id if current_target else record.target_creative_id,
        target_creative_name=(
            current_target.name if current_target else record.target_creative_name
        ),
        source_creative_name=record.source_creative_name,
        moved_variant_count=len(record.moved_variant_ids or []),
        evidence=record.evidence,
        created_at=record.created_at,
        undone_at=record.undone_at,
        undone_creative_id=record.undone_creative_id,
        undo_reason=record.undo_reason,
        can_undo=can_undo,
    )


def list_auto_merges(
    db: Session,
    *,
    hours: int = 72,
    limit: int = 50,
    include_undone: bool = False,
) -> AutoMergeListOut:
    """查询近期自动合并/入库直通记录（最新在前）及活跃汇总。"""
    stmt = select(AutoMergeRecord).order_by(AutoMergeRecord.created_at.desc())
    if hours > 0:
        cutoff = datetime.now(timezone.utc) - timedelta(hours=hours)
        stmt = stmt.where(AutoMergeRecord.created_at >= cutoff)
    if not include_undone:
        stmt = stmt.where(AutoMergeRecord.undone_at.is_(None))
    rows = list(db.scalars(stmt.limit(limit)).all())
    items = [_record_to_dto(db, row) for row in rows]
    active = [item for item in items if item.undone_at is None]
    target_ids = {
        item.target_creative_id
        for item in active
        if item.target_creative_id is not None
    }
    return AutoMergeListOut(
        items=items,
        total_active=len(active),
        total_variants_merged=sum(item.moved_variant_count for item in active),
        target_creative_count=len(target_ids),
    )


def _upsert_undo_split_ruling(
    db: Session,
    target: Creative,
    restored: Creative,
    *,
    reason: str,
) -> None:
    """撤销自动合并后立即落库 SplitRuling，防止后续扫描把这对再次自动合并。"""
    low_name, high_name = sorted((target.name, restored.name))
    low_id, high_id = sorted((target.id, restored.id))
    ruling_reason = reason.strip() or "撤销自动合并（人工确认拆分）"
    existing = db.scalar(
        select(SplitRuling).where(
            SplitRuling.name_a == low_name,
            SplitRuling.name_b == high_name,
        )
    )
    if existing is None:
        db.add(
            SplitRuling(
                creative_id_a=low_id,
                creative_id_b=high_id,
                name_a=low_name,
                name_b=high_name,
                reason=ruling_reason,
                source="auto_merge_undo",
                ruling_type="content_split",
            )
        )
    else:
        existing.creative_id_a = low_id
        existing.creative_id_b = high_id
        existing.reason = ruling_reason
        existing.source = "auto_merge_undo"
        existing.ruling_type = "content_split"
    db.flush()


def _should_revert_inherited_target_dna(
    db: Session,
    record: AutoMergeRecord,
    current_target: Creative,
) -> bool:
    """仅回滚本记录明确发生的 DNA 继承；旧记录和未继承合并不做猜测。"""
    if (
        record.kind != "merge"
        or record.dna_inherited is not True
        or record.target_dna_id_before is not None
        or record.source_dna_id is None
        or current_target.id != record.target_creative_id
        or current_target.dna_id != record.source_dna_id
    ):
        return False
    if record.created_at is not None:
        later_dna_change = db.scalars(
            select(EditLog)
            .where(
                EditLog.entity_type == "creative",
                EditLog.entity_id == current_target.id,
                EditLog.field == "dna_id",
                EditLog.created_at > record.created_at,
            )
            .limit(1)
        ).first()
        if later_dna_change is not None:
            return False
    return True


def undo_auto_merge(
    db: Session,
    settings: Settings,
    record_id: str,
    *,
    reason: str = "",
    commit: bool = True,
) -> tuple[Creative, AutoMergeRecordOut]:
    """撤销一次自动合并/归入：移回或拆出变体 + 写 SplitRuling + 计入改判率。"""
    record = db.scalars(
        select(AutoMergeRecord)
        .where(AutoMergeRecord.id == record_id)
        .with_for_update()
    ).first()
    if record is None:
        raise ApiError(
            404,
            f"自动合并记录不存在：{record_id}",
            code="auto_merge_not_found",
            params={"id": record_id},
        )
    if record.undone_at is not None:
        raise ApiError(
            409,
            "该条自动合并记录已撤销，无需重复操作",
            code="auto_merge_already_undone",
        )

    current_target, variants, total_variants = _resolve_undo_state(db, record)
    if current_target is None or not variants:
        raise ApiError(
            409,
            "无法撤销：原变体已被移动、拆分或删除",
            code="auto_merge_variants_unavailable",
        )
    if total_variants <= len(variants):
        raise ApiError(
            409,
            "无法撤销：目标创意已无其他变体，拆出后目标创意将为空",
            code="auto_merge_would_empty_target",
        )

    creative_repo = CreativeRepository(db)
    variant_repo = VariantRepository(db)

    base_name = (
        record.source_creative_name.strip()
        or f"{current_target.name}-restored"
    )
    restored_name = base_name
    suffix = 2
    while creative_repo.name_exists(restored_name):
        restored_name = (
            f"{base_name}-restored"
            if suffix == 2
            else f"{base_name}-restored-{suffix}"
        )
        suffix += 1

    member_vectors = [v.embedding for v in variants if v.embedding]
    tag_repo = TagRepository(db)
    restored_tags = sorted(
        {
            tag.name
            for variant in variants
            for tag in tag_repo.get_asset_tags(variant.asset_id)
        }
    )
    restored_dna: CreativeDNA | None = None
    if record.source_dna_id:
        dna_candidate = db.get(CreativeDNA, record.source_dna_id)
        if dna_candidate is not None and dna_candidate.status == "active":
            restored_dna = dna_candidate

    # 41-01: 若原 Creative 仍存在（如重分析把单条变体移出原族），优先移回原 Creative 而非新建族 C
    existing_source = (
        creative_repo.get(record.source_creative_id)
        if record.source_creative_id
        else None
    )
    if existing_source is not None and existing_source.id != current_target.id:
        restored = existing_source
        if restored.dna_id is None and restored_dna is not None:
            restored.dna_id = restored_dna.id
        for variant in variants:
            variant_repo.move_to_creative(variant, restored.id)
        recompute_creative_representative(db, restored)
    else:
        restored = creative_repo.create(
            name=restored_name,
            representative_embedding=mean_embeddings(member_vectors),
            embedding_count=len(member_vectors),
            representative_text=" ".join([restored_name, *restored_tags]),
        )
        if restored_dna is not None:
            restored.dna_id = restored_dna.id
        for variant in variants:
            variant_repo.move_to_creative(variant, restored.id)

    # 41-04: 若 target 的 DNA 是本次合并从 source 继承且未经后续人工修改，随撤销一并回滚
    reverted_target_dna: CreativeDNA | None = None
    if _should_revert_inherited_target_dna(db, record, current_target):
        reverted_target_dna = restored_dna or db.get(CreativeDNA, record.source_dna_id)
        current_target.dna_id = None
        EditLogRepository(db).record(
            entity_type="creative",
            entity_id=current_target.id,
            action="revert_inherit_dna",
            field="dna_id_inherit",
            old_value=(
                f"{reverted_target_dna.code} {reverted_target_dna.name}"
                if reverted_target_dna is not None
                else str(record.source_dna_id)
            ),
            new_value="",
        )

    recompute_creative_representative(db, current_target)

    # 关键：在 current_target 上记录 action="split"（非 auto: 前缀），
    # judge_calibration 会自动把本次撤销计入 merge_pair / cluster 改判率。
    # 显式保证 created_at 严格晚于原自动合并记录（避免 Postgres 同事务内
    # func.now() 相同导致 judge_calibration 的 created_at > log.created_at 漏计）。
    undo_now = datetime.now(timezone.utc)
    if record.created_at is not None and undo_now <= record.created_at:
        undo_now = record.created_at + timedelta(microseconds=1)
    db.add(
        EditLog(
            entity_type="creative",
            entity_id=current_target.id,
            action="split",
            field="auto_merge_undo",
            old_value=f"{current_target.name}: {len(variants)} variant(s)",
            new_value=f"{restored.name} ({restored.id})",
            created_at=undo_now,
        )
    )
    db.flush()
    _upsert_undo_split_ruling(db, current_target, restored, reason=reason)

    record.undone_at = undo_now
    record.undone_creative_id = restored.id
    record.undo_reason = reason.strip()
    if commit:
        db.commit()
    else:
        db.flush()

    try:
        graph_sync.get_graph_repository(settings).split_variants(
            restored.id,
            restored.name,
            [variant.id for variant in variants],
        )
    except Exception as exc:  # noqa: BLE001
        logger.warning("Neo4j undo split 同步失败: %s", exc)
    if restored_dna is not None:
        try:
            dna_repo = DnaRepository(db)
            graph_sync.sync_dna_subgraph(
                settings,
                dna=restored_dna,
                creatives=dna_repo.list_creatives(restored_dna.id),
            )
        except Exception as exc:  # noqa: BLE001
            logger.warning("Neo4j undo DNA 同步失败: %s", exc)
    rebuild_mirror(db, commit=commit)

    return restored, _record_to_dto(db, cast(AutoMergeRecord, record))
