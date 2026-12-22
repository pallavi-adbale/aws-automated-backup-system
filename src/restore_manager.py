#!/usr/bin/env python3
"""Backup Verification and Restore Manager.

Verifies archive integrity against its SHA-256 manifest and safely extracts
files to a target directory (protecting against path-traversal attacks).
"""

from __future__ import annotations

import argparse
import json
import sys
import tarfile
from pathlib import Path
from typing import Any, List, Optional

try:
    from .backup_manager import ARCHIVE_SUFFIX, MANIFEST_SUFFIX, compute_sha256, setup_logger
except ImportError:  # pragma: no cover - direct script execution
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from src.backup_manager import ARCHIVE_SUFFIX, MANIFEST_SUFFIX, compute_sha256, setup_logger


def list_backups(backup_dir: Path, prefix: Optional[str] = None) -> List[dict[str, Any]]:
    """List available archives in `backup_dir`, newest first."""
    if not backup_dir.exists():
        return []

    pattern = f"{prefix}_*{ARCHIVE_SUFFIX}" if prefix else f"*{ARCHIVE_SUFFIX}"
    archives = sorted(backup_dir.glob(pattern), key=lambda p: p.stat().st_mtime, reverse=True)
    entries: List[dict[str, Any]] = []

    for archive in archives:
        base = archive.name[: -len(ARCHIVE_SUFFIX)]
        manifest_path = archive.with_name(f"{base}{MANIFEST_SUFFIX}")
        meta: dict[str, Any] = {
            "archive_name": archive.name,
            "archive_path": str(archive),
            "size_bytes": archive.stat().st_size,
            "has_manifest": manifest_path.exists(),
        }
        if manifest_path.exists():
            data = json.loads(manifest_path.read_text(encoding="utf-8"))
            meta["created_at"] = data.get("created_at")
            meta["file_count"] = data.get("file_count")
            meta["sha256"] = data.get("sha256")
        entries.append(meta)

    return entries


def verify_backup(archive_path: Path, manifest_path: Optional[Path] = None) -> tuple[bool, str]:
    """Verify archive SHA-256 checksum against its JSON manifest."""
    if not archive_path.exists():
        return False, f"Archive not found: {archive_path}"

    if manifest_path is None:
        base = archive_path.name[: -len(ARCHIVE_SUFFIX)]
        manifest_path = archive_path.with_name(f"{base}{MANIFEST_SUFFIX}")

    if not manifest_path.exists():
        return False, f"Manifest not found: {manifest_path}"

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    expected = manifest.get("sha256")
    if not expected:
        return False, f"Manifest missing 'sha256' field: {manifest_path}"

    actual = compute_sha256(archive_path)
    if actual != expected:
        return False, f"CHECKSUM MISMATCH: expected {expected}, got {actual}"

    return True, f"Integrity verified (sha256={actual[:16]}...)"


def _safe_extract(tar: tarfile.TarFile, target_dir: Path) -> List[str]:
    """Extract tar members safely, rejecting any path traversal (Zip-Slip)."""
    resolved_target = target_dir.resolve()
    extracted: List[str] = []

    for member in tar.getmembers():
        member_path = (resolved_target / member.name).resolve()
        if not str(member_path).startswith(str(resolved_target)):
            raise ValueError(f"Unsafe archive entry blocked: {member.name}")
        tar.extract(member, path=resolved_target)
        extracted.append(member.name)

    return extracted


def restore_backup(
    archive_path: Path,
    target_dir: Path,
    manifest_path: Optional[Path] = None,
    skip_verify: bool = False,
) -> List[str]:
    """Verify (unless skipped) and restore an archive into `target_dir`."""
    if not skip_verify:
        ok, message = verify_backup(archive_path, manifest_path)
        if not ok:
            raise ValueError(f"Refusing to restore corrupted backup: {message}")

    target_dir.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive_path, mode="r:gz") as tar:
        return _safe_extract(tar, target_dir)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify or restore automated backups")
    sub = parser.add_subparsers(dest="command", required=True)

    list_cmd = sub.add_parser("list", help="List available backups")
    list_cmd.add_argument("--dest", "-d", default="./backups", help="Backup directory")
    list_cmd.add_argument("--prefix", default=None, help="Filter by archive prefix")

    verify_cmd = sub.add_parser("verify", help="Verify backup integrity using SHA-256 manifest")
    verify_cmd.add_argument("--archive", "-a", required=True, help="Path to .tar.gz archive")
    verify_cmd.add_argument("--manifest", "-m", default=None, help="Optional explicit manifest path")

    restore_cmd = sub.add_parser("restore", help="Verify and extract backup archive")
    restore_cmd.add_argument("--archive", "-a", required=True, help="Path to .tar.gz archive")
    restore_cmd.add_argument("--target", "-t", required=True, help="Directory to restore files into")
    restore_cmd.add_argument("--manifest", "-m", default=None, help="Optional explicit manifest path")
    restore_cmd.add_argument("--skip-verify", action="store_true", help="Skip SHA-256 check (not recommended)")

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    logger = setup_logger()

    if args.command == "list":
        items = list_backups(Path(args.dest), args.prefix)
        print(json.dumps(items, indent=2))
        return 0

    if args.command == "verify":
        ok, message = verify_backup(Path(args.archive), Path(args.manifest) if args.manifest else None)
        if ok:
            logger.info(message)
            return 0
        logger.error(message)
        return 1

    if args.command == "restore":
        extracted = restore_backup(
            archive_path=Path(args.archive),
            target_dir=Path(args.target),
            manifest_path=Path(args.manifest) if args.manifest else None,
            skip_verify=args.skip_verify,
        )
        logger.info("Restored %d item(s) to %s", len(extracted), args.target)
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
