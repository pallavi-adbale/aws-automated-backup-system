"""Unit tests for the Automated Backup System."""

from __future__ import annotations

import json
import os
import tarfile
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import MagicMock, patch

from src.backup_manager import apply_retention, compute_sha256, create_archive, run_backup
from src.restore_manager import list_backups, restore_backup, verify_backup


class TestAutomatedBackupSystem(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.source_dir = self.root / "app_data"
        self.backup_dir = self.root / "backups"
        self.restore_dir = self.root / "restored"

        self.source_dir.mkdir(parents=True)
        (self.source_dir / "config.yaml").write_text("env: prod\n", encoding="utf-8")
        (self.source_dir / "nested").mkdir()
        (self.source_dir / "nested" / "db_dump.sql").write_text("SELECT 1;\n", encoding="utf-8")
        (self.source_dir / "ignore.tmp").write_text("temp\n", encoding="utf-8")
        (self.source_dir / ".git").mkdir()
        (self.source_dir / ".git" / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_create_archive_manifest_and_excludes(self) -> None:
        archive, manifest, checksum, size_bytes, file_count, _ = create_archive(
            sources=[self.source_dir],
            backup_dir=self.backup_dir,
            prefix="app",
            exclude_patterns=[".git", "*.tmp"],
        )

        self.assertTrue(archive.exists())
        self.assertTrue(manifest.exists())
        self.assertGreater(size_bytes, 0)
        self.assertEqual(file_count, 2)
        self.assertEqual(checksum, compute_sha256(archive))

        meta = json.loads(manifest.read_text(encoding="utf-8"))
        self.assertEqual(meta["sha256"], checksum)
        self.assertEqual(meta["file_count"], 2)

        with tarfile.open(archive, "r:gz") as tar:
            names = tar.getnames()
        self.assertFalse(any("ignore.tmp" in n for n in names))
        self.assertFalse(any(".git" in n for n in names))

    def test_verify_and_restore_roundtrip(self) -> None:
        result = run_backup(sources=[self.source_dir], backup_dir=self.backup_dir, prefix="app")
        archive = Path(result.archive_path)

        ok, msg = verify_backup(archive)
        self.assertTrue(ok, msg)

        extracted = restore_backup(archive, self.restore_dir)
        self.assertGreater(len(extracted), 0)
        restored_config = self.restore_dir / "app_data" / "config.yaml"
        restored_sql = self.restore_dir / "app_data" / "nested" / "db_dump.sql"
        self.assertEqual(restored_config.read_text(encoding="utf-8"), "env: prod\n")
        self.assertEqual(restored_sql.read_text(encoding="utf-8"), "SELECT 1;\n")

    def test_tamper_detection_blocks_restore(self) -> None:
        result = run_backup(sources=[self.source_dir], backup_dir=self.backup_dir, prefix="app")
        archive = Path(result.archive_path)

        # Corrupt the archive bytes
        with archive.open("ab") as handle:
            handle.write(b"corrupted-tail-bytes")

        ok, msg = verify_backup(archive)
        self.assertFalse(ok)
        self.assertIn("CHECKSUM MISMATCH", msg)

        with self.assertRaises(ValueError):
            restore_backup(archive, self.restore_dir)

    def test_retention_keeps_newest_and_prunes_old(self) -> None:
        self.backup_dir.mkdir(parents=True)
        old_time = (datetime.now(timezone.utc) - timedelta(days=30)).timestamp()

        created = []
        for idx in range(4):
            archive, manifest, *_ = create_archive(
                sources=[self.source_dir],
                backup_dir=self.backup_dir,
                prefix="rot",
            )
            ts = old_time + idx * 60
            os.utime(archive, (ts, ts))
            os.utime(manifest, (ts, ts))
            created.append((archive, manifest))

        pruned = apply_retention(
            backup_dir=self.backup_dir,
            prefix="rot",
            retention_days=7,
            keep_last=2,
        )

        self.assertEqual(len(pruned), 2)
        remaining = list_backups(self.backup_dir, prefix="rot")
        self.assertEqual(len(remaining), 2)

    def test_dry_run_creates_no_files(self) -> None:
        result = run_backup(
            sources=[self.source_dir],
            backup_dir=self.backup_dir,
            prefix="dry",
            dry_run=True,
        )
        self.assertTrue(result.dry_run)
        self.assertEqual(result.status, "SUCCESS")
        self.assertFalse(self.backup_dir.exists())

    def test_missing_source_raises(self) -> None:
        with self.assertRaises(FileNotFoundError):
            run_backup(sources=[self.root / "does_not_exist"], backup_dir=self.backup_dir)

    def test_s3_and_sns_integration_mocked(self) -> None:
        mock_client = MagicMock()
        mock_boto3 = MagicMock()
        mock_boto3.client.return_value = mock_client

        with patch.dict("sys.modules", {"boto3": mock_boto3}):
            result = run_backup(
                sources=[self.source_dir],
                backup_dir=self.backup_dir,
                prefix="cloud",
                s3_bucket="demo-backup-bucket",
                s3_prefix="prod",
                sns_topic_arn="arn:aws:sns:ap-south-1:123456789012:backup-alerts",
                aws_region="ap-south-1",
            )

        self.assertIsNotNone(result.s3_uri)
        self.assertTrue(result.s3_uri.startswith("s3://demo-backup-bucket/prod/cloud_"))
        self.assertEqual(mock_client.upload_file.call_count, 2)
        self.assertEqual(mock_client.publish.call_count, 1)


if __name__ == "__main__":
    unittest.main()
