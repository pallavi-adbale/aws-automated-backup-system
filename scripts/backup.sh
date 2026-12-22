#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================================================
# Automated Backup System — Standalone Bash Script
# ==============================================================================
# Features:
#   - Timestamped compressed (.tar.gz) backups with exclude patterns
#   - SHA-256 checksum (.sha256) and JSON manifest generation
#   - Atomic lockfile to prevent overlapping cron executions
#   - Smart retention pruning (RETENTION_DAYS + KEEP_LAST safeguard)
#   - Optional AWS S3 upload (AES256, STANDARD_IA) and SNS alerting
#   - Dry-run mode, structured logging, and ERR trap failure alerts
#
# Zero Python dependency — uses standard Linux/Unix shell utilities.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Defaults (can be overridden by config file or CLI flags)
CONFIG_FILE="${PROJECT_ROOT}/config/backup.conf"
BACKUP_SOURCES=""
BACKUP_DEST="${PROJECT_ROOT}/backups"
BACKUP_PREFIX="backup"
RETENTION_DAYS=7
KEEP_LAST=5
EXCLUDES=".git,__pycache__,node_modules,*.tmp,*.log"
S3_BUCKET=""
S3_PREFIX="backups"
S3_STORAGE_CLASS="STANDARD_IA"
SNS_TOPIC_ARN=""
AWS_REGION="ap-south-1"
LOG_FILE="${PROJECT_ROOT}/logs/backup.log"
LOCK_DIR=""
DRY_RUN=0

# Internal state
SOURCES_LIST=()
LOCK_ACQUIRED=0

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  -c, --config FILE          Path to config file (default: config/backup.conf)
  -s, --source PATH          Source file or directory (repeatable)
  -d, --dest DIR             Local backup directory (default: ./backups)
  -p, --prefix NAME          Archive filename prefix (default: backup)
  -r, --retention-days N     Delete archives older than N days (default: 7)
  -k, --keep-last N          Always keep the newest N archives (default: 5)
  -e, --exclude PATTERNS     Comma-separated exclude patterns
      --s3-bucket BUCKET     Optional AWS S3 bucket for off-site upload
      --s3-prefix PREFIX     S3 key prefix (default: backups)
      --storage-class CLASS  S3 storage class (default: STANDARD_IA)
      --sns-topic-arn ARN    Optional AWS SNS topic ARN for alerts
      --region REGION        AWS region (default: ap-south-1)
      --log-file FILE        Log file path (default: ./logs/backup.log)
      --dry-run              Preview actions without creating or deleting files
  -h, --help                 Show this help message
EOF
}

log() {
  local level="$1"
  shift
  local msg="$*"
  local ts
  ts="$(date -u '+%Y-%m-%d %H:%M:%S')"
  local line="${ts} | ${level} | ${msg}"
  printf '%s\n' "${line}"
  if [[ -n "${LOG_FILE}" && "${DRY_RUN}" -eq 0 ]]; then
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
  fi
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

file_size_bytes() {
  local target="$1"
  wc -c < "${target}" | tr -d '[:space:]'
}

send_sns() {
  local subject="$1"
  local message="$2"
  [[ -z "${SNS_TOPIC_ARN}" ]] && return 0
  if ! command -v aws >/dev/null 2>&1; then
    log "WARN" "aws CLI not found; skipping SNS notification."
    return 0
  fi
  aws sns publish \
    --region "${AWS_REGION}" \
    --topic-arn "${SNS_TOPIC_ARN}" \
    --subject "${subject:0:100}" \
    --message "${message}" >/dev/null
  log "INFO" "Sent SNS notification to ${SNS_TOPIC_ARN}"
}

cleanup() {
  if [[ "${LOCK_ACQUIRED}" -eq 1 && -n "${LOCK_DIR}" && -d "${LOCK_DIR}" ]]; then
    rmdir "${LOCK_DIR}" 2>/dev/null || true
  fi
}

on_error() {
  local exit_code=$?
  local line_no=$1
  log "ERROR" "Backup failed at line ${line_no} (exit code ${exit_code})."
  if [[ "${DRY_RUN}" -eq 0 && -n "${SNS_TOPIC_ARN}" ]]; then
    send_sns "[BACKUP FAILED] ${BACKUP_PREFIX}" \
      "Automated backup '${BACKUP_PREFIX}' failed at line ${line_no} with exit code ${exit_code}." || true
  fi
  exit "${exit_code}"
}

trap cleanup EXIT
trap 'on_error ${LINENO}' ERR

# Load config file first if passed via positional arg or -c/--config
PRE_ARGS=("$@")
for ((i=0; i<${#PRE_ARGS[@]}; i++)); do
  case "${PRE_ARGS[$i]}" in
    -c|--config)
      if (( i + 1 < ${#PRE_ARGS[@]} )); then
        CONFIG_FILE="${PRE_ARGS[$((i+1))]}"
      fi
      ;;
  esac
done

# Support legacy single positional config file: ./scripts/backup.sh my.conf
if [[ $# -eq 1 && "${1}" != -* && -f "${1}" ]]; then
  CONFIG_FILE="${1}"
  set --
fi

if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

# Parse CLI flags (override config values)
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c|--config)
      CONFIG_FILE="$2"; shift 2 ;;
    -s|--source)
      SOURCES_LIST+=("$2"); shift 2 ;;
    -d|--dest)
      BACKUP_DEST="$2"; shift 2 ;;
    -p|--prefix)
      BACKUP_PREFIX="$2"; shift 2 ;;
    -r|--retention-days)
      RETENTION_DAYS="$2"; shift 2 ;;
    -k|--keep-last)
      KEEP_LAST="$2"; shift 2 ;;
    -e|--exclude)
      EXCLUDES="$2"; shift 2 ;;
    --s3-bucket)
      S3_BUCKET="$2"; shift 2 ;;
    --s3-prefix)
      S3_PREFIX="$2"; shift 2 ;;
    --storage-class)
      S3_STORAGE_CLASS="$2"; shift 2 ;;
    --sns-topic-arn)
      SNS_TOPIC_ARN="$2"; shift 2 ;;
    --region)
      AWS_REGION="$2"; shift 2 ;;
    --log-file)
      LOG_FILE="$2"; shift 2 ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      log "ERROR" "Unknown argument: $1"
      usage
      exit 1 ;;
  esac
