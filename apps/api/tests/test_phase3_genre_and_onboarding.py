"""Phase 3 tests: compact graph edge dedup, RPG/Match-3 taxonomy & genre priors, draft AI test."""
from __future__ import annotations

import uuid
from types import SimpleNamespace

from sqlalchemy import select
from sqlalchemy.orm import Session

from app.api.routes.settings import test_ai_connection as run_test_ai_connection
from app.config import Settings
from app.models import (
    Creative,
    CreativeAsset,
    CreativeVariant,
    GraphEdge,
    Tag,
    TagAssignment,
)
from app.repositories.graph_mirror import rebuild_mirror
from app.repositories.settings import SettingsRepository
from app.schemas.settings import AiTestRequest
from app.services import fingerprint_card, ip_pack, markets
from app.services import settings as settings_service
from app.services.fingerprint_card import build_card, match_cards, parse_card
from app.services.settings import AIConfig


class TestGenreSupport:
    def test_resolve_generic_tokens_merges_genre_vocabulary(
        self, db_session: Session
    ) -> None:
        SettingsRepository(db_session).set(settings_service.GENRE_SETTING, "rpg")
        tokens_rpg = markets.resolve_generic_tokens(db_session)
        assert {"gacha", "boss", "ssr", "summon"}.issubset(tokens_rpg)
        assert "village" in tokens_rpg

        SettingsRepository(db_session).set(settings_service.GENRE_SETTING, "match3")
        tokens_m3 = markets.resolve_generic_tokens(db_session)
        assert {"match3", "puzzle", "blast", "tile"}.issubset(tokens_m3)

    def test_rpg_and_match3_cards_parse_and_match(self) -> None:
        assert "rpg" in ip_pack.CREATIVE_FAMILIES
        assert "rpg" in ip_pack.SKELETONS
        assert "pz-match3-combo-blast" in ip_pack.SKELETONS["puzzle"]

        rpg_card_a = parse_card(
            {
                "family": "rpg",
                "track_candidates": [{"track": "gacha-showcase", "evidence": "10x pull"}],
                "skeleton": "rpg-gacha-pull",
                "ending": "success",
                "loop_signature": "gacha-rpg",
                "hook_fingerprint": "10x SSR pull",
                "gameplay_fingerprint": "Hero roster showcase",
            }
        )
        rpg_card_b = parse_card(
            {
                "family": "rpg",
                "track": "gacha-showcase",
                "skeleton": "rpg-gacha-pull",
                "ending": "success",
                "loop_signature": "gacha-rpg",
                "hook_fingerprint": "Different VA opener",
                "gameplay_fingerprint": "Same 10x pull flow",
            }
        )
        assert rpg_card_a is not None and rpg_card_b is not None
        assert match_cards(rpg_card_a, rpg_card_b) == "same_variant_family"

    def test_build_card_injects_genre_prior(self, monkeypatch) -> None:
        captured: list[str] = []

        def fake_complete(_config: AIConfig, *, system: str, user: str, max_tokens: int = 1200):  # noqa: ARG001
            captured.append(user)
            return {
                "family": "rpg",
                "track": "boss-progression",
                "skeleton": "rpg-boss-raid-fail",
                "ending": "fail",
                "loop_signature": "boss-fight",
                "hook_fingerprint": "boss hit",
                "gameplay_fingerprint": "wipeout",
            }

        monkeypatch.setattr(fingerprint_card, "complete_json", fake_complete)
        cfg = AIConfig(api_key="k", base_url="", vision_model="m", embedding_model="")
        card = build_card(cfg, "Boss battle fail", project_genre="rpg")
        assert card is not None and card.family == "rpg"
        assert "【项目品类先验】本项目品类为 rpg（默认主族：rpg）" in captured[0]


class TestDraftAiTestConnection:
    def test_draft_credentials_used_without_persisting(
        self, db_session: Session, monkeypatch
    ) -> None:
        SettingsRepository(db_session).set(settings_service.API_KEY_SETTING, "sk-saved")
        SettingsRepository(db_session).set(
            settings_service.BASE_URL_SETTING, "https://api.openai.com/v1"
        )
        db_session.flush()

        seen: list[AIConfig] = []

        def fake_test(config: AIConfig, *, vision_model: str | None = None):  # noqa: ARG001
            seen.append(config)
            return SimpleNamespace(ok=True, message="ok", code="", params={})

        monkeypatch.setattr(
            "app.api.routes.settings.test_provider_connection", fake_test
        )
        res = run_test_ai_connection(
            AiTestRequest(
                api_key="sk-draft-override",
                base_url="https://api.kimi.com/coding/v1/",
                vision_model="kimi-for-coding",
            ),
            db=db_session,
            settings=Settings(),
        )
        assert res.data is not None and res.data.ok is True
        assert len(seen) == 1
        assert seen[0].api_key == "sk-draft-override"
        assert seen[0].base_url == "https://api.kimi.com/coding/v1"
        # DB remains untouched
        assert (
            SettingsRepository(db_session).get(settings_service.API_KEY_SETTING)
            == "sk-saved"
        )


class TestMirrorEdgeDedup:
    def test_rebuild_mirror_handles_repeated_edges_cleanly(
        self, db_session: Session
    ) -> None:
        creative = Creative(id=str(uuid.uuid4()), name="c-mirror")
        asset = CreativeAsset(
            id=str(uuid.uuid4()),
            filename="c-mirror.mp4",
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
        tag = Tag(id=str(uuid.uuid4()), name="tag-mirror")
        db_session.add_all([creative, asset, tag])
        db_session.flush()
        variant = CreativeVariant(
            id=str(uuid.uuid4()),
            creative_id=creative.id,
            asset_id=asset.id,
            name="v1",
        )
        db_session.add(variant)
        db_session.add(
            TagAssignment(
                id=str(uuid.uuid4()),
                asset_id=asset.id,
                tag_id=tag.id,
            )
        )
        db_session.flush()
        rebuild_mirror(db_session, commit=False)
        edges = list(db_session.scalars(select(GraphEdge)).all())
        edge_ids = [edge.id for edge in edges]
        assert len(edge_ids) == len(set(edge_ids))
