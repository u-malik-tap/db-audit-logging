#!/usr/bin/env bash
# =============================================================================
# db-logs-to-s3.sh - near-real-time shipping of database audit logs to S3.
#
# Runs once per invocation (systemd timer, every minute). For every configured
# log file it uploads only the NEW, COMPLETE lines since the last run.
#
#   Credentials : AWS CLI v2 + IAM Roles Anywhere profile (no access keys).
#   Delivery    : at-least-once, with deterministic keys, so a retry of the same
#                 range overwrites the same object (no duplicate data in S3).
#   Local logs  : never modified or deleted.
#
# Guarantees / behaviour (see docs/linux-shipper.md for the full description):
#   * The S3 key (including the hour partition) and the byte range are written
#     to the state file BEFORE the upload. A retry after a failure or crash
#     re-uploads exactly the same range to exactly the same key.
#   * Batching: a chunk is shipped when >= MIN_BYTES are pending or the oldest
#     pending byte is >= MAX_AGE_SEC old (keeps latency < 5 min, avoids tiny
#     objects). Rotated files are always flushed.
#   * Incomplete last lines are held back (no broken JSON in S3).
#   * Rotation: a renamed file (same inode) is finished before it is forgotten.
#     Use logrotate "delaycompress" so the rotated file stays readable.
#   * Truncation or inode reuse starts a new "generation" (part of the key).
#   * Every possible loss is logged as WARN (vanished file with unshipped
#     bytes, file skipped as too old, truncation, oversized line).
#   * A heartbeat object is written each run (HEARTBEAT_BUCKET) so a central
#     check can alert on silent hosts.
#
# Exit code: 0 = all uploads OK, 1 = at least one upload failed (retry next run).
#
# Configuration: /etc/db-logs-to-s3.conf (override with DBLOGS_CONFIG).
# See linux/db-logs-to-s3.conf.example.
# =============================================================================
set -uo pipefail
umask 077

VERSION="2.0.0"

# ---------------------------------------------------------------- defaults ---
CONFIG_FILE="${DBLOGS_CONFIG:-/etc/db-logs-to-s3.conf}"
BUCKET="tap-db-audit-logs"
HEARTBEAT_BUCKET=""                       # default: "<BUCKET>-heartbeat"; "none" disables
PREFIX="onprem"
PROFILE="dblogs"
AWS="aws"
SSE_KMS_KEY_ID=""                         # optional; the bucket default encryption normally applies
STATE_DIR="/var/lib/db-logs-to-s3"
HOST=""                                   # default: hostname -s
MIN_BYTES=$((1024 * 1024))                # ship when >= 1 MB is pending ...
MAX_AGE_SEC=240                           # ... or the oldest pending byte is >= 4 min old
MAX_CHUNK=$((200 * 1024 * 1024))          # cap per object (200 MB)
MAX_CHUNKS_PER_RUN=5                      # per file per run; the rest goes next run
PARTIAL_FLUSH_SEC=900                     # ship a never-completed last line after 15 min
MAX_NEW_FILE_AGE_HOURS=48                 # never-seen files older than this are skipped (0 = no limit)
ROTATED_IDLE_SEC=300                      # forget a rotated, fully shipped file after 5 min idle
# engine|directory|live-file pattern
SOURCES=(
  "postgresql|/var/log/postgresql|postgresql-*.json"       # PG 15+ jsonlog with pgaudit
  "mongodb-audit|/var/log/mongodb|audit.json"              # Percona/Enterprise audit log
)

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi
[ -n "$HOST" ] || HOST="$(hostname -s)"
[ -n "$HEARTBEAT_BUCKET" ] || HEARTBEAT_BUCKET="${BUCKET}-heartbeat"

# ----------------------------------------------------------------- helpers ---
WARNINGS=0 FAILED=0 CHUNKS=0 BYTES_SHIPPED=0 PENDING_BYTES=0 FILES_TRACKED=0 SEEN=" "
NOW=$(date +%s)

log()  { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
warn() { WARNINGS=$((WARNINGS + 1)); printf '%s WARN %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

file_size()  { stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null; }
file_inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null; }
file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
sha256_16() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-16; else shasum -a 256 | cut -c1-16; fi
}
# fingerprint <file> <nbytes> : hash of the first N bytes (detects inode reuse)
fingerprint() { head -c "$2" "$1" 2>/dev/null | sha256_16; }

