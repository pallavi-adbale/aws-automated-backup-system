#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Idempotent Cron Job Installer for Automated Backup System
# ==============================================================================
# Usage:
#   ./scripts/setup-cron.sh                 # Install daily 02:00 AM job
#   ./scripts/setup-cron.sh "0 */6 * * *"   # Install custom schedule
#   ./scripts/setup-cron.sh --show          # Show installed backup cron entry
#   ./scripts/setup-cron.sh --remove        # Remove backup cron entry
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MARKER="# automated-backup-system"

case "${1:-}" in
  --show)
    crontab -l 2>/dev/null | grep -F "${MARKER}" || echo "No backup cron job installed."
    exit 0 ;;
  --remove)
    EXISTING="$(crontab -l 2>/dev/null || true)"
    FILTERED="$(echo "${EXISTING}" | grep -vF "${MARKER}" || true)"
    echo "${FILTERED}" | crontab -
    echo "Removed automated-backup-system cron job."
    exit 0 ;;
esac

SCHEDULE="${1:-0 2 * * *}"
CRON_CMD="${SCHEDULE} /usr/bin/env bash ${PROJECT_ROOT}/scripts/backup.sh >> ${PROJECT_ROOT}/logs/cron.log 2>&1"

mkdir -p "${PROJECT_ROOT}/logs"
chmod +x "${PROJECT_ROOT}/scripts/backup.sh" "${PROJECT_ROOT}/scripts/restore.sh"

EXISTING="$(crontab -l 2>/dev/null || true)"
FILTERED="$(echo "${EXISTING}" | grep -vF "${MARKER}" || true)"

{
  if [[ -n "${FILTERED}" ]]; then
    echo "${FILTERED}"
  fi
  echo "${CRON_CMD} ${MARKER}"
} | crontab -

echo "Installed cron job:"
echo "  ${CRON_CMD}"
