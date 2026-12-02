"""Record whether each automatic merge inherited the target DNA.

Revision ID: 0027_auto_merge_dna_snapshot
Revises: 0026_auto_merge_records
Create Date: 2026-12-02
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

revision: str = "0027_auto_merge_dna_snapshot"
down_revision: str | None = "0026_auto_merge_records"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column(
        "auto_merge_records",
        sa.Column("target_dna_id_before", sa.String(length=36), nullable=True),
    )
    op.add_column(
        "auto_merge_records",
        sa.Column("dna_inherited", sa.Boolean(), nullable=True),
    )


def downgrade() -> None:
    op.drop_column("auto_merge_records", "dna_inherited")
    op.drop_column("auto_merge_records", "target_dna_id_before")
