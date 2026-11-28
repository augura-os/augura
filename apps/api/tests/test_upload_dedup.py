"""Tests for upload dedup (AssetRepository.existing_filenames & concurrent ingest)."""
from __future__ import annotations

import io
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from fastapi import UploadFile
from sqlalchemy import create_engine, delete, select
from sqlalchemy.orm import Session

from app.config import Settings
from app.models import AnalysisJob, CreativeAsset
from app.repositories.assets import AssetRepository
from app.services.ingest import ingest_files


def _seed_asset(db: Session, filename: str) -> None:
    db.add(
        CreativeAsset(
            id=str(uuid.uuid4()),
            filename=filename,
            file_type="video",
            storage_key=f"test/{uuid.uuid4()}",
        )
    )
    db.flush()


def test_existing_filenames(db_session: Session) -> None:
    _seed_asset(db_session, "KS_EN-260701-a-竖.mp4")
    _seed_asset(db_session, "KS_EN-260702-b-竖.mp4")
    repo = AssetRepository(db_session)
    result = repo.existing_filenames(
        ["KS_EN-260701-a-竖.mp4", "KS_EN-260703-c-竖.mp4", "KS_EN-260702-b-竖.mp4"]
    )
    assert result == {"KS_EN-260701-a-竖.mp4", "KS_EN-260702-b-竖.mp4"}


def test_existing_filenames_empty_input(db_session: Session) -> None:
    assert AssetRepository(db_session).existing_filenames([]) == set()


def test_existing_filenames_substring_no_match(db_session: Session) -> None:
    _seed_asset(db_session, "KS_EN-260701-a-竖.mp4")
    repo = AssetRepository(db_session)
    # 精确匹配：子串/前缀不算重复
    assert repo.existing_filenames(["KS_EN-260701-a.mp4"]) == set()


class _SlowFakeStorage:
    """Mock MinIO storage with a slight delay to force concurrent overlap."""

    def __init__(self) -> None:
        self.calls: list[str] = []
        self._lock = threading.Lock()

    def put_bytes(self, key: str, data: bytes, mime_type: str) -> None:
        time.sleep(0.15)
        with self._lock:
            self.calls.append(key)


def test_concurrent_ingest_same_filename_dedups(test_db_url: str) -> None:
    engine = create_engine(test_db_url)
    filename = f"concurrent-dedup-{uuid.uuid4().hex[:8]}.mp4"
    storage = _SlowFakeStorage()
    settings = Settings()
    barrier = threading.Barrier(2)

    def _run_upload():
        upload = UploadFile(filename=filename, file=io.BytesIO(b"video-bytes"))
        barrier.wait(timeout=5)
        with Session(engine) as session:
            return ingest_files(session, settings, storage, [upload])  # type: ignore[arg-type]

    try:
        with ThreadPoolExecutor(max_workers=2) as pool:
            fut_a = pool.submit(_run_upload)
            fut_b = pool.submit(_run_upload)
            out_a = fut_a.result(timeout=15)
            out_b = fut_b.result(timeout=15)

        total_created = len(out_a.created) + len(out_b.created)
        total_skipped = len(out_a.skipped) + len(out_b.skipped)
        assert total_created == 1
        assert total_skipped == 1
        skipped = out_a.skipped[0] if out_a.skipped else out_b.skipped[0]
        assert skipped.code == "upload_duplicate"
        assert len(storage.calls) == 1

        with Session(engine) as verify_session:
            assets = list(
                verify_session.scalars(
                    select(CreativeAsset).where(CreativeAsset.filename == filename)
                ).all()
            )
            assert len(assets) == 1
            jobs = list(
                verify_session.scalars(
                    select(AnalysisJob).where(AnalysisJob.asset_id == assets[0].id)
                ).all()
            )
            assert len(jobs) == 1
    finally:
        with Session(engine) as cleanup_session:
            cleanup_session.execute(
                delete(CreativeAsset).where(CreativeAsset.filename == filename)
            )
            cleanup_session.commit()
        engine.dispose()
