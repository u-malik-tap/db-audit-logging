#!/usr/bin/env bash
# Create the self-signed private CA used as the Roles Anywhere trust anchor (openssl only, no AWS Private CA).
#   ./pki-create-ca.sh <output-dir> [ca-common-name] [valid-days]
# Output: <dir>/ca.key (KEEP OFFLINE, encrypted)   <dir>/ca.crt (public: give it to Terraform)
set -euo pipefail
dir=${1:?output dir}; cn=${2:-TAP DB Audit Logs CA}; days=${3:-3650}
umask 077
mkdir -p "$dir"
[ ! -e "$dir/ca.key" ] || { echo "$dir/ca.key already exists - refusing to overwrite" >&2; exit 1; }

# ECDSA P-256 is supported by Roles Anywhere and keeps files small. The CA key is passphrase-protected:
# openssl asks for the passphrase (store it in your password vault; the CA key never goes on a DB host).
# Set CA_KEY_PASSPHRASE for non-interactive use (CI/tests); otherwise openssl prompts.
pass_out=(); [ -z "${CA_KEY_PASSPHRASE:-}" ] || pass_out=(-passout env:CA_KEY_PASSPHRASE)
pass_in=();  [ -z "${CA_KEY_PASSPHRASE:-}" ] || pass_in=(-passin env:CA_KEY_PASSPHRASE)
openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -v2 aes-256-cbc ${pass_out[@]+"${pass_out[@]}"} -out "$dir/ca.key"

cat > "$dir/ca.ext" <<'EOF'
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOF
openssl req -new -x509 -key "$dir/ca.key" ${pass_in[@]+"${pass_in[@]}"} -sha256 -days "$days" \
  -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=v3_ca\nprompt=no\n[dn]\nCN=%s\n[v3_ca]\n%s\n' "$cn" "$(cat "$dir/ca.ext")") \
  -out "$dir/ca.crt"
rm -f "$dir/ca.ext"
echo "created $dir/ca.crt (public) and $dir/ca.key (secret, keep offline)"
openssl x509 -in "$dir/ca.crt" -noout -subject -enddate
