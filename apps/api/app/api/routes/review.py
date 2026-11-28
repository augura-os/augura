"""Review queue route: GET /review/queue."""

from __future__ import annotations

import logging
from datetime import datetime, timezone
from typing import Annotated

from fastapi import APIRouter, Query
from sqlalchemy import select

from app.api.deps import DbDep
from app.config import get_settings
from app.models import Performance
from app.schemas.common import Envelope, ok
from app.schemas.review import (
    HubSkew,
    InterventionDensity,
    InterventionWeek,
    ObservationPage,
    ReviewQueue,
)
from app.services import family_bootstrap
from app.services import intervention as intervention_service
from app.services import judge_calibration as judge_calibration_service
from app.services import review as review_service
from app.services.settings import resolve_ai_config

logger = logging.getLogger(__name__)

router = APIRouter()


@router.get("/review/observations", response_model=Envelope[ObservationPage])
def observation_page(
    db: DbDep,
    status: Annotated[str, Query(pattern="^(observing|actionable)$")] = "observing",
    limit: Annotated[int, Query(ge=1, le=100)] = 50,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> Envelope[ObservationPage]:
    from sqlalchemy import func

    from app.models import ObservationPair
    from app.schemas.review import ObservationPage

    max_date = db.scalar(select(Performance.date).order_by(Performance.date.desc()).limit(1))
    rows = list(db.scalars(select(Performance)).all())
    total = db.scalar(
        select(func.count()).select_from(ObservationPair).where(ObservationPair.status == status)
    ) or 0
    return ok(
        ObservationPage(
            items=review_service.observation_pair_items(
                db,
                max_date=max_date,
                all_performances=rows,
                status=status,
                limit=limit,
                offset=offset,
            ),
            total=total,
        )
    )


@router.get("/review/queue", response_model=Envelope[ReviewQueue])
def review_queue(
    db: DbDep,
    # 合并候选分页（P0b）：返回前 merge_limit 条，总数见 merge_candidates_total
    merge_limit: Annotated[int, Query(ge=1, le=100)] = 20,
) -> Envelope[ReviewQueue]:
    max_date = db.scalar(select(Performance.date).order_by(Performance.date.desc()).limit(1))
    # Preload performances once — per-creative matching then happens in
    # memory instead of a full table scan per creative (N+1).
    all_performances = list(db.scalars(select(Performance)).all())
    merge_candidates, merge_candidates_total = review_service.merge_candidates_page(
        db, limit=merge_limit
    )
    ai_split_merges = review_service.ai_split_merge_items(db)
    density_weeks = [
        InterventionWeek(
            week_start=week.week_start,
            human_rulings=week.human_rulings,
            new_creatives=week.new_creatives,
            density=week.density,
        )
        for week in intervention_service.intervention_density(db)
    ]
    skew = intervention_service.attach_skew(db)
    from sqlalchemy import func

    from app.models import ObservationPair
    from app.repositories.settings import SettingsRepository

    observing_total = db.scalar(
        select(func.count()).select_from(ObservationPair).where(
            ObservationPair.status == "observing"
        )
    ) or 0
    settings = SettingsRepository(db)
    family_hint = review_service.family_bootstrap_hint(db)
    if family_hint.suggest:
        try:
            ai_config = resolve_ai_config(db, get_settings())
            if family_bootstrap.should_auto_bootstrap(db, ai_config):
                family_bootstrap.spawn_bootstrap_async(ai_config)
        except Exception:  # noqa: BLE001 — 自动触发只做后台增强，绝不阻断收件箱查询
            logger.debug("review queue 智能建族自动触发检查失败", exc_info=True)
    return ok(
        ReviewQueue(
            generated_at=datetime.now(timezone.utc),
            low_confidence=review_service.low_confidence_items(db),
            dna_unassigned=review_service.dna_unassigned_items(db),
            merge_candidates=merge_candidates,
            merge_candidates_total=merge_candidates_total,
            ai_split_merges=ai_split_merges,
            observation_pairs=review_service.observation_pair_items(
                db, max_date=max_date, all_performances=all_performances
            ),
            observing_pairs_total=observing_total,
            observation_sync_status=settings.get("observation_sync_status") or "unknown",
            observation_sync_error=settings.get("observation_sync_error"),
            pending_verdicts=review_service.pending_verdict_items(
                db, all_performances=all_performances
            ),
            derivation_reviews=review_service.derivation_review_items(db),
            archive_suggestions=review_service.archive_suggestion_items(db),
            market_conflicts=review_service.market_conflict_items(db),
            threshold_calibrations=review_service.threshold_calibration_items(db),
            market_detects=review_service.market_detect_items(db),
            family_bootstraps=review_service.family_bootstrap_items(db),
            auto_brakes=review_service.auto_brake_items(db),
            rule_keywords=review_service.rule_keyword_items(db),
            distribution_hints=review_service.distribution_hint_items(db),
            family_bootstrap_hint=family_hint,
            judge_stats=judge_calibration_service.judge_stats(db),
            intervention_density=InterventionDensity(
                weeks=density_weeks,
                current=density_weeks[-1] if density_weeks else None,
            ),
            hub_skew=HubSkew(
                attach_total=skew.attach_total,
                creatives_with_attaches=skew.creatives_with_attaches,
                top_creative_name=skew.top_creative_name,
                top_count=skew.top_count,
                top_share=skew.top_share,
            ),
        )
    )
