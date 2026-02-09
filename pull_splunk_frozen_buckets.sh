#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# pull_splunk_frozen_buckets.sh
#
# Purpose
# -------
# Identify Splunk frozen bucket "folders" in S3 whose names look like:
#   db_<most_recent_epoch>_<oldest_epoch>_<id>_<guid>/
# and copy only those buckets that OVERLAP a requested time window to a Linux
# machine using AWS CLI. Local destination folders are auto-created and keep the
# exact same db_* folder name.
#
# S3 layout supported
# -------------------
# 1) No base prefix:
#      s3://BUCKET/<index>/db_.../
# 2) With base prefix:
#      s3://BUCKET/<base_prefix>/<index>/db_.../
#
# Overlap rule (bucket overlaps window)
# -------------------------------------
# bucket overlaps if:
#   most_recent_epoch >= window_start_epoch  AND
#   oldest_epoch      <= window_end_epoch
#
# Requirements
# ------------
# - AWS CLI installed and configured (credentials + region)
# - Permissions: s3:ListBucket, s3:GetObject (and kms:Decrypt if SSE-KMS)
#
# Recommended first run:
#   DRY_RUN=1 to print what would be copied.
# ==============================================================================

# ---------------------------
# Config (override via env vars)
# ---------------------------
AWS_BIN="${AWS_BIN:-aws}"                         # path to aws binary
BUCKET="${BUCKET:-}"                              # required: e.g. customer-...-splunkcloudfrozen
BASE_PREFIX="${BASE_PREFIX:-}"                    # optional: prefix before index, e.g. "splunkcloudfrozen" or "archives/prod"
INDEX_PREFIX="${INDEX_PREFIX:-}"                  # required: index name, e.g. main, abc_iis
DEST_ROOT="${DEST_ROOT:-./downloaded_frozen}"     # local root folder
MAX_KEYS="${MAX_KEYS:-1000}"                      # S3 max is 1000
DRY_RUN="${DRY_RUN:-0}"                           # 1 = print actions, do nothing
PRINT_MATCHES="${PRINT_MATCHES:-1}"               # 1 = print matched bucket prefixes
PARALLEL_COPY="${PARALLEL_COPY:-0}"               # 1 = parallel copy
PARALLEL_JOBS="${PARALLEL_JOBS:-4}"               # xargs -P value if PARALLEL_COPY=1

usage() {
  cat <<EOF
Usage:
  BUCKET="your-bucket" INDEX_PREFIX="your_index" [BASE_PREFIX="optional/prefix"] $0 "<start_time>" "<end_time>"

Time formats accepted (UTC):
  - epoch seconds (e.g. 1748736000)
  - "YYYY-MM-DD HH:MM:SS"
  - "YYYY-MM-DDTHH:MM:SS"

Examples:

1) No base prefix:
  BUCKET="customer-..." INDEX_PREFIX="abc_iis" DEST_ROOT="/splunkdata/thaw_staging" DRY_RUN=1 \\
  $0 "2025-06-01 00:00:00" "2025-11-30 23:59:59"

2) With base prefix:
  BUCKET="customer-..." BASE_PREFIX="splunkcloudfrozen" INDEX_PREFIX="abc_iis" DEST_ROOT="/splunkdata/thaw_staging" DRY_RUN=1 \\
  $0 "2025-06-01 00:00:00" "2025-11-30 23:59:59"

Local output layout:
  DEST_ROOT/<index>/db_<most_recent>_<oldest>_<id>_<guid>/

Env vars:
  AWS_BIN, BUCKET, BASE_PREFIX, INDEX_PREFIX, DEST_ROOT, MAX_KEYS,
  DRY_RUN, PRINT_MATCHES, PARALLEL_COPY, PARALLEL_JOBS
EOF
}

log() { echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

if [[ $# -ne 2 ]]; then
  usage
  exit 1
fi

if [[ -z "${BUCKET}" || -z "${INDEX_PREFIX}" ]]; then
  die "BUCKET and INDEX_PREFIX must be set."
fi

START_IN="$1"
END_IN="$2"

# ---------------------------
# Convert human time to epoch seconds (UTC)
# ---------------------------
to_epoch() {
  local t="$1"
  if [[ "$t" =~ ^[0-9]+$ ]]; then
    echo "$t"
    return
  fi

  # macOS date vs GNU date
  if date -u -j -f "%Y-%m-%d %H:%M:%S" "2000-01-01 00:00:00" +%s >/dev/null 2>&1; then
    # macOS
    if date -u -j -f "%Y-%m-%d %H:%M:%S" "$t" +%s >/dev/null 2>&1; then
      date -u -j -f "%Y-%m-%d %H:%M:%S" "$t" +%s
    elif date -u -j -f "%Y-%m-%dT%H:%M:%S" "$t" +%s >/dev/null 2>&1; then
      date -u -j -f "%Y-%m-%dT%H:%M:%S" "$t" +%s
    else
      die "Could not parse time: $t"
    fi
  else
    # GNU date (Linux)
    date -u -d "$t" +%s
  fi
}

START_EPOCH="$(to_epoch "$START_IN")"
END_EPOCH="$(to_epoch "$END_IN")"
(( START_EPOCH <= END_EPOCH )) || die "start time is after end time"

# Normalize prefixes: strip leading/trailing slashes
BASE_PREFIX_CLEAN="${BASE_PREFIX#/}"
BASE_PREFIX_CLEAN="${BASE_PREFIX_CLEAN%/}"
INDEX_CLEAN="${INDEX_PREFIX#/}"
INDEX_CLEAN="${INDEX_CLEAN%/}"

# Build S3 prefix up to index level
if [[ -n "$BASE_PREFIX_CLEAN" ]]; then
  S3_PREFIX="${BASE_PREFIX_CLEAN}/${INDEX_CLEAN}/"
else
  S3_PREFIX="${INDEX_CLEAN}/"
fi

DEST_INDEX_ROOT="${DEST_ROOT%/}/${INDEX_CLEAN}"
mkdir -p "$DEST_INDEX_ROOT"

log "Bucket:       $BUCKET"
log "Base prefix:  ${BASE_PREFIX_CLEAN:-<none>}"
log "Index:        $INDEX_CLEAN"
log "S3 prefix:    s3://${BUCKET}/${S3_PREFIX}"
log "Window (UTC): $START_EPOCH -> $END_EPOCH"
log "Dest root:    $DEST_INDEX_ROOT"
log "Dry run:      $DRY_RUN"

# ---------------------------
# Sanity check AWS auth (prints a clear failure early)
# ---------------------------
if ! "$AWS_BIN" sts get-caller-identity >/dev/null 2>&1; then
  die "AWS CLI is not authenticated (sts get-caller-identity failed). Check credentials/role/environment."
fi

# ---------------------------
# List db_* folder prefixes efficiently using delimiter='/'
# Paged via NextContinuationToken (no Python needed).
# ---------------------------
log "Listing db_* bucket folder prefixes from S3 (paged)..."

ALL_PREFIXES=()
TOKEN=""

# temp files for stderr capture
LIST_ERR="$(mktemp)"
TOK_ERR="$(mktemp)"
trap 'rm -f "$LIST_ERR" "$TOK_ERR"' EXIT

while :; do
  if [[ -n "$TOKEN" ]]; then
    PAGE_PREFIXES="$("$AWS_BIN" s3api list-objects-v2 \
      --bucket "$BUCKET" \
      --prefix "${S3_PREFIX}db_" \
      --delimiter "/" \
      --max-keys "$MAX_KEYS" \
      --continuation-token "$TOKEN" \
      --query "CommonPrefixes[].Prefix" \
      --output text 2>"$LIST_ERR" || true)"

    NEXT_TOKEN="$("$AWS_BIN" s3api list-objects-v2 \
      --bucket "$BUCKET" \
      --prefix "${S3_PREFIX}db_" \
      --delimiter "/" \
      --max-keys "$MAX_KEYS" \
      --continuation-token "$TOKEN" \
      --query "NextContinuationToken" \
      --output text 2>"$TOK_ERR" || true)"
  else
    PAGE_PREFIXES="$("$AWS_BIN" s3api list-objects-v2 \
      --bucket "$BUCKET" \
      --prefix "${S3_PREFIX}db_" \
      --delimiter "/" \
      --max-keys "$MAX_KEYS" \
      --query "CommonPrefixes[].Prefix" \
      --output text 2>"$LIST_ERR" || true)"

    NEXT_TOKEN="$("$AWS_BIN" s3api list-objects-v2 \
      --bucket "$BUCKET" \
      --prefix "${S3_PREFIX}db_" \
      --delimiter "/" \
      --max-keys "$MAX_KEYS" \
      --query "NextContinuationToken" \
      --output text 2>"$TOK_ERR" || true)"
  fi

  # surface AWS errors clearly
  if [[ -s "$LIST_ERR" ]]; then
    echo "AWS list-objects-v2 error:" >&2
    cat "$LIST_ERR" >&2
    exit 10
  fi
  if [[ -s "$TOK_ERR" ]]; then
    echo "AWS token query error:" >&2
    cat "$TOK_ERR" >&2
    exit 11
  fi

  # PAGE_PREFIXES comes back tab-separated; split into array entries
  if [[ -n "$PAGE_PREFIXES" && "$PAGE_PREFIXES" != "None" ]]; then
    while IFS=$'\t' read -r -a arr; do
      for item in "${arr[@]}"; do
        [[ -n "$item" ]] && ALL_PREFIXES+=("$item")
      done
    done <<< "$PAGE_PREFIXES"
  fi

  # Done when token is empty or "None"
  if [[ -z "$NEXT_TOKEN" || "$NEXT_TOKEN" == "None" ]]; then
    break
  fi
  TOKEN="$NEXT_TOKEN"
done

log "Found ${#ALL_PREFIXES[@]} total db_* bucket folders under ${S3_PREFIX}"

if [[ ${#ALL_PREFIXES[@]} -eq 0 ]]; then
  log "Nothing to do."
  exit 0
fi

# ---------------------------
# Filter by overlap with window
# Bucket name format: db_<most_recent>_<oldest>_...
# ---------------------------
MATCHED_PREFIXES=()

for p in "${ALL_PREFIXES[@]}"; do
  base="$(basename "${p%/}")"

  if [[ "$base" =~ ^db_([0-9]+)_([0-9]+)_ ]]; then
    most_recent="${BASH_REMATCH[1]}"
    oldest="${BASH_REMATCH[2]}"

    if (( most_recent >= START_EPOCH && oldest <= END_EPOCH )); then
      MATCHED_PREFIXES+=("$p")
    fi
  fi
done

log "Matched ${#MATCHED_PREFIXES[@]} bucket folders overlapping the requested window."

if (( PRINT_MATCHES == 1 )); then
  echo ""
  echo "Matched bucket folders:"
  for p in "${MATCHED_PREFIXES[@]}"; do
    echo "  $p"
  done
  echo ""
fi

if [[ ${#MATCHED_PREFIXES[@]} -eq 0 ]]; then
  log "No matching buckets for that timeframe."
  exit 0
fi

# ---------------------------
# Copy one prefix to local folder with exact same db_* name
# ---------------------------
copy_one() {
  local prefix="$1"
  local base
  base="$(basename "${prefix%/}")"

  local src="s3://${BUCKET}/${prefix}"
  local dest="${DEST_INDEX_ROOT}/${base}"

  log "COPY: $src -> $dest"

  if (( DRY_RUN == 1 )); then
    echo "DRY_RUN: mkdir -p \"$dest\""
    echo "DRY_RUN: $AWS_BIN s3 cp \"$src\" \"$dest\" --recursive --only-show-errors"
    return 0
  fi

  mkdir -p "$dest"
  "$AWS_BIN" s3 cp "$src" "$dest" --recursive --only-show-errors
}

export -f copy_one
export BUCKET DEST_INDEX_ROOT AWS_BIN DRY_RUN
export -f log

log "Starting copies..."

if (( PARALLEL_COPY == 1 )); then
  # Parallel copying can improve speed, but can saturate disk/network and hit throttles.
  printf "%s\n" "${MATCHED_PREFIXES[@]}" | xargs -n 1 -P "$PARALLEL_JOBS" -I {} bash -c 'copy_one "$@"' _ {}
else
  for p in "${MATCHED_PREFIXES[@]}"; do
    copy_one "$p"
  done
fi

log "Done. Buckets copied under: $DEST_INDEX_ROOT"