done

# Populate sources from config if none given on CLI
if [[ ${#SOURCES_LIST[@]} -eq 0 && -n "${BACKUP_SOURCES}" ]]; then
  read -r -a SOURCES_LIST <<< "${BACKUP_SOURCES}"
fi

if [[ ${#SOURCES_LIST[@]} -eq 0 ]]; then
  log "ERROR" "No backup sources provided. Use --source PATH or set BACKUP_SOURCES in config."
  exit 1
fi

# Validate sources exist
for src in "${SOURCES_LIST[@]}"; do
  if [[ ! -e "${src}" ]]; then
    log "ERROR" "Source path does not exist: ${src}"
    exit 1
  fi
done

# Atomic lock directory (prevents overlapping cron jobs)
LOCK_DIR="${TMPDIR:-/tmp}/automated-backup-${BACKUP_PREFIX}.lock"
if [[ "${DRY_RUN}" -eq 0 ]]; then
  if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
    log "ERROR" "Another backup job is already running (lock: ${LOCK_DIR})."
    exit 1
  fi
  LOCK_ACQUIRED=1
fi

# Build tar arguments (supports multiple source directories cleanly)
TAR_EXCLUDES=()
IFS=',' read -r -a EXCLUDE_ARR <<< "${EXCLUDES}"
for pattern in "${EXCLUDE_ARR[@]}"; do
  trimmed="$(echo "${pattern}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [[ -n "${trimmed}" ]] && TAR_EXCLUDES+=("--exclude=${trimmed}")
done

TAR_SOURCES=()
for src in "${SOURCES_LIST[@]}"; do
  parent_dir="$(cd "$(dirname "${src}")" && pwd)"
  base_name="$(basename "${src}")"
  TAR_SOURCES+=("-C" "${parent_dir}" "${base_name}")
done

TIMESTAMP="$(date -u '+%Y%m%d_%H%M%S')"
ARCHIVE_NAME="${BACKUP_PREFIX}_${TIMESTAMP}.tar.gz"
# Avoid clobbering if run twice within the same second
if [[ -e "${BACKUP_DEST}/${ARCHIVE_NAME}" ]]; then
  TIMESTAMP="${TIMESTAMP}_$$"
  ARCHIVE_NAME="${BACKUP_PREFIX}_${TIMESTAMP}.tar.gz"
fi

ARCHIVE_PATH="${BACKUP_DEST}/${ARCHIVE_NAME}"
CHECKSUM_PATH="${BACKUP_DEST}/${ARCHIVE_NAME}.sha256"
MANIFEST_PATH="${BACKUP_DEST}/${BACKUP_PREFIX}_${TIMESTAMP}.manifest.json"
CREATED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

log "INFO" "Starting backup '${BACKUP_PREFIX}' (${#SOURCES_LIST[@]} source(s), dry_run=${DRY_RUN})"

if [[ "${DRY_RUN}" -eq 1 ]]; then
  log "INFO" "[DRY-RUN] Would create ${ARCHIVE_PATH}"
  log "INFO" "[DRY-RUN] Would exclude patterns: ${EXCLUDES}"
  [[ -n "${S3_BUCKET}" ]] && log "INFO" "[DRY-RUN] Would upload to s3://${S3_BUCKET}/${S3_PREFIX}/${ARCHIVE_NAME}"
else
  mkdir -p "${BACKUP_DEST}"
  tar -czf "${ARCHIVE_PATH}" "${TAR_EXCLUDES[@]}" "${TAR_SOURCES[@]}"

  CHECKSUM="$(sha256_file "${ARCHIVE_PATH}")"
  SIZE_BYTES="$(file_size_bytes "${ARCHIVE_PATH}")"
  FILE_COUNT="$(tar -tzf "${ARCHIVE_PATH}" | grep -v '/$' | wc -l | tr -d '[:space:]')"

  printf '%s  %s\n' "${CHECKSUM}" "${ARCHIVE_NAME}" > "${CHECKSUM_PATH}"

  SOURCES_JSON=""
  for src in "${SOURCES_LIST[@]}"; do
    escaped="${src//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    if [[ -n "${SOURCES_JSON}" ]]; then
      SOURCES_JSON="${SOURCES_JSON}, \"${escaped}\""
    else
      SOURCES_JSON="\"${escaped}\""
    fi
  done

  cat > "${MANIFEST_PATH}" <<EOF
{
  "archive_name": "${ARCHIVE_NAME}",
  "created_at": "${CREATED_AT}",
  "sha256": "${CHECKSUM}",
  "size_bytes": ${SIZE_BYTES},
  "file_count": ${FILE_COUNT},
  "sources": [${SOURCES_JSON}],
  "excludes": "${EXCLUDES}"
}
EOF

  log "INFO" "Created archive ${ARCHIVE_NAME} (${SIZE_BYTES} bytes, ${FILE_COUNT} files, sha256=${CHECKSUM:0:12}...)"

  # Optional S3 upload
  if [[ -n "${S3_BUCKET}" ]]; then
    if ! command -v aws >/dev/null 2>&1; then
      log "ERROR" "aws CLI is required for S3 upload but not installed."
      exit 1
    fi
    clean_prefix="${S3_PREFIX#/}"
    clean_prefix="${clean_prefix%/}"
    s3_base="s3://${S3_BUCKET}"
    [[ -n "${clean_prefix}" ]] && s3_base="${s3_base}/${clean_prefix}"

    aws s3 cp "${ARCHIVE_PATH}" "${s3_base}/${ARCHIVE_NAME}" \
      --region "${AWS_REGION}" \
      --sse AES256 \
      --storage-class "${S3_STORAGE_CLASS}"
    aws s3 cp "${CHECKSUM_PATH}" "${s3_base}/${ARCHIVE_NAME}.sha256" \
      --region "${AWS_REGION}" \
      --sse AES256
    aws s3 cp "${MANIFEST_PATH}" "${s3_base}/$(basename "${MANIFEST_PATH}")" \
      --region "${AWS_REGION}" \
      --sse AES256
    log "INFO" "Uploaded backup to ${s3_base}/${ARCHIVE_NAME} (AES256, ${S3_STORAGE_CLASS})"
  fi
fi

# Retention pruning: delete archives older than RETENTION_DAYS while keeping newest KEEP_LAST
PRUNED_COUNT=0
if [[ -d "${BACKUP_DEST}" ]]; then
  NOW_EPOCH="$(date -u '+%s')"
  RETENTION_SECONDS="$(( RETENTION_DAYS * 86400 ))"

  mapfile -t ARCHIVES < <(
    find "${BACKUP_DEST}" -maxdepth 1 -type f -name "${BACKUP_PREFIX}_*.tar.gz" -print \
      | xargs -r ls -1t 2>/dev/null || true
  )

  for ((idx=0; idx<${#ARCHIVES[@]}; idx++)); do
    if (( idx < KEEP_LAST )); then
      continue
    fi
    arch="${ARCHIVES[$idx]}"
    arch_mtime="$(date -r "${arch}" '+%s')"
    age_seconds="$(( NOW_EPOCH - arch_mtime ))"

    if (( age_seconds > RETENTION_SECONDS )); then
      arch_base="${arch%.tar.gz}"
      if [[ "${DRY_RUN}" -eq 1 ]]; then
        log "INFO" "[DRY-RUN] Would prune expired backup: $(basename "${arch}")"
      else
        rm -f "${arch}" "${arch}.sha256" "${arch_base}.manifest.json"
        log "INFO" "Pruned expired backup: $(basename "${arch}")"
      fi
      PRUNED_COUNT=$(( PRUNED_COUNT + 1 ))
    fi
  done
fi

if [[ "${DRY_RUN}" -eq 0 ]]; then
  send_sns "[BACKUP SUCCESS] ${ARCHIVE_NAME}" \
    "Backup succeeded: ${ARCHIVE_NAME} (${SIZE_BYTES} bytes, ${FILE_COUNT} files, sha256=${CHECKSUM}, pruned=${PRUNED_COUNT})."
fi

log "INFO" "Backup job completed successfully (pruned=${PRUNED_COUNT})."
