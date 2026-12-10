# Keyless authentication with IAM Roles Anywhere

On-prem hosts get 1-hour AWS credentials by presenting an X.509 certificate signed by **your own private
CA** (self-signed, made with openssl; no AWS Private CA fee). No access keys exist anywhere.

```
host certificate (CN = host name) --aws_signing_helper--> Roles Anywhere --> session tag x509Subject/CN
                                                                      \--> role "shipper": PutObject only on
                                                          onprem/*/<CN>/*  and  heartbeat/<CN>.json
```

A host can only write under its own name. The shipper role has no read, list, delete or decrypt permission.
`infra/scripts/verify-pipeline.sh` proves this against the real account.

## Copy-only footprint per host

| Component | Linux | Windows |
|---|---|---|
| AWS CLI v2 | unzip + `./aws/install -i ~/aws-cli -b ~/bin` works without root; or the usual `/usr/local` install | the MSI/zip you already planned |
| `aws_signing_helper` | one binary, copy to `/usr/local/bin` | one `.exe`, copy to `C:\Program Files\Amazon` |
| Certificate + key | `/etc/db-logs/certificate.pem`, `private_key.pem` (`root:dblogs 0640`) | files in `C:\ProgramData\AWS\certs` with an ACL for the SQL Agent account only, or the user certificate store |

Download `aws_signing_helper` from the AWS Roles Anywhere documentation page ("credential helper") and
verify the checksum/signature published there before copying it to hosts.

## 1. Create the CA (once, on an admin workstation)

```bash
./infra/scripts/pki-create-ca.sh ~/dbaudit-pki/ca "TAP DB Audit Logs CA" 3650   # asks for a passphrase
```

Keep `ca.key` offline (vault/HSM). `ca.crt` is public and goes to Terraform:

```bash
terraform -chdir=infra/stack apply -var-file=../envs/sandbox.tfvars -var "ca_certificate_pem=$(cat ~/dbaudit-pki/ca/ca.crt)"
```

The stack outputs `trust_anchor_arn`, `profile_arn`, `role_arn` for the `aws_config` files.

## 2. Issue a certificate per host

```bash
./infra/scripts/pki-issue-host-cert.sh ~/dbaudit-pki/ca ~/dbaudit-pki/issued LEGACY-SQL-01 365
PFX_PASSWORD='...' ./infra/scripts/pki-issue-host-cert.sh ... LEGACY-SQL-01   # also writes a .pfx (Windows store variant)
```

The CN must equal the S3 host folder: `hostname -s` on Linux, `%COMPUTERNAME%` (upper case) on Windows.
Add every CN to `expected_hosts` in the tfvars so silent hosts are detected.

## 3. Configure the host

* Linux: `linux/aws_config.example` -> `/etc/db-logs/aws_config`.
* Windows: `windows/aws_config.example` -> `C:\ProgramData\dblogs\aws_config`.

Test as the account that runs the job (`dblogs`, or `KW\sql_service`):

```bash
AWS_CONFIG_FILE=/etc/db-logs/aws_config aws sts get-caller-identity --profile dblogs
```

## Windows certificate store: what was verified

The helper's README says that on Windows it works **exclusively with the current user's "MY" store**
(CNG key stays in the store). The first exporter README used `--system-store-name MY`; I could not find that flag in the helper's README
(only `--cert-selector`), so do not copy it without checking `--help` on your version. Practical consequences:

* Variant A (files with NTFS ACL) needs no store import and has no profile requirement for the service
  account. This is the default recommendation: simplest, no installation.
* Variant B (non-exportable key in the store) requires importing the PFX **as the SQL Agent service
  account** (`certutil -user -importPFX "MY" ...` in a session of that account). A service account without a
  loaded profile may not be able to use its user store: test it before choosing this variant.
  Run `aws_signing_helper credential-process --help` on the version you deploy to confirm the flags.

## Rotation and expiry

* Host certificates: reissue before expiry (365 days by default), replace the files, no Terraform change.
* CA certificate: update `ca_certificate_pem` and apply; during an overlap, a bundle with old and new CA works.
* Alerts: Roles Anywhere emits `Roles Anywhere Certificate Expiration State Change` events to EventBridge
  (matched by the `*-rolesanywhere-expiry` rule, which sends them to the alerts SNS topic). The default
  notification thresholds are used; you can tune them with `aws rolesanywhere put-notification-settings`.
  An expired certificate also shows up as a silent host within 15 minutes through the heartbeat check.
