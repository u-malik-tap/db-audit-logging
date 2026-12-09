# Shared bats helpers for db-logs-to-s3.sh.
# A fake `aws` stores uploaded objects under $FAKE_S3/<bucket>/<key>, and a fake
# `date` lets tests pin the hour partition.

SCRIPT="${BATS_TEST_DIRNAME}/../db-logs-to-s3.sh"

common_setup() {
  TEST_ROOT="$(mktemp -d)"
  export FAKE_S3="$TEST_ROOT/s3"
  export FAKE_AWS_LOG="$TEST_ROOT/aws.log"
  export FAKE_FAIL_FILE="$TEST_ROOT/fail-count"     # number of upcoming put-object calls that fail
  export FAKE_HOUR_FILE="$TEST_ROOT/hour"
  LOGDIR="$TEST_ROOT/logs"
  STATE="$TEST_ROOT/state"
  mkdir -p "$FAKE_S3" "$LOGDIR" "$TEST_ROOT/bin"
  : > "$FAKE_AWS_LOG"

  cat > "$TEST_ROOT/bin/aws" <<'EOF'
#!/usr/bin/env bash
# fake aws: s3api put-object --bucket B --key K --body F ...
echo "$*" >> "$FAKE_AWS_LOG"
bucket="" key="" body=""
while [ $# -gt 0 ]; do
  case "$1" in
    --bucket) bucket=$2; shift ;;
    --key) key=$2; shift ;;
    --body) body=$2; shift ;;
  esac
  shift
done
if [ -s "$FAKE_FAIL_FILE" ]; then
  n=$(cat "$FAKE_FAIL_FILE")
  if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$FAKE_FAIL_FILE"; echo "simulated failure" >&2; exit 1; fi
fi
mkdir -p "$FAKE_S3/$bucket/$(dirname "$key")"
cp "$body" "$FAKE_S3/$bucket/$key"
EOF
  cat > "$TEST_ROOT/bin/date" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "+%Y/%m/%d/%H" ] && [ -s "$FAKE_HOUR_FILE" ]; then
  cat "$FAKE_HOUR_FILE"; exit 0
fi
exec /bin/date "$@"
EOF
  chmod +x "$TEST_ROOT/bin/aws" "$TEST_ROOT/bin/date"
  export PATH="$TEST_ROOT/bin:$PATH"
  write_conf
}

# write_conf [extra config lines]
write_conf() {
  cat > "$TEST_ROOT/conf" <<EOF
BUCKET="audit"
HEARTBEAT_BUCKET="audit-hb"
PREFIX="onprem"
AWS="$TEST_ROOT/bin/aws"
STATE_DIR="$STATE"
HOST="testhost"
MIN_BYTES=1
MAX_AGE_SEC=240
SOURCES=("postgresql|$LOGDIR|postgresql-*.json")
$*
EOF
  export DBLOGS_CONFIG="$TEST_ROOT/conf"
}

common_teardown() { rm -rf "$TEST_ROOT"; }

run_shipper() { bash "$SCRIPT" 2>&1; }

# all shipped log data for the engine, objects ordered by start offset, decompressed
shipped_data() {
  local f start
  find "$FAKE_S3/audit" -type f -name '*.gz' 2>/dev/null | while IFS= read -r f; do
    start=$(printf '%s' "$f" | sed -E 's/.*\.g([0-9]+)\.([0-9]+)-[0-9]+\.gz$/\1 \2/')
    printf '%s\t%s\n' "$start" "$f"
  done | sort -n -k1,1 -k2,2 | cut -f2- | while IFS= read -r f; do gzip -dc "$f"; done
}
count_objects() { find "$FAKE_S3/audit" -type f -name '*.gz' 2>/dev/null | wc -l | tr -d ' '; }
