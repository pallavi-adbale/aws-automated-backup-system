#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================================================
# Automated Backup System — Standalone Bash Verify & Restore Script
# ==============================================================================
# Features:
#   - List available backups with size and checksum status
#   - Verify SHA-256 integrity against .sha256 or .manifest.json
#   - Refuse to restore corrupted/tampered archives
#   - Block path-traversal (../ or leading /) entries before extracting
# ==============================================================================

usage() {
  cat <<EOF
Usage:
  $0 list [backup_dir]
  $0 verify <archive.tar.gz>
  $0 restore <archive.tar.gz> <target_dir> [--skip-verify]
  $0 <archive.tar.gz> <target_dir>        (shorthand for restore)
EOF
}

log() {
  local level="$1"
  shift
  printf '%s | %s | %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')" "${level}" "$*"
}

sha256_file() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${target}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${target}" | awk '{print $1}'
  else
    log "ERROR" "Neither sha256sum nor shasum is installed."
    exit 1
  fi
}

get_expected_checksum() {
  local archive="$1"
  local checksum_file="${archive}.sha256"
  local manifest_file="${archive%.tar.gz}.manifest.json"

  if [[ -f "${checksum_file}" ]]; then
    awk '{print $1}' "${checksum_file}" | head -n 1 | tr -d '[:space:]'
    return 0
  fi

  if [[ -f "${manifest_file}" ]]; then
    sed -n 's/.*"sha256"[[:space:]]*:[[:space:]]*"\([0-9a-fA-F]*\)".*/\1/p' "${manifest_file}" | head -n 1
    return 0
  fi

  return 1
}

verify_archive() {
  local archive="$1"
  if [[ ! -f "${archive}" ]]; then
    log "ERROR" "Archive not found: ${archive}"
    return 1
  fi

  local expected
  if ! expected="$(get_expected_checksum "${archive}")" || [[ -z "${expected}" ]]; then
    log "ERROR" "No .sha256 or .manifest.json checksum file found for ${archive}"
    return 1
  fi

  local actual
  actual="$(sha256_file "${archive}")"

  if [[ "${actual}" != "${expected}" ]]; then
    log "ERROR" "CHECKSUM MISMATCH: expected=${expected} actual=${actual}"
    return 1
  fi

  log "INFO" "Integrity verified (sha256=${actual:0:16}...)"
  return 0
}

check_safe_entries() {
  local archive="$1"
  while IFS= read -r entry; do
    if [[ "${entry}" == /* || "${entry}" == *".."* ]]; then
      log "ERROR" "Unsafe archive entry blocked: ${entry}"
      return 1
    fi
  done < <(tar -tzf "${archive}")
  return 0
}

cmd_list() {
  local backup_dir="${1:-./backups}"
  if [[ ! -d "${backup_dir}" ]]; then
    log "INFO" "Backup directory does not exist: ${backup_dir}"
    return 0
  fi

  printf '%-40s %12s  %s\n' "ARCHIVE" "SIZE (BYTES)" "CHECKSUM"
  printf '%-40s %12s  %s\n' "-------" "------------" "--------"

  while IFS= read -r arch; do
    [[ -z "${arch}" ]] && continue
    local name size status
    name="$(basename "${arch}")"
    size="$(wc -c < "${arch}" | tr -d '[:space:]')"
    if [[ -f "${arch}.sha256" || -f "${arch%.tar.gz}.manifest.json" ]]; then
      status="PRESENT"
    else
      status="MISSING"
    fi
    printf '%-40s %12s  %s\n' "${name}" "${size}" "${status}"
  done < <(find "${backup_dir}" -maxdepth 1 -type f -name "*.tar.gz" -print | sort -r)
}

cmd_restore() {
  local archive="$1"
  local target_dir="$2"
  local skip_verify="${3:-}"

  if [[ "${skip_verify}" != "--skip-verify" ]]; then
    if ! verify_archive "${archive}"; then
      log "ERROR" "Refusing to restore corrupted or unverified archive."
      exit 1
    fi
  fi

  if ! check_safe_entries "${archive}"; then
    log "ERROR" "Refusing to extract unsafe archive."
    exit 1
  fi

  mkdir -p "${target_dir}"
  tar -xzf "${archive}" -C "${target_dir}"
  log "INFO" "Restored $(basename "${archive}") to ${target_dir}"
}

if [[ $# -lt 1 ]]; then
  usage
  exit 1
fi

case "$1" in
  -h|--help)
    usage
    exit 0 ;;
  list)
    cmd_list "${2:-./backups}" ;;
  verify)
    if [[ $# -lt 2 ]]; then usage; exit 1; fi
    verify_archive "$2" ;;
  restore)
    if [[ $# -lt 3 ]]; then usage; exit 1; fi
    cmd_restore "$2" "$3" "${4:-}" ;;
  *)
    # Shorthand: ./scripts/restore.sh <archive.tar.gz> <target_dir>
    if [[ $# -lt 2 ]]; then usage; exit 1; fi
    cmd_restore "$1" "$2" "${3:-}" ;;
esac
