"""Adversarial regression tests for PR #41 review findings (41-01/02/03/04/05/08/09)."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import MagicMock

import pytest

from app.exceptions import ApiError
from app.services import family_bootstrap, merge_measure, merge_ops
from app.services.variant_diff import VariantDiff, VideoMeta


# ---------------------------------------------------------------------------
# 41-05: shared-footage must enforce same frame aspect ratio
# ---------------------------------------------------------------------------
def test_41_05_shared_footage_rejects_cross_aspect_ratio() -> None:
    diff = VariantDiff(
        aligned_fraction=0.40,
        unmatched_prefix_sec=0.0,
        unmatched_suffix_sec=0.0,
        divergent_segments=[],
        resolution_changed=True,
        longest_contiguous_run_sec=8.0,
        center_crop_matched=False,
    )
    portrait = VideoMeta(width=1080, height=1920, duration=20.0, has_audio=True)
    landscape = VideoMeta(width=1920, height=1080, duration=20.0, has_audio=True)
    assert merge_measure.tier2_factor(diff, portrait, landscape) is None


def test_41_05_shared_footage_allows_same_aspect_ratio_scaled() -> None:
    diff = VariantDiff(
        aligned_fraction=0.40,
        unmatched_prefix_sec=0.0,
        unmatched_suffix_sec=0.0,
        divergent_segments=[],
        resolution_changed=True,
        longest_contiguous_run_sec=8.0,
        center_crop_matched=False,
    )
    hd = VideoMeta(width=1080, height=1920, duration=20.0, has_audio=True)
    sd = VideoMeta(width=720, height=1280, duration=20.0, has_audio=True)
    assert merge_measure.tier2_factor(diff, hd, sd) == "shared-footage"


def test_41_05_shared_footage_rejects_missing_resolution() -> None:
    diff = VariantDiff(
        aligned_fraction=0.50,
        unmatched_prefix_sec=0.0,
        unmatched_suffix_sec=0.0,
        divergent_segments=[],
        longest_contiguous_run_sec=10.0,
    )
    unknown = VideoMeta(width=0, height=0, duration=20.0, has_audio=True)
    known = VideoMeta(width=1080, height=1920, duration=20.0, has_audio=True)
    assert merge_measure.tier2_factor(diff, unknown, known) is None


# ---------------------------------------------------------------------------
# 41-08: _rescue_scatter parses prompt-compliant JSON without new_families
# ---------------------------------------------------------------------------
def test_41_08_rescue_scatter_accepts_response_without_new_families(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        family_bootstrap,
        "complete_json",
        lambda *args, **kwargs: {
            "assign_to_existing": [{"family": "反转逃生", "member_ids": ["c3"]}]
        },
    )
    proposals = [{"name": "反转逃生", "core_mechanic": "逃生", "member_ids": ["c1", "c2"]}]
    attaches: list[dict] = []
    scatter = [{"id": "c3", "summary": "落散素材"}]

    family_bootstrap._rescue_scatter(
        config=MagicMock(),
        scatter=scatter,
        existing_desc="[]",
        proposals=proposals,
        attaches=attaches,
        confirmed_by_code={},
    )
    assert proposals[0]["member_ids"] == ["c1", "c2", "c3"]


def test_41_08_parse_response_still_requires_new_families_by_default() -> None:
    assert (
        family_bootstrap._parse_response({"assign_to_existing": []}, {"c1"})
        is None
    )
    assert family_bootstrap._parse_response(
        {"assign_to_existing": []}, {"c1"}, require_new_families=False
    ) == ([], [])


# ---------------------------------------------------------------------------
# 41-09: same-batch assign_to_existing referencing new_families preserves members
# ---------------------------------------------------------------------------
def test_41_09_same_batch_assignment_to_new_family_not_dropped(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    profiles = [
        {"id": "c1", "name": "A1"},
        {"id": "c2", "name": "A2"},
    ]
    monkeypatch.setattr(family_bootstrap, "_unassigned_profiles", lambda db: profiles)
    monkeypatch.setattr(family_bootstrap, "_precluster_profiles", lambda db, p: p)
    monkeypatch.setattr(family_bootstrap, "_confirmed_families", lambda db: [])
    monkeypatch.setattr(
        family_bootstrap,
        "_propose_batch",
        lambda config, existing_desc, batch: (
            [{"name": "新族A", "core_mechanic": "核心", "note": "", "member_ids": ["c1"]}],
            [{"existing_dna_code": "", "family": "新族A", "member_ids": ["c2", "c1"]}],
        ),
    )
    monkeypatch.setattr(family_bootstrap, "_rescue_scatter", lambda *a, **kw: None)
    monkeypatch.setattr(family_bootstrap, "_mark_overlaps", lambda *a, **kw: None)
    monkeypatch.setattr(family_bootstrap, "clear_bootstrap_suggestions", lambda db: None)

    saved_payloads: list[dict] = []
    monkeypatch.setattr(
        family_bootstrap,
        "_mark_overlaps",
        lambda cfg, props: saved_payloads.extend(props),
    )
    fake_db = MagicMock()

    count = family_bootstrap.suggest_families(fake_db, SimpleNamespace(api_key="test-key"))
    assert count == 1
    assert len(saved_payloads) == 1
    assert saved_payloads[0]["name"] == "新族A"
    assert saved_payloads[0]["member_ids"] == ["c1", "c2"]


# ---------------------------------------------------------------------------
# 41-02: partial variant set must be rejected by _resolve_undo_state
# ---------------------------------------------------------------------------
def test_41_02_partial_variant_set_cannot_undo(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    record = SimpleNamespace(
        undone_at=None,
        moved_variant_ids=["v1", "v2"],
    )
    fake_variant = SimpleNamespace(id="v1", creative_id="tgt-1")

    class FakeVariantRepo:
        def __init__(self, db):
            pass

        def get_many(self, ids):
            assert ids == ["v1", "v2"]
            return [fake_variant]

    monkeypatch.setattr(merge_ops, "VariantRepository", FakeVariantRepo)
    target, variants, total = merge_ops._resolve_undo_state(MagicMock(), record)
    assert target is None
    assert variants == []
    assert total == 0


# ---------------------------------------------------------------------------
# 41-01 + 41-03 + 41-04: undo_auto_merge row lock, restore to existing source,
# and conditional target DNA rollback
# ---------------------------------------------------------------------------
def test_41_01_03_undo_restores_to_existing_source_with_for_update(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    now = datetime.now(timezone.utc)
    record = SimpleNamespace(
        id="rec-1",
        kind="cluster",
        target_creative_id="creative-B",
        target_creative_name="Creative B",
        source_creative_id="creative-A",
        source_creative_name="Creative A",
        source_dna_id=None,
        moved_variant_ids=["v1"],
        evidence="shared-footage",
        created_at=now - timedelta(seconds=5),
        undone_at=None,
        undone_creative_id=None,
        undo_reason="",
    )
    creative_a = SimpleNamespace(id="creative-A", name="Creative A", dna_id="dna-1")
    creative_b = SimpleNamespace(id="creative-B", name="Creative B", dna_id=None)
    v1 = SimpleNamespace(id="v1", creative_id="creative-B", asset_id="a1", embedding=[0.1, 0.2])

    captured_stmts: list = []

    class FakeScalarsResult:
        def __init__(self, value):
            self._value = value

        def first(self):
            return self._value

    class FakeDB:
        def scalars(self, stmt):
            captured_stmts.append(stmt)
            return FakeScalarsResult(record if len(captured_stmts) == 1 else None)

        def get(self, model, pk):
            return None

        def add(self, obj):
            pass

        def flush(self):
            pass

        def commit(self):
            pass

    moved_calls: list[tuple[str, str]] = []
    created_calls: list[str] = []

    class FakeCreativeRepo:
        def __init__(self, db):
            pass

        def get(self, cid):
            return {"creative-A": creative_a, "creative-B": creative_b}.get(cid)

        def variant_count(self, cid):
            return 2

        def name_exists(self, name):
            return False

        def create(self, **kwargs):
            created_calls.append(kwargs["name"])
            raise AssertionError("Should restore into existing Creative A, not create Creative C")

    class FakeVariantRepo:
        def __init__(self, db):
            pass

        def get_many(self, ids):
            return [v1]

        def move_to_creative(self, variant, target_id):
            variant.creative_id = target_id
            moved_calls.append((variant.id, target_id))

    class FakeTagRepo:
        def __init__(self, db):
            pass

        def get_asset_tags(self, asset_id):
            return []

    recomputed: list[str] = []
    monkeypatch.setattr(merge_ops, "CreativeRepository", FakeCreativeRepo)
    monkeypatch.setattr(merge_ops, "VariantRepository", FakeVariantRepo)
    monkeypatch.setattr(merge_ops, "TagRepository", FakeTagRepo)
    monkeypatch.setattr(
        merge_ops,
        "recompute_creative_representative",
        lambda db, creative: recomputed.append(creative.id),
    )
    monkeypatch.setattr(merge_ops, "_upsert_undo_split_ruling", lambda *a, **kw: None)
    monkeypatch.setattr(merge_ops, "rebuild_mirror", lambda *a, **kw: None)
    monkeypatch.setattr(
        merge_ops.graph_sync,
        "get_graph_repository",
        lambda settings: SimpleNamespace(split_variants=lambda *a, **kw: None),
    )

    restored, _dto = merge_ops.undo_auto_merge(FakeDB(), MagicMock(), "rec-1", commit=False)
    # 41-03: FOR UPDATE lock applied on AutoMergeRecord query
    assert len(captured_stmts) >= 1
    assert getattr(captured_stmts[0], "_for_update_arg", None) is not None
    # 41-01: restored into existing Creative A without creating a new Creative C
    assert restored.id == "creative-A"
    assert created_calls == []
    assert moved_calls == [("v1", "creative-A")]
    assert "creative-A" in recomputed and "creative-B" in recomputed


def test_41_04_should_revert_inherited_target_dna_respects_human_override() -> None:
    now = datetime.now(timezone.utc)
    record = SimpleNamespace(
        kind="merge",
        target_creative_id="tgt-1",
        source_dna_id="dna-20",
        target_dna_id_before=None,
        dna_inherited=True,
        created_at=now,
    )
    target = SimpleNamespace(id="tgt-1", dna_id="dna-20")

    class FakeScalarsResult:
        def __init__(self, value):
            self._value = value

        def first(self):
            return self._value

    # Case 1: this record explicitly inherited DNA and has no later human edit.
    db_revert = MagicMock()
    db_revert.scalars.side_effect = [FakeScalarsResult(None)]
    assert merge_ops._should_revert_inherited_target_dna(db_revert, record, target) is True

    # Case 2: a later human DNA change must not be clobbered.
    db_keep = MagicMock()
    db_keep.scalars.side_effect = [
        FakeScalarsResult(SimpleNamespace(field="dna_id")),
    ]
    assert merge_ops._should_revert_inherited_target_dna(db_keep, record, target) is False


def test_41_04_non_inherited_or_legacy_merge_never_guesses_from_history() -> None:
    target = SimpleNamespace(id="tgt-1", dna_id="dna-20")
    base = {
        "kind": "merge",
        "target_creative_id": "tgt-1",
        "source_dna_id": "dna-20",
        "created_at": datetime.now(timezone.utc),
    }
    for snapshot in (
        {"target_dna_id_before": "dna-20", "dna_inherited": False},
        {"target_dna_id_before": None, "dna_inherited": False},
        {"target_dna_id_before": None, "dna_inherited": None},
    ):
        db = MagicMock()
        record = SimpleNamespace(**base, **snapshot)
        assert merge_ops._should_revert_inherited_target_dna(db, record, target) is False
        db.scalars.assert_not_called()


def test_41_02_undo_raises_409_when_variant_missing(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    record = SimpleNamespace(
        id="rec-missing",
        undone_at=None,
        moved_variant_ids=["v1", "v2"],
    )

    class FakeScalarsResult:
        def first(self):
            return record

    class FakeDB:
        def scalars(self, stmt):
            return FakeScalarsResult()

    class FakeVariantRepo:
        def __init__(self, db):
            pass

        def get_many(self, ids):
            return [SimpleNamespace(id="v1", creative_id="tgt-1")]

    monkeypatch.setattr(merge_ops, "VariantRepository", FakeVariantRepo)
    with pytest.raises(ApiError) as exc_info:
        merge_ops.undo_auto_merge(FakeDB(), MagicMock(), "rec-missing", commit=False)
    assert exc_info.value.status_code == 409
    assert exc_info.value.code == "auto_merge_variants_unavailable"