# read_range <file> <start> <len> <out> : copy exactly len bytes starting at start
read_range() {
  local f=$1 start=$2 len=$3 out=$4 got
  { tail -c +"$((start + 1))" "$f" 2>/dev/null | head -c "$len" > "$out"; } 2>/dev/null || true
  got=$(wc -c < "$out" 2>/dev/null | tr -d ' ')
  [ "${got:-0}" -eq "$len" ]
}

# ---- state file: one per (engine, inode); NAME=value lines ------------------
S_FPL=0 S_FP="" S_OFF=0 S_GEN=0 S_PATH="" S_SIZE=0 S_PSINCE=0 S_PKEY="" S_PSTART=0 S_PEND=0

state_reset() {
  S_FPL=0; S_FP=""; S_OFF=0; S_GEN=0; S_PATH=""; S_SIZE=0; S_PSINCE=0; S_PKEY=""; S_PSTART=0; S_PEND=0
}
state_load() {
  state_reset
  [ -f "$1" ] || return 1
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      FPL) S_FPL=$v ;; FP) S_FP=$v ;; OFF) S_OFF=$v ;; GEN) S_GEN=$v ;; PATH) S_PATH=$v ;;
      SIZE) S_SIZE=$v ;; PSINCE) S_PSINCE=$v ;; PKEY) S_PKEY=$v ;; PSTART) S_PSTART=$v ;; PEND) S_PEND=$v ;;
    esac
  done < "$1"
  return 0
}
state_save() {  # atomic: write temp, then rename
  local tmp="$1.tmp.$$"
  {
    printf 'FPL=%s\nFP=%s\nOFF=%s\nGEN=%s\nPATH=%s\nSIZE=%s\nPSINCE=%s\nPKEY=%s\nPSTART=%s\nPEND=%s\n' \
      "$S_FPL" "$S_FP" "$S_OFF" "$S_GEN" "$S_PATH" "$S_SIZE" "$S_PSINCE" "$S_PKEY" "$S_PSTART" "$S_PEND"
  } > "$tmp" && mv -f "$tmp" "$1"
}

# s3_put <file> <bucket> <key> : upload with an explicit SHA256 checksum (also
# satisfies the Object Lock integrity requirement on the central bucket).
s3_put() {
  local file=$1 bucket=$2 key=$3
  local extra=()
  [ -n "$SSE_KMS_KEY_ID" ] && extra=(--server-side-encryption aws:kms --ssekms-key-id "$SSE_KMS_KEY_ID")
  "$AWS" s3api put-object --bucket "$bucket" --key "$key" --body "$file" \
    --checksum-algorithm SHA256 --profile "$PROFILE" ${extra[@]+"${extra[@]}"} > /dev/null
}

make_key() {  # <engine> <file> <ino> <gen> <start> <end>  (hour partition fixed at cut time)
  printf '%s/%s/%s/%s/%s.%s.g%s.%s-%s.gz' "$PREFIX" "$1" "$HOST" "$(date -u +%Y/%m/%d/%H)" \
    "$(basename "$2")" "$3" "$4" "$5" "$6"
}

# complete_len <file> <off> <len> <live:1|0> <avail> <age> : bytes that end on a line boundary
complete_len() {
  local f=$1 off=$2 len=$3 live=$4 avail=$5 age=$6 partial
  read_range "$f" "$off" "$len" "$TMP/cand" || { echo 0; return; }
  if [ "$(tail -c 1 "$TMP/cand" | od -An -tx1 | tr -d ' \n')" = "0a" ]; then echo "$len"; return; fi
  # last line is incomplete
  if [ "$live" = 0 ] && [ "$len" -eq "$avail" ]; then echo "$len"; return; fi     # rotated: final flush
  partial=$(tail -n 1 "$TMP/cand" | wc -c | tr -d ' ')
  if [ "$partial" -ge "$len" ]; then                                              # no newline at all
    if [ "$len" -ge "$MAX_CHUNK" ]; then
      warn "line longer than MAX_CHUNK in $f @ $off - shipping it split"; echo "$len"; return
    fi
    if [ "$age" -ge "$PARTIAL_FLUSH_SEC" ]; then
      warn "incomplete last line in $f @ $off older than ${PARTIAL_FLUSH_SEC}s - shipping as is"; echo "$len"; return
    fi
    echo 0; return
  fi
  echo $((len - partial))
}

