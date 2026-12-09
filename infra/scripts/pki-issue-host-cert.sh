#!/usr/bin/env bash
# Issue a host certificate whose CN is the host name used in the S3 keys.
#   ./pki-issue-host-cert.sh <ca-dir> <out-dir> <host-CN> [valid-days]
# Output: <out-dir>/<CN>.crt  <out-dir>/<CN>.key (unencrypted PKCS#8, protect with file permissions/ACLs)
#         <out-dir>/<CN>.pfx  (only with PFX_PASSWORD set: for the Windows certificate-store variant)
#
# The CN decides which S3 prefix the host may write to, so it must match exactly:
#   Linux  : `hostname -s`        Windows: %COMPUTERNAME% (upper case)
# Rotation: issue a new certificate before expiry and replace the files (no Terraform change needed).
set -euo pipefail
ca=${1:?ca dir}; out=${2:?out dir}; cn=${3:?host CN}; days=${4:-365}
case "$cn" in *[!A-Za-z0-9._-]*) echo "CN may only contain letters, digits, dot, dash, underscore" >&2; exit 1 ;; esac
umask 077
mkdir -p "$out"
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt -out "$out/$cn.key"
ext=$(mktemp); trap 'rm -f "$ext" "$out/$cn.csr"' EXIT
cat > "$ext" <<'EOF'
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
openssl req -new -key "$out/$cn.key" -subj "/CN=$cn" -out "$out/$cn.csr"
pass_in=(); [ -z "${CA_KEY_PASSPHRASE:-}" ] || pass_in=(-passin env:CA_KEY_PASSPHRASE)   # else openssl prompts
openssl x509 -req -in "$out/$cn.csr" -CA "$ca/ca.crt" -CAkey "$ca/ca.key" ${pass_in[@]+"${pass_in[@]}"} -CAcreateserial -days "$days" -sha256 \
  -extfile "$ext" -out "$out/$cn.crt"
if [ -n "${PFX_PASSWORD:-}" ]; then
  openssl pkcs12 -export -inkey "$out/$cn.key" -in "$out/$cn.crt" -certfile "$ca/ca.crt" -passout env:PFX_PASSWORD -out "$out/$cn.pfx"
fi
openssl x509 -in "$out/$cn.crt" -noout -subject -enddate
