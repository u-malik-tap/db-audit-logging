#!/usr/bin/env bash
# Post-apply integration check for the shipper permissions (Tasks 2 and 3).
# Run ON a pilot host (or any machine holding a host certificate) with the Roles Anywhere profile:
#
#   AWS_CONFIG_FILE=/etc/db-logs/aws_config ./verify-pipeline.sh <audit-bucket> <heartbeat-bucket> <this-host-CN> [profile]
#
# It proves, with real S3 calls:
#   1. the host CAN write under onprem/<engine>/<its CN>/...
#   2. the host CAN write heartbeat/<its CN>.json
#   3. the host CANNOT write under another host's prefix
#   4. the host CANNOT read objects back
#   5. the host CANNOT delete object versions (bucket policy deny; prod) - informational in the sandbox
# Test objects are written under onprem/verify/<CN>/ and are subject to Object Lock retention
# (sandbox: 1 day governance; prod: 365 days compliance - do NOT run step 1 against prod).
# shellcheck disable=SC2015   # ok/bad only count, they never fail, so A && B || C is intended
set -uo pipefail
BUCKET=${1:?audit bucket}; HB=${2:?heartbeat bucket}; HOST=${3:?host CN}; PROFILE=${4:-dblogs}
pass=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass + 1)); }
bad()  { echo "FAIL  $*"; fail=$((fail + 1)); }
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
printf '{"verify":true}\n' | gzip -n > "$tmp"
put() { aws s3api put-object --bucket "$1" --key "$2" --body "$tmp" --checksum-algorithm SHA256 --profile "$PROFILE" > /dev/null 2>&1; }

aws sts get-caller-identity --profile "$PROFILE" > /dev/null 2>&1 && ok "credentials via Roles Anywhere" || { bad "cannot get credentials (certificate/profile?)"; exit 1; }

key="onprem/verify/$HOST/$(date -u +%Y/%m/%d/%H)/verify.$(date +%s).gz"
put "$BUCKET" "$key" && ok "write own prefix: $key" || bad "write own prefix"
put "$HB" "heartbeat/$HOST.json" && ok "write own heartbeat" || bad "write own heartbeat"
put "$BUCKET" "onprem/verify/NOT-$HOST/x.gz" && bad "wrote into ANOTHER host's prefix" || ok "another host's prefix denied"
put "$HB" "heartbeat/NOT-$HOST.json" && bad "wrote ANOTHER host's heartbeat" || ok "another host's heartbeat denied"
aws s3api get-object --bucket "$BUCKET" --key "$key" --profile "$PROFILE" /dev/null > /dev/null 2>&1 && bad "shipper can READ the bucket" || ok "read denied"
vid=$(aws s3api list-object-versions --bucket "$BUCKET" --prefix "$key" --profile "$PROFILE" --query 'Versions[0].VersionId' --output text 2>/dev/null || true)
if [ -n "$vid" ] && [ "$vid" != "None" ]; then
  aws s3api delete-object --bucket "$BUCKET" --key "$key" --version-id "$vid" --profile "$PROFILE" > /dev/null 2>&1 \
    && bad "shipper could DELETE a version" || ok "delete version denied"
else
  ok "list versions denied for the shipper (cannot even enumerate)"
fi

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
