#!/usr/bin/env bats

load helper

setup()    { common_setup; }
teardown() { common_teardown; }

@test "smoke: script passes bash syntax check" {
  run bash -n "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "ships new complete lines and holds back a partial last line" {
  printf '{"a":1}\n{"a":2}\n{"a":3' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$status" -eq 0 ]
  [ "$(shipped_data)" = $'{"a":1}\n{"a":2}' ]
  # the partial line completes later and is shipped exactly once
  printf '}\n' >> "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$status" -eq 0 ]
  [ "$(shipped_data)" = $'{"a":1}\n{"a":2}\n{"a":3}' ]
  [ "$(count_objects)" -eq 2 ]
}

@test "second run with no new data uploads nothing (no duplicates)" {
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
}

@test "incremental runs ship each byte exactly once" {
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'l3\n' >> "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'l4\nl5\n' >> "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$(shipped_data)" = $'l1\nl2\nl3\nl4\nl5' ]
}

@test "batching: small young data is held, then shipped once old enough" {
  write_conf 'MIN_BYTES=1000000'
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 0 ]
  # age the pending data: pending-since is stored in state
  f=$(ls "$STATE"/postgresql__*)
  sed -i.bak 's/^PSINCE=.*/PSINCE=1000/' "$f"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
  [ "$(shipped_data)" = "l1" ]
}

@test "batching: data over MIN_BYTES ships immediately" {
  write_conf 'MIN_BYTES=10'
  printf 'aaaaaaaaaa\nbbbbbbbbbb\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
}

@test "rotation: renamed file is finished by inode and nothing is lost" {
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'l3\n' >> "$LOGDIR/postgresql-1.json"        # written just before rotation
  mv "$LOGDIR/postgresql-1.json" "$LOGDIR/postgresql-1.json.1"
  printf 'n1\n' > "$LOGDIR/postgresql-1.json"         # new live file
  run run_shipper
  [ "$status" -eq 0 ]
  all=$(find "$FAKE_S3/audit" -type f -name '*.gz' -exec sh -c 'gzip -dc "$1"' _ {} \; | sort)
  [ "$all" = $'l1\nl2\nl3\nn1' ]
}

@test "rotated file with an incomplete last line is flushed as final" {
  printf 'l1\nl2' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  mv "$LOGDIR/postgresql-1.json" "$LOGDIR/postgresql-1.json.1"
  run run_shipper
  [ "$(shipped_data)" = $'l1\nl2' ]
}

@test "truncation starts a new generation and ships the new content" {
  printf 'l1\nl2\nl3\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'x1\n' > "$LOGDIR/postgresql-1.json"          # copytruncate-style rewrite, same inode
  run run_shipper
  [[ "$output" == *"truncated"* ]]
  [ "$(count_objects)" -eq 2 ]
  find "$FAKE_S3/audit" -type f -name '*.g1.*' | grep -q .
}

@test "same inode rewritten with different content is detected (fingerprint)" {
  printf 'alpha-alpha-alpha\nbeta\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'ZZZZ-different-content-that-is-longer-than-before\nmore\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  [[ "$output" == *"no longer matches"* ]]
  find "$FAKE_S3/audit" -type f -name '*.g1.*' | grep -q .
}

@test "empty file creates no state and no upload" {
  : > "$LOGDIR/postgresql-1.json"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 0 ]
  [ -z "$(ls "$STATE" | grep postgresql__ || true)" ]
}

@test "failed upload exits 1, keeps range+key, and retries the SAME key across an hour boundary" {
  echo "2026/12/09/10" > "$FAKE_HOUR_FILE"
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  echo 1 > "$FAKE_FAIL_FILE"
  run run_shipper
  [ "$status" -eq 1 ]
  [ "$(count_objects)" -eq 0 ]
  pkey=$(sed -n 's/^PKEY=//p' "$STATE"/postgresql__*)
  [[ "$pkey" == *"/2026/12/09/10/"* ]]
  echo "2026/12/09/11" > "$FAKE_HOUR_FILE"             # the hour changes before the retry
  run run_shipper
  [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
  [ -f "$FAKE_S3/audit/$pkey" ]
  [ "$(shipped_data)" = $'l1\nl2' ]
}

@test "failure does not lose or duplicate data when new lines arrive meanwhile" {
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  echo 1 > "$FAKE_FAIL_FILE"
  run run_shipper; [ "$status" -eq 1 ]
  printf 'l2\n' >> "$LOGDIR/postgresql-1.json"
  run run_shipper; [ "$status" -eq 0 ]
  [ "$(shipped_data)" = $'l1\nl2' ]
}

@test "crash after upload but before state commit re-uploads to the same key (idempotent)" {
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$status" -eq 0 ]
  f=$(ls "$STATE"/postgresql__*)
  key=$(find "$FAKE_S3/audit" -type f -name '*.gz' | sed "s#$FAKE_S3/audit/##")
  # simulate the crash: pending range still recorded, offset not advanced
  sed -i.bak -e 's/^OFF=.*/OFF=0/' -e "s#^PKEY=.*#PKEY=$key#" -e 's/^PSTART=.*/PSTART=0/' -e 's/^PEND=.*/PEND=6/' "$f"
  run run_shipper
  [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
  [ "$(shipped_data)" = $'l1\nl2' ]
}

@test "vanished file with unshipped bytes is reported as a warning" {
  write_conf 'MIN_BYTES=1000000'
  printf 'l1\nl2\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper                                      # held back (young + small)
  rm "$LOGDIR/postgresql-1.json"
  run run_shipper
  [[ "$output" == *"vanished with"* ]]
}

@test "never-seen old files are skipped with a warning" {
  printf 'old\n' > "$LOGDIR/postgresql-old.json"
  touch -t 202001010000 "$LOGDIR/postgresql-old.json"
  run run_shipper
  [[ "$output" == *"skipping never-seen file older than"* ]]
  [ "$(count_objects)" -eq 0 ]
}

@test "heartbeat object is written to the heartbeat bucket" {
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  hb="$FAKE_S3/audit-hb/heartbeat/testhost.json"
  [ -f "$hb" ]
  grep -q '"host":"testhost"' "$hb"
  grep -q '"failed":0' "$hb"
}

@test "heartbeat reports failures" {
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  echo 1 > "$FAKE_FAIL_FILE"
  run run_shipper
  [ "$status" -eq 1 ]
  grep -q '"failed":1' "$FAKE_S3/audit-hb/heartbeat/testhost.json"
}

@test "uploads use an explicit SHA256 checksum" {
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  grep -q -- '--checksum-algorithm SHA256' "$FAKE_AWS_LOG"
}

@test "a second concurrent instance exits without shipping" {
  mkdir -p "$STATE/.lock"; echo $$ > "$STATE/.lock/pid"   # this shell's pid is alive
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$status" -eq 0 ]
  [[ "$output" == *"another instance is running"* ]]
  [ "$(count_objects)" -eq 0 ]
}

@test "a stale lock is taken over" {
  mkdir -p "$STATE/.lock"; echo 999999 > "$STATE/.lock/pid"
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$status" -eq 0 ]
  [ "$(count_objects)" -eq 1 ]
}

@test "state survives a restart (new process continues at the saved offset)" {
  printf 'l1\n' > "$LOGDIR/postgresql-1.json"
  run run_shipper
  printf 'l2\n' >> "$LOGDIR/postgresql-1.json"
  run run_shipper
  [ "$(shipped_data)" = $'l1\nl2' ]
}