# ship_pending <file> : upload the range recorded in S_PSTART..S_PEND to S_PKEY
ship_pending() {
  local f=$1 len=$((S_PEND - S_PSTART))
  read_range "$f" "$S_PSTART" "$len" "$TMP/chunk" || { warn "cannot read $f [$S_PSTART,$S_PEND)"; return 1; }
  gzip -n -c "$TMP/chunk" > "$TMP/chunk.gz"
  if s3_put "$TMP/chunk.gz" "$BUCKET" "$S_PKEY"; then
    S_OFF=$S_PEND; S_PKEY=""; S_PSTART=0; S_PEND=0; S_PSINCE=0
    CHUNKS=$((CHUNKS + 1)); BYTES_SHIPPED=$((BYTES_SHIPPED + len))
    return 0
  fi
  return 1
}

# process_file <engine> <file> <inode> <live:1|0>
process_file() {
  local engine=$1 f=$2 ino=$3 live=$4
  local st="$STATE_DIR/${engine}__${ino}" size avail age len loops=0
  size=$(file_size "$f") || { FAILED=$((FAILED + 1)); return 1; }
  FILES_TRACKED=$((FILES_TRACKED + 1))

  if state_load "$st"; then
    if [ "$S_FPL" -gt 0 ] && [ "$(fingerprint "$f" "$S_FPL")" != "$S_FP" ]; then
      warn "$f: content no longer matches the tracked file (inode reuse/rewrite) - new generation; $((S_SIZE - S_OFF)) unshipped bytes of the old file are lost"
      S_GEN=$((S_GEN + 1)); S_OFF=0; S_PKEY=""; S_PSTART=0; S_PEND=0; S_PSINCE=0; S_FPL=0; S_FP=""
    elif [ "$size" -lt "$S_OFF" ] || { [ -n "$S_PKEY" ] && [ "$size" -lt "$S_PEND" ]; }; then
      warn "$f: truncated ($size < $S_OFF) - new generation"
      S_GEN=$((S_GEN + 1)); S_OFF=0; S_PKEY=""; S_PSTART=0; S_PEND=0; S_PSINCE=0
    fi
  else
    [ "$size" -gt 0 ] || return 0                       # nothing to fingerprint yet
  fi
  if [ "$S_FPL" -eq 0 ]; then
    S_FPL=$(( size < 256 ? size : 256 ))
    [ "$S_FPL" -gt 0 ] || return 0
    S_FP=$(fingerprint "$f" "$S_FPL")
  fi
  S_PATH=$f

  while [ "$loops" -lt "$MAX_CHUNKS_PER_RUN" ]; do
    loops=$((loops + 1))
    if [ -z "$S_PKEY" ]; then
      avail=$((size - S_OFF))
      if [ "$avail" -le 0 ]; then S_PSINCE=0; break; fi
      [ "$S_PSINCE" -gt 0 ] || S_PSINCE=$NOW
      age=$((NOW - S_PSINCE))
      if [ "$live" = 1 ] && [ "$avail" -lt "$MIN_BYTES" ] && [ "$age" -lt "$MAX_AGE_SEC" ]; then break; fi
      len=$avail; [ "$len" -gt "$MAX_CHUNK" ] && len=$MAX_CHUNK
      len=$(complete_len "$f" "$S_OFF" "$len" "$live" "$avail" "$age")
      [ "$len" -gt 0 ] || break
      S_PSTART=$S_OFF; S_PEND=$((S_OFF + len))
      S_PKEY=$(make_key "$engine" "$f" "$ino" "$S_GEN" "$S_PSTART" "$S_PEND")
      S_SIZE=$size
      state_save "$st"                                  # persist range + key BEFORE uploading
    fi
    if ! ship_pending "$f"; then
      FAILED=$((FAILED + 1)); warn "upload FAILED: $f [$S_PSTART,$S_PEND) -> $S_PKEY (will retry same key)"
      S_SIZE=$size; state_save "$st"
      PENDING_BYTES=$((PENDING_BYTES + size - S_OFF))
      return 1
    fi
    S_SIZE=$size; state_save "$st"
  done
  S_SIZE=$size; state_save "$st"
  PENDING_BYTES=$((PENDING_BYTES + size - S_OFF))
  return 0
}

