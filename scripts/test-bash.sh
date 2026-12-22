#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# End-to-End Bash Test Suite for Automated Backup System
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_SH="${SCRIPT_DIR}/backup.sh"
RESTORE_SH="${SCRIPT_DIR}/restore.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

SRC_DIR="${TMP_ROOT}/app_data"
DEST_DIR="${TMP_ROOT}/backups"
RESTORE_DIR="${TMP_ROOT}/restored"
LOG_FILE="${TMP_ROOT}/backup.log"

mkdir -p "${SRC_DIR}/nested" "${SRC_DIR}/.git"
echo "env=prod" > "${SRC_DIR}/app.conf"
echo "SELECT 1;" > "${SRC_DIR}/nested/dump.sql"
echo "temp" > "${SRC_DIR}/cache.tmp"
echo "ref: main" > "${SRC_DIR}/.git/HEAD"

pass() { echo "[PASS] $1"; }
fail() { echo "[FAIL] $1"; exit 1; }

# 1. Dry-run creates no backup files
bash "${BACKUP_SH}" --source "${SRC_DIR}" --dest "${DEST_DIR}" --prefix dry --dry-run >/dev/null
[[ ! -d "${DEST_DIR}" ]] || fail "dry-run should not create backup dir"
pass "dry-run creates no files"

# 2. Backup creates archive, .sha256, and .manifest.json with excludes applied
bash "${BACKUP_SH}" --source "${SRC_DIR}" --dest "${DEST_DIR}" --prefix app \
  --exclude ".git,*.tmp" --log-file "${LOG_FILE}" >/dev/null

ARCHIVE="$(find "${DEST_DIR}" -name 'app_*.tar.gz' | head -n 1)"
[[ -f "${ARCHIVE}" ]] || fail "archive not created"
[[ -f "${ARCHIVE}.sha256" ]] || fail ".sha256 checksum not created"
MANIFEST="${ARCHIVE%.tar.gz}.manifest.json"
[[ -f "${MANIFEST}" ]] || fail ".manifest.json not created"

if tar -tzf "${ARCHIVE}" | grep -qE 'cache\.tmp|\.git'; then
  fail "excluded files leaked into archive"
fi
pass "archive, checksum, manifest, and excludes"

# 3. Verify & restore roundtrip
bash "${RESTORE_SH}" list "${DEST_DIR}" | grep -q "$(basename "${ARCHIVE}")" || fail "list did not show archive"
bash "${RESTORE_SH}" verify "${ARCHIVE}" >/dev/null || fail "verify failed on valid archive"
bash "${RESTORE_SH}" restore "${ARCHIVE}" "${RESTORE_DIR}" >/dev/null || fail "restore failed"
[[ "$(cat "${RESTORE_DIR}/app_data/app.conf")" == "env=prod" ]] || fail "restored app.conf mismatch"
[[ "$(cat "${RESTORE_DIR}/app_data/nested/dump.sql")" == "SELECT 1;" ]] || fail "restored dump.sql mismatch"
pass "list, verify, and restore roundtrip"

# 4. Tamper detection blocks restore
printf 'corrupted' >> "${ARCHIVE}"
if bash "${RESTORE_SH}" verify "${ARCHIVE}" >/dev/null 2>&1; then
  fail "verify should fail on corrupted archive"
fi
if bash "${RESTORE_SH}" restore "${ARCHIVE}" "${TMP_ROOT}/bad_restore" >/dev/null 2>&1; then
  fail "restore should refuse corrupted archive"
fi
pass "tamper detection blocks restore"

# 5. Retention keeps newest N and deletes old archives
for i in 1 2 3 4; do
  bash "${BACKUP_SH}" --source "${SRC_DIR}" --dest "${DEST_DIR}" --prefix rot \
    --retention-days 7 --keep-last 10 --log-file "${LOG_FILE}" >/dev/null
  # Set old modification time (30 days ago) spaced 60s apart
  oldest="$(find "${DEST_DIR}" -name 'rot_*.tar.gz' -print | xargs ls -1t | head -n 1)"
  touch -d "30 days ago + ${i} minutes" "${oldest}" 2>/dev/null || touch -t "2020010${i}0100" "${oldest}"
done

# Run backup once more with retention-days=7, keep-last=2
bash "${BACKUP_SH}" --source "${SRC_DIR}" --dest "${DEST_DIR}" --prefix rot \
  --retention-days 7 --keep-last 2 --log-file "${LOG_FILE}" >/dev/null

REMAINING="$(find "${DEST_DIR}" -name 'rot_*.tar.gz' | wc -l | tr -d '[:space:]')"
[[ "${REMAINING}" -eq 2 ]] || fail "expected 2 remaining rot archives, got ${REMAINING}"
pass "retention policy keeps newest 2 and prunes expired archives"

echo "ALL BASH TESTS PASSED!"
