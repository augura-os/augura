"""Add auto_merge_records table for reversible auto-merge and cluster-attach audit.

Revision ID: 0026_auto_merge_records
Revises: 0025_observation_lifecycle
Create Date: 2026-11-28
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects.postgresql import JSONB

from alembic import op

revision: str = "0026_auto_merge_records"
down_revision: str | None = "0025_observation_lifecycle"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.create_table(
        "auto_merge_records",
        sa.Column("id", sa.String(length=36), primary_key=True),
        sa.Column("kind", sa.String(length=24), server_default="merge", nullable=False),
        sa.Column("target_creative_id", sa.String(length=36), nullable=True),
        sa.Column(
            "target_creative_name", sa.String(length=512), server_default="", nullable=False
        ),
        sa.Column("source_creative_id", sa.String(length=36), nullable=True),
        sa.Column(
            "source_creative_name", sa.String(length=512), server_default="", nullable=False
        ),
        sa.Column("source_dna_id", sa.String(length=36), nullable=True),
        sa.Column("moved_variant_ids", JSONB, server_default="[]", nullable=False),
        sa.Column("evidence", sa.Text(), server_default="", nullable=False),
        sa.Column("undone_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("undone_creative_id", sa.String(length=36), nullable=True),
        sa.Column("undo_reason", sa.Text(), server_default="", nullable=False),
        sa.Column(
            "created_at",
            sa.DateTime(timezone=True),
            server_default=sa.func.now(),
            nullable=False,
        ),
        sa.Column(
            "updated_at",
            sa.DateTime(timezone=True),
            server_default=sa.func.now(),
            nullable=False,
        ),
        sa.ForeignKeyConstraint(
            ["target_creative_id"], ["creatives.id"], ondelete="SET NULL"
        ),
        sa.ForeignKeyConstraint(
            ["source_dna_id"], ["creative_dnas.id"], ondelete="SET NULL"
        ),
        sa.ForeignKeyConstraint(
            ["undone_creative_id"], ["creatives.id"], ondelete="SET NULL"
        ),
    )
    op.create_index(
        "ix_auto_merge_records_created_at", "auto_merge_records", ["created_at"]
    )
    op.create_index(
        "ix_auto_merge_records_target_creative_id",
        "auto_merge_records",
        ["target_creative_id"],
    )
    op.create_index(
        "ix_auto_merge_records_undone_at", "auto_merge_records", ["undone_at"]
    )


def downgrade() -> None:
    op.drop_index("ix_auto_merge_records_undone_at", table_name="auto_merge_records")
    op.drop_index(
        "ix_auto_merge_records_target_creative_id", table_name="auto_merge_records"
    )
    op.drop_index("ix_auto_merge_records_created_at", table_name="auto_merge_records")
    op.drop_table("auto_merge_records")