write_heartbeat() {
  [ "$HEARTBEAT_BUCKET" = "none" ] && return 0
  local last_ok_file="$STATE_DIR/.last_success" last_ok
  [ "$FAILED" -eq 0 ] && echo "$NOW" > "$last_ok_file"
  last_ok=$(cat "$last_ok_file" 2>/dev/null || echo 0)
  printf '{"host":"%s","version":"%s","ts":%s,"last_success":%s,"files":%s,"chunks":%s,"bytes_shipped":%s,"pending_bytes":%s,"failed":%s,"warnings":%s}\n' \
    "$HOST" "$VERSION" "$NOW" "$last_ok" "$FILES_TRACKED" "$CHUNKS" "$BYTES_SHIPPED" "$PENDING_BYTES" "$FAILED" "$WARNINGS" \
    > "$TMP/heartbeat.json"
  s3_put "$TMP/heartbeat.json" "$HEARTBEAT_BUCKET" "heartbeat/$HOST.json" \
    || warn "heartbeat upload failed"
}

# ------------------------------------------------------------------- main ---
mkdir -p "$STATE_DIR" || { echo "cannot create $STATE_DIR" >&2; exit 1; }
TMP=$(mktemp -d) || exit 1
LOCKDIR="$STATE_DIR/.lock"
cleanup() { rm -rf "$TMP"; rmdir_lock; }
rmdir_lock() { [ "${HAVE_LOCK:-0}" = 1 ] && rm -rf "$LOCKDIR"; }
trap cleanup EXIT

# single instance (portable lock: mkdir is atomic; stale locks are detected by pid)
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  oldpid=$(cat "$LOCKDIR/pid" 2>/dev/null || echo "")
  if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
    log "another instance is running (pid $oldpid) - exiting"; exit 0
  fi
  rm -rf "$LOCKDIR"; mkdir "$LOCKDIR" || exit 1
fi
HAVE_LOCK=1; echo $$ > "$LOCKDIR/pid"

for src in "${SOURCES[@]}"; do
  IFS='|' read -r engine dir pattern <<< "$src"
  [ -d "$dir" ] || { log "skip $engine: $dir not found"; continue; }

  # 1. live files
  while IFS= read -r -d '' f; do
    ino=$(file_inode "$f") || continue
    st="$STATE_DIR/${engine}__${ino}"
    if [ ! -f "$st" ] && [ "$MAX_NEW_FILE_AGE_HOURS" -gt 0 ]; then
      mt=$(file_mtime "$f") || continue
      if [ $((NOW - mt)) -gt $((MAX_NEW_FILE_AGE_HOURS * 3600)) ]; then
        warn "skipping never-seen file older than ${MAX_NEW_FILE_AGE_HOURS}h: $f (raise MAX_NEW_FILE_AGE_HOURS to ship it)"
        continue
      fi
    fi
    SEEN="$SEEN${engine}__${ino} "
    process_file "$engine" "$f" "$ino" 1
  done < <(find "$dir" -maxdepth 1 -type f -name "$pattern" -print0)

  # 2. tracked files that are no longer live (rotated away): finish them by inode
  for st in "$STATE_DIR/${engine}__"*; do
    [ -f "$st" ] || continue
    key=$(basename "$st")
    case "$SEEN" in *" $key "*) continue ;; esac
    ino=${key##*__}
    state_load "$st"
    f=$(find "$dir" -maxdepth 1 -type f -inum "$ino" -print -quit 2>/dev/null)
    if [ -z "$f" ]; then
      if [ -n "$S_PKEY" ] || [ "$S_SIZE" -gt "$S_OFF" ]; then
        warn "tracked file vanished with $((S_SIZE - S_OFF)) unshipped bytes (compressed/moved/deleted before it was finished?): $S_PATH"
      fi
      rm -f "$st"; continue
    fi
    SEEN="$SEEN$key "
    process_file "$engine" "$f" "$ino" 0
    if state_load "$st" && [ -z "$S_PKEY" ] && [ "$S_OFF" -ge "$(file_size "$f")" ] \
       && [ $((NOW - $(file_mtime "$f"))) -ge "$ROTATED_IDLE_SEC" ]; then
      rm -f "$st"
    fi
  done
done

write_heartbeat
log "host=$HOST chunks=$CHUNKS bytes=$BYTES_SHIPPED pending_bytes=$PENDING_BYTES failed=$FAILED warnings=$WARNINGS"
[ "$FAILED" -eq 0 ]
