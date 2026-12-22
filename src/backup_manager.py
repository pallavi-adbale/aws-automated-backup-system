#!/usr/bin/env python3
"""Automated Backup Manager.

Creates compressed `.tar.gz` archives with SHA-256 integrity manifests,
applies time-based and count-based retention policies, optionally uploads
to AWS S3 (with server-side encryption), and optionally sends AWS SNS
status notifications.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import logging
import os
import sys
import tarfile
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, List, Optional


ARCHIVE_SUFFIX = ".tar.gz"
MANIFEST_SUFFIX = ".manifest.json"
DEFAULT_RETENTION_DAYS = 7
DEFAULT_KEEP_LAST = 5


@dataclass
class BackupResult:
    """Summary of a completed backup run."""

    status: str
    archive_name: str
    archive_path: str
    manifest_path: str
    sha256: str
    size_bytes: int
    file_count: int
    source_paths: List[str]
    created_at: str
    s3_uri: Optional[str] = None
    pruned_archives: List[str] = None  # type: ignore[assignment]
    dry_run: bool = False

    def __post_init__(self) -> None:
        if self.pruned_archives is None:
            self.pruned_archives = []


def setup_logger(log_file: Optional[Path] = None, level: str = "INFO") -> logging.Logger:
    """Configure console (and optional file) logging."""
    logger = logging.getLogger("automated_backup")
    logger.setLevel(getattr(logging, level.upper(), logging.INFO))
    logger.handlers.clear()

    formatter = logging.Formatter(
        fmt="%(asctime)s | %(levelname)-7s | %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    stream_handler = logging.StreamHandler(sys.stdout)
    stream_handler.setFormatter(formatter)
    logger.addHandler(stream_handler)

    if log_file is not None:
        log_file.parent.mkdir(parents=True, exist_ok=True)
        file_handler = logging.FileHandler(log_file, encoding="utf-8")
        file_handler.setFormatter(formatter)
        logger.addHandler(file_handler)

    return logger


def compute_sha256(file_path: Path, chunk_size: int = 1024 * 1024) -> str:
    """Compute SHA-256 hex digest of a file."""
    digest = hashlib.sha256()
    with file_path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(chunk_size), b""):
            digest.update(chunk)
    return digest.hexdigest()


def count_files(paths: List[Path]) -> int:
    """Count regular files across the given paths."""
    total = 0
    for path in paths:
        if path.is_file():
            total += 1
        elif path.is_dir():
            for _, _, filenames in os.walk(path):
                total += len(filenames)
    return total


def _matches_exclude(rel_path: str, patterns: List[str]) -> bool:
    """Return True if any path segment or suffix matches an exclude pattern."""
    parts = Path(rel_path).parts
    for pattern in patterns:
        clean = pattern.strip()
        if not clean:
            continue
        if clean.startswith("*"):
            if rel_path.endswith(clean[1:]):
                return True
        elif clean in parts or rel_path.endswith(clean):
            return True
    return False


def create_archive(
    sources: List[Path],
    backup_dir: Path,
    prefix: str = "backup",
    exclude_patterns: Optional[List[str]] = None,
    dry_run: bool = False,
    logger: Optional[logging.Logger] = None,
) -> tuple[Path, Path, str, int, int, str]:
    """Create a timestamped `.tar.gz` archive and matching JSON manifest."""
    log = logger or logging.getLogger("automated_backup")
    excludes = exclude_patterns or [".git", "__pycache__", "node_modules", "*.tmp", "*.log"]

    missing = [str(src) for src in sources if not src.exists()]
    if missing:
        raise FileNotFoundError(f"Source path(s) do not exist: {', '.join(missing)}")

    now = datetime.now(timezone.utc)
    timestamp = now.strftime("%Y%m%d_%H%M%S_%f")
    archive_name = f"{prefix}_{timestamp}{ARCHIVE_SUFFIX}"
    archive_path = backup_dir / archive_name
    manifest_path = backup_dir / f"{prefix}_{timestamp}{MANIFEST_SUFFIX}"
    created_at = now.isoformat()

    if dry_run:
        estimated_files = count_files(sources)
        log.info("[DRY-RUN] Would create %s from %d source(s) (~%d files)", archive_path, len(sources), estimated_files)
        return archive_path, manifest_path, "DRY_RUN_NO_CHECKSUM", 0, estimated_files, created_at

    backup_dir.mkdir(parents=True, exist_ok=True)
    file_count = 0

    with tarfile.open(archive_path, mode="w:gz") as tar:
        for src in sources:
            resolved_src = src.resolve()

            def _filter(info: tarfile.TarInfo) -> Optional[tarfile.TarInfo]:
                nonlocal file_count
                if _matches_exclude(info.name, excludes):
                    return None
                if info.isfile():
                    file_count += 1
                return info

            tar.add(resolved_src, arcname=resolved_src.name, filter=_filter)

    checksum = compute_sha256(archive_path)
    size_bytes = archive_path.stat().st_size

    manifest: dict[str, Any] = {
        "archive_name": archive_name,
        "created_at": created_at,
        "sha256": checksum,
        "size_bytes": size_bytes,
        "file_count": file_count,
        "sources": [str(s.resolve()) for s in sources],
        "excludes": excludes,
    }
    manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    log.info("Created archive %s (%d bytes, %d files, sha256=%s...)", archive_name, size_bytes, file_count, checksum[:12])
    return archive_path, manifest_path, checksum, size_bytes, file_count, created_at


def _manifest_for_archive(archive_path: Path) -> Path:
    """Return the expected manifest path for a given archive."""
    base = archive_path.name[: -len(ARCHIVE_SUFFIX)]
    return archive_path.with_name(f"{base}{MANIFEST_SUFFIX}")


def apply_retention(
    backup_dir: Path,
    prefix: str = "backup",
    retention_days: int = DEFAULT_RETENTION_DAYS,
    keep_last: int = DEFAULT_KEEP_LAST,
    dry_run: bool = False,
    logger: Optional[logging.Logger] = None,
) -> List[str]:
    """Delete backups older than `retention_days` while always keeping `keep_last` newest."""
    log = logger or logging.getLogger("automated_backup")
    if not backup_dir.exists():
        return []

    archives = sorted(
        backup_dir.glob(f"{prefix}_*{ARCHIVE_SUFFIX}"),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )

    cutoff = datetime.now(timezone.utc) - timedelta(days=retention_days)
    pruned: List[str] = []

    for index, archive in enumerate(archives):
        if index < keep_last:
            continue
        modified_at = datetime.fromtimestamp(archive.stat().st_mtime, tz=timezone.utc)
        if modified_at < cutoff:
            pruned.append(archive.name)
            manifest = _manifest_for_archive(archive)
            if dry_run:
                log.info("[DRY-RUN] Would prune expired backup: %s", archive.name)
            else:
                archive.unlink(missing_ok=True)
                manifest.unlink(missing_ok=True)
                log.info("Pruned expired backup: %s", archive.name)

    return pruned


def upload_to_s3(
    archive_path: Path,
    manifest_path: Path,
    bucket: str,
    s3_prefix: str = "backups",
    region: Optional[str] = None,
    storage_class: str = "STANDARD_IA",
    logger: Optional[logging.Logger] = None,
) -> str:
    """Upload archive and manifest to AWS S3 with AES256 encryption."""
    log = logger or logging.getLogger("automated_backup")
    try:
        import boto3  # type: ignore[import-untyped]
    except ImportError as exc:
        raise RuntimeError("boto3 is required for S3 uploads. Install with: pip install boto3") from exc

    s3 = boto3.client("s3", region_name=region)
    clean_prefix = s3_prefix.strip("/")
    archive_key = f"{clean_prefix}/{archive_path.name}" if clean_prefix else archive_path.name
    manifest_key = f"{clean_prefix}/{manifest_path.name}" if clean_prefix else manifest_path.name

    extra_args = {
        "ServerSideEncryption": "AES256",
        "StorageClass": storage_class,
    }
    s3.upload_file(str(archive_path), bucket, archive_key, ExtraArgs=extra_args)
    s3.upload_file(str(manifest_path), bucket, manifest_key, ExtraArgs={"ServerSideEncryption": "AES256"})

    s3_uri = f"s3://{bucket}/{archive_key}"
    log.info("Uploaded archive and manifest to %s (storage=%s, encryption=AES256)", s3_uri, storage_class)
    return s3_uri


def send_sns_notification(
    topic_arn: str,
    subject: str,
    message: str,
    region: Optional[str] = None,
    logger: Optional[logging.Logger] = None,
) -> None:
    """Publish a backup status alert to an AWS SNS topic."""
    log = logger or logging.getLogger("automated_backup")
    try:
        import boto3  # type: ignore[import-untyped]
    except ImportError as exc:
        raise RuntimeError("boto3 is required for SNS notifications. Install with: pip install boto3") from exc

    sns = boto3.client("sns", region_name=region)
    sns.publish(TopicArn=topic_arn, Subject=subject[:100], Message=message)
    log.info("Published SNS notification to %s", topic_arn)


def run_backup(
    sources: List[Path],
    backup_dir: Path,
    prefix: str = "backup",
    retention_days: int = DEFAULT_RETENTION_DAYS,
    keep_last: int = DEFAULT_KEEP_LAST,
    exclude_patterns: Optional[List[str]] = None,
    s3_bucket: Optional[str] = None,
    s3_prefix: str = "backups",
    s3_storage_class: str = "STANDARD_IA",
    sns_topic_arn: Optional[str] = None,
    aws_region: Optional[str] = None,
    dry_run: bool = False,
    logger: Optional[logging.Logger] = None,
) -> BackupResult:
    """Execute full backup pipeline: archive -> manifest -> S3 -> retention -> alert."""
    log = logger or logging.getLogger("automated_backup")

    try:
        archive_path, manifest_path, checksum, size_bytes, file_count, created_at = create_archive(
            sources=sources,
            backup_dir=backup_dir,
            prefix=prefix,
            exclude_patterns=exclude_patterns,
            dry_run=dry_run,
            logger=log,
        )

        s3_uri: Optional[str] = None
        if s3_bucket:
            if dry_run:
                s3_uri = f"s3://{s3_bucket}/{s3_prefix.strip('/')}/{archive_path.name}"
                log.info("[DRY-RUN] Would upload to %s", s3_uri)
            else:
                s3_uri = upload_to_s3(
                    archive_path=archive_path,
                    manifest_path=manifest_path,
                    bucket=s3_bucket,
                    s3_prefix=s3_prefix,
                    region=aws_region,
                    storage_class=s3_storage_class,
                    logger=log,
                )

        pruned = apply_retention(
            backup_dir=backup_dir,
            prefix=prefix,
            retention_days=retention_days,
            keep_last=keep_last,
            dry_run=dry_run,
            logger=log,
        )

        result = BackupResult(
            status="SUCCESS",
            archive_name=archive_path.name,
            archive_path=str(archive_path),
            manifest_path=str(manifest_path),
            sha256=checksum,
            size_bytes=size_bytes,
            file_count=file_count,
            source_paths=[str(s) for s in sources],
            created_at=created_at,
            s3_uri=s3_uri,
            pruned_archives=pruned,
            dry_run=dry_run,
        )

        if sns_topic_arn and not dry_run:
            send_sns_notification(
                topic_arn=sns_topic_arn,
                subject=f"[BACKUP SUCCESS] {archive_path.name}",
                message=json.dumps(asdict(result), indent=2),
                region=aws_region,
                logger=log,
            )

        return result

    except Exception as exc:
        log.error("Backup failed: %s", exc)
        if sns_topic_arn and not dry_run:
            try:
                send_sns_notification(
                    topic_arn=sns_topic_arn,
                    subject=f"[BACKUP FAILED] {prefix}",
                    message=f"Automated backup failed with error:\n{exc}",
                    region=aws_region,
                    logger=log,
                )
            except Exception as alert_exc:  # pragma: no cover
                log.error("Failed to send failure alert via SNS: %s", alert_exc)
        raise


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Automated Backup System CLI")
    parser.add_argument("--source", "-s", action="append", required=True, help="File or directory to back up (repeatable)")
    parser.add_argument("--dest", "-d", default="./backups", help="Local backup destination directory")
    parser.add_argument("--prefix", default="backup", help="Archive filename prefix")
    parser.add_argument("--retention-days", type=int, default=DEFAULT_RETENTION_DAYS, help="Delete backups older than N days")
    parser.add_argument("--keep-last", type=int, default=DEFAULT_KEEP_LAST, help="Always keep the newest N backups")
    parser.add_argument("--exclude", default=".git,__pycache__,node_modules,*.tmp,*.log", help="Comma-separated exclude patterns")
    parser.add_argument("--s3-bucket", default=None, help="Optional AWS S3 bucket for off-site upload")
    parser.add_argument("--s3-prefix", default="backups", help="Optional S3 key prefix")
    parser.add_argument("--s3-storage-class", default="STANDARD_IA", help="S3 storage class (default: STANDARD_IA)")
    parser.add_argument("--sns-topic-arn", default=None, help="Optional AWS SNS topic ARN for notifications")
    parser.add_argument("--region", default=None, help="AWS region override")
    parser.add_argument("--log-file", default="./logs/backup.log", help="Log file path")
    parser.add_argument("--dry-run", action="store_true", help="Preview actions without creating or deleting files")
    parser.add_argument("--json", action="store_true", help="Print structured JSON result summary")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    logger = setup_logger(Path(args.log_file) if args.log_file else None)

    sources = [Path(s) for s in args.source]
    excludes = [e.strip() for e in args.exclude.split(",") if e.strip()]

    result = run_backup(
        sources=sources,
        backup_dir=Path(args.dest),
        prefix=args.prefix,
        retention_days=args.retention_days,
        keep_last=args.keep_last,
        exclude_patterns=excludes,
        s3_bucket=args.s3_bucket,
        s3_prefix=args.s3_prefix,
        s3_storage_class=args.s3_storage_class,
        sns_topic_arn=args.sns_topic_arn,
        aws_region=args.region,
        dry_run=args.dry_run,
        logger=logger,
    )

    if args.json:
        print(json.dumps(asdict(result), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
