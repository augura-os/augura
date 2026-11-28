"""Phase 2: longest contiguous run, center-crop alignment, and tier2_factor upgrades."""
from __future__ import annotations

from app.services.merge_measure import tier2_factor
from app.services.variant_diff import (
    VariantDiff,
    VideoMeta,
    align_sequences,
    align_with_center_crop,
)


def _meta(w: int = 1080, h: int = 1920, duration: float = 30.0) -> VideoMeta:
    return VideoMeta(width=w, height=h, duration=duration, has_audio=True)


class TestContiguousRunAndCenterCrop:
    def test_longest_contiguous_run_computed_for_contiguous_and_fragmented(self) -> None:
        # 2 contiguous frames (0..1), 1 wide-hamming gap (bit_count=32), 7 contiguous frames (3..9)
        f0 = 0x0000000000000000
        f1 = 0x0000000000000001
        gap_a = 0xFFFFFFFF00000000
        gap_b = 0x00000000FFFFFFFF
        tail = [0x1111111111111111 + i for i in range(7)]
        diff = align_sequences([f0, f1, gap_a, *tail], [f0, f1, gap_b, *tail])
        assert diff.longest_contiguous_run_sec == 7.0
        assert diff.divergent_segments == [(2.0, 3.0)]

    def test_center_crop_rescues_cropped_footage_and_rejects_unrelated(self) -> None:
        full_a = [0x0F0F0F0F0F0F0F0F ^ (i << 56) for i in range(10)]
        full_b = [0xF0F0F0F0F0F0F0F0 ^ (i << 56) for i in range(10)]
        crop_a = [0x123456789ABCDEF0 ^ (i << 56) for i in range(10)]
        crop_b = list(crop_a)
        # Flip 32 bits at frame 8 so Hamming distance = 32 (> DEFAULT_MAX_HAMMING=10)
        crop_b[8] ^= 0xFFFFFFFF

        diff = align_with_center_crop(full_a, full_b, crop_a, crop_b)
        assert diff.center_crop_matched is True
        assert diff.aligned_fraction == 0.90
        assert len(diff.divergent_segments) == 1

        unrelated = align_with_center_crop(
            full_a,
            full_b,
            crop_a,
            [x ^ 0xFFFFFFFFFFFFFFFF for x in crop_a],
        )
        assert unrelated.center_crop_matched is False
        assert unrelated.aligned_fraction == 0.0

    def test_tier2_factor_shared_footage_and_center_crop(self) -> None:
        # Hook swap A-B variant: 14s divergent intro hook + 8s shared disaster ending = 22s (aligned 0.36)
        hook_swap = VariantDiff(
            aligned_fraction=8.0 / 22.0,
            unmatched_prefix_sec=14.0,
            unmatched_suffix_sec=0.0,
            divergent_segments=[],
            longest_contiguous_run_sec=8.0,
        )
        assert tier2_factor(hook_swap, _meta(), _meta(duration=22.0)) == "shared-footage"

        # Too fragmented (>2 divergent segments) must be rejected
        choppy = VariantDiff(
            aligned_fraction=0.45,
            unmatched_prefix_sec=5.0,
            unmatched_suffix_sec=0.0,
            divergent_segments=[(1.0, 2.0), (4.0, 5.0), (7.0, 8.0)],
            longest_contiguous_run_sec=7.0,
        )
        assert tier2_factor(choppy, _meta(), _meta()) is None

        # Short contiguous run (<6s) must stay rejected
        short_run = VariantDiff(
            aligned_fraction=0.40,
            unmatched_prefix_sec=6.0,
            unmatched_suffix_sec=0.0,
            divergent_segments=[],
            longest_contiguous_run_sec=4.0,
        )
        assert tier2_factor(short_run, _meta(), _meta()) is None

        # Clean center crop match (>=75%) accepted
        crop_match = VariantDiff(
            aligned_fraction=0.80,
            unmatched_prefix_sec=0.0,
            unmatched_suffix_sec=0.0,
            divergent_segments=[(3.0, 4.0)],
            longest_contiguous_run_sec=5.0,
            center_crop_matched=True,
        )
        assert tier2_factor(crop_match, _meta(), _meta(w=1920, h=1080)) == "center-crop-match"
