"""Phase 1 tests: DNA classifier rule layer auto-assign (votes=3) and safety gates."""

from __future__ import annotations

import json
import uuid
from pathlib import Path

import pytest
from sqlalchemy.orm import Session

from app.models import (
    AnalysisResult,
    Creative,
    CreativeAsset,
    CreativeDNA,
    CreativeVariant,
)
from app.repositories.settings import SettingsRepository
from app.services import dna_classifier, judge_pipeline


@pytest.fixture(autouse=True)
def _reset_keyword_cache() -> None:
    dna_classifier._tables.expires_at = 0.0


def _make_dna(
    db: Session,
    *,
    code: str,
    name: str,
    core_mechanic: str = "",
    hook_prototype: str = "",
    keywords: list[str] | None = None,
) -> CreativeDNA:
    dna = CreativeDNA(
        id=str(uuid.uuid4()),
        code=code,
        name=name,
        core_mechanic=core_mechanic,
        hook_prototype=hook_prototype,
        keywords=keywords or [],
    )
    db.add(dna)
    db.flush()
    return dna


class TestRuleKeywordAutoAssign:
    def test_unique_mechanic_and_hook_promotes_to_votes_3(
        self, db_session: Session
    ) -> None:
        SettingsRepository(db_session).set(
            "rule_keywords:mechanic", json.dumps(["倍增门"])
        )
        SettingsRepository(db_session).set(
            "rule_keywords:hook", json.dumps(["数字对比"])
        )
        dna = _make_dna(
            db_session,
            code="D01",
            name="倍增跑道",
            core_mechanic="倍增门选择",
            hook_prototype="数字对比开场",
        )
        _make_dna(
            db_session,
            code="D02",
            name="拔针解谜",
            core_mechanic="拔针机关",
            hook_prototype="困兽营救",
        )

        sugg = dna_classifier._rule_suggest(
            "数字对比展示红蓝门", "角色穿过倍增门收集小兵", db_session
        )
        assert sugg is not None
        assert sugg.dna.id == dna.id
        assert sugg.votes == 3

    def test_unique_mechanic_without_competing_hook_promotes_to_votes_3(
        self, db_session: Session
    ) -> None:
        SettingsRepository(db_session).set(
            "rule_keywords:mechanic", json.dumps(["围栏防御"])
        )
        dna = _make_dna(
            db_session,
            code="D03",
            name="围栏防守",
            core_mechanic="围栏防御",
            hook_prototype="尸潮逼近",
        )

        sugg = dna_classifier._rule_suggest(
            "开场建造营地", "玩家修筑围栏防御抵挡进攻", db_session
        )
        assert sugg is not None
        assert sugg.dna.id == dna.id
        assert sugg.votes == 3

    def test_competing_hook_downgrades_to_votes_2(self, db_session: Session) -> None:
        SettingsRepository(db_session).set(
            "rule_keywords:mechanic", json.dumps(["围栏防御"])
        )
        SettingsRepository(db_session).set(
            "rule_keywords:hook", json.dumps(["挨冻救人"])
        )
        dna_a = _make_dna(
            db_session,
            code="D04",
            name="围栏防守",
            core_mechanic="围栏防御",
            hook_prototype="尸潮逼近",
        )
        _make_dna(
            db_session,
            code="D05",
            name="寒冬求生",
            core_mechanic="生火取暖",
            hook_prototype="挨冻救人",
        )

        sugg = dna_classifier._rule_suggest(
            "母女挨冻救人", "切入围栏防御战斗", db_session
        )
        assert sugg is not None
        assert sugg.dna.id == dna_a.id
        assert sugg.votes == 2

    def test_competing_mechanics_fall_through_to_llm(
        self, db_session: Session
    ) -> None:
        SettingsRepository(db_session).set(
            "rule_keywords:mechanic", json.dumps(["塔防"])
        )
        _make_dna(db_session, code="D06", name="海岛塔防", core_mechanic="海岛塔防")
        _make_dna(db_session, code="D07", name="僵尸塔防", core_mechanic="僵尸塔防")

        sugg = dna_classifier._rule_suggest(
            "开场防守", "展示塔防升级过程", db_session
        )
        assert sugg is None


class TestDnaKeywordsAutoAssign:
    """开源默认词表为空时，直接利用 CreativeDNA.keywords 与 core_mechanic。"""

    def test_two_unique_keywords_promote_to_votes_3(
        self, db_session: Session
    ) -> None:
        dna = _make_dna(
            db_session,
            code="D30",
            name="围栏守城",
            core_mechanic="守城建造",
            keywords=["栅栏", "僵尸撞墙", "修补城墙"],
        )
        _make_dna(
            db_session,
            code="D31",
            name="二合经营",
            core_mechanic="物品合成",
            keywords=["合成升级", "订单交付"],
        )

        sugg = dna_classifier._rule_suggest(
            "僵尸撞墙破防", "主角赶紧修补城墙防守", db_session
        )
        assert sugg is not None
        assert sugg.dna.id == dna.id
        assert sugg.votes == 3

    def test_single_keyword_stays_suggestion_votes_2(
        self, db_session: Session
    ) -> None:
        dna = _make_dna(
            db_session,
            code="D32",
            name="围栏守城",
            core_mechanic="守城建造",
            keywords=["栅栏", "僵尸撞墙"],
        )
        sugg = dna_classifier._rule_suggest("开场危机", "路边出现栅栏", db_session)
        assert sugg is not None
        assert sugg.dna.id == dna.id
        assert sugg.votes == 2

    def test_competing_dna_keywords_return_none(self, db_session: Session) -> None:
        _make_dna(
            db_session,
            code="D33",
            name="家族甲",
            keywords=["冰冻危机", "生火"],
        )
        _make_dna(
            db_session,
            code="D34",
            name="家族乙",
            keywords=["暴风雪", "伐木"],
        )
        sugg = dna_classifier._rule_suggest(
            "冰冻危机来袭", "赶紧去伐木建房", db_session
        )
        assert sugg is None

    def test_end_to_end_run_dna_assignments_auto_writes(
        self, db_session: Session
    ) -> None:
        dna = _make_dna(
            db_session,
            code="D35",
            name="倍增跑道",
            core_mechanic="数字选择门",
            keywords=["倍增门", "跑道选门"],
        )
        creative = Creative(id=str(uuid.uuid4()), name="runner-gate-01")
        asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="KS_EN-runner.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        db_session.add_all([creative, asset])
        db_session.flush()
        db_session.add(
            CreativeVariant(
                id=str(uuid.uuid4()),
                creative_id=creative.id,
                asset_id=asset.id,
                name=Path(asset.filename).stem,
            )
        )
        db_session.add(
            AnalysisResult(
                id=str(uuid.uuid4()),
                asset_id=asset.id,
                hook="跑道选门开场",
                gameplay="角色穿过数字选择门与倍增门扩军",
            )
        )
        db_session.flush()

        judge_pipeline.run_dna_assignments(
            db_session,
            config=None,
            dry_run=False,
            auto_enabled=True,
            creative_id=creative.id,
            commit=False,
        )
        db_session.flush()
        db_session.expire_all()
        assert db_session.get(Creative, creative.id).dna_id == dna.id
