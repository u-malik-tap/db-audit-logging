# Manual deployment on one production node (Windows and Linux)

Use this to deploy the shippers by hand on **one** SQL Server node and **one** Linux node, using the
certificate material DevOps provided. Do the Linux and Windows parts independently.

> **Production warning.** The production bucket uses Object Lock in COMPLIANCE mode (365 days). Everything
> the shipper uploads is locked for a year and cannot be deleted by anyone. Do not upload test files or
> experiment against it. The checklists below use the real shipper and real audit data only, and they have
> dry-run steps (credentials check, manual run of a small source) before anything is scheduled.

## 0. What you need from DevOps (both nodes)

| Item | Example / note |
|---|---|
| Host certificate (PEM) | CN **must equal** the host name: `hostname -s` on Linux, `%COMPUTERNAME%` on Windows |
| Private key (PEM) and its **passphrase** | the key is encrypted; see "Encrypted private key" below |
| Chain / intermediates (PEM) | CA certificate(s) that sign the host certificate |
| Trust anchor ARN, profile ARN, role ARN | Roles Anywhere values |
| Audit bucket name, heartbeat bucket name, region | `tap-sec-database-audit-logs`, ... |
| KMS key ARN | the bucket key; the role needs `kms:GenerateDataKey` and `kms:Encrypt` on it |
| `aws_signing_helper` binary (Linux and Windows) and AWS CLI v2 | download from AWS; verify the published checksum |

### Encrypted private key (you have the key and its passphrase)

`aws_signing_helper` accepts the key in these forms. Check which one you have with `head -1 private_key.pem`:

| First line | Meaning | What to do |
|---|---|---|
| `-----BEGIN ENCRYPTED PRIVATE KEY-----` | PKCS#8, encrypted | usable with `--pkcs8-password`, or decrypt (option 1) |
| `-----BEGIN RSA PRIVATE KEY-----` or `BEGIN EC PRIVATE KEY` with `Proc-Type: 4,ENCRYPTED` | traditional OpenSSL encryption | **not supported by the helper**: convert with option 1 |
| `-----BEGIN PRIVATE KEY-----` | not encrypted | nothing to do |

The shipper runs unattended every minute, so the node must be able to use the key without a human typing the
passphrase. Choose one option and agree it with security:

1. **Decrypt once into an unencrypted PKCS#8 key and protect it with file permissions/ACLs (recommended).**
   The passphrase is typed once and never stored on the node. Run on the node as root/admin, then delete the
   encrypted original (keep it in the vault):
   ```
   openssl pkcs8 -topk8 -nocrypt -in private_key.enc.pem -out private_key.pem      # asks for the passphrase
   ```
   Keep `private_key.pem` readable only by the service account (steps A4 / B4). On Windows without openssl, do this on
   any machine that has it and transfer `private_key.pem` securely.
2. **Keep the key encrypted and give the helper the passphrase.** Append `--pkcs8-password <passphrase>` to the
   `credential_process` line of `aws_config`. Downsides: the passphrase sits in plain text in `aws_config` (so
   that file is as sensitive as the key, with little real gain), and it is visible in the process list while the
   helper runs. If you use this, protect `aws_config` exactly like the key (`0640 root:dblogs` / ACL for the
   service account only). Never put the passphrase in the repo, a ticket or chat.

If you got a `.pfx`/`.p12` instead, use the Windows certificate-store variant in `docs/roles-anywhere.md`, or
convert it with `openssl pkcs12 -nodes`.

**Check with DevOps before starting** (a wrong role is the most likely reason the first test fails):

- [ ] The shipper role's **trust policy** trusts `rolesanywhere.amazonaws.com` (actions `sts:AssumeRole`,
      `sts:TagSession`, `sts:SetSourceIdentity`, condition on the trust anchor ARN). The policy document
      in `docs/roles_and_policies.md` trusted `rds.amazonaws.com`, which will not work for on-prem hosts.
- [ ] The role can `s3:PutObject` to `onprem/*/<CN>/*` in the audit bucket and to `heartbeat/<CN>.json` in
      the heartbeat bucket, and use the KMS key. (It needs no read/list/delete rights.)
- [ ] The audit bucket policy does not deny `PutObject` with SHA256 checksum headers, and has default
      SSE-KMS encryption. (The shipper sends a SHA256 checksum, which Object Lock requires.)
- [ ] The certificate CN of this node is in the monitoring `expected_hosts` list (so a silent node alerts).
- [ ] An alert recipient is subscribed to the SNS topic.

---

## A. Linux node (PostgreSQL and/or MongoDB)

Assumptions: systemd, bash 4+, `gzip`, `coreutils`, root/sudo, outbound HTTPS (443) to S3, STS/Roles Anywhere
and KMS endpoints (through a proxy if needed, see step 8).

### A1. Prepare the source (audit data must exist before shipping)
- [ ] **PostgreSQL 15+:** `pgaudit` installed, `shared_preload_libraries = 'pgaudit'`, `log_destination = 'jsonlog'`,
      `logging_collector = on`, `pgaudit.log = 'ddl, role, write'` (see `docs/linux-shipper.md`).
      `shared_preload_libraries` needs a **restart**: raise a change request. `CREATE EXTENSION pgaudit;` in each database.
- [ ] **MongoDB:** audit log enabled (`auditLog.destination: file`, `format: JSON`, `path: /var/log/mongodb/audit.json`).
      Only Percona Server for MongoDB and MongoDB Enterprise have it. Community has none: leave MongoDB out of `SOURCES`.
- [ ] Confirm the files exist and contain audit events:
      `ls -l /var/log/postgresql/postgresql-*.json /var/log/mongodb/audit.json` and `grep -c AUDIT /var/log/postgresql/postgresql-*.json | tail -1`
- [ ] MongoDB rotation uses `delaycompress` (logrotate) so the rotated file stays readable one more cycle.

### A2. Copy binaries (no package installation)
- [ ] AWS CLI v2: `unzip awscli-exe-linux-x86_64.zip && sudo ./aws/install` (or `-i ~/aws-cli -b ~/bin` without root).
      `aws --version`
- [ ] `aws_signing_helper` to `/usr/local/bin/aws_signing_helper`, `chmod 0755`. `aws_signing_helper version`

### A3. Install the shipper
From a checkout/copy of this repo on the node:
- [ ] `sudo ./linux/install.sh` (creates user `dblogs`, `/var/lib/db-logs-to-s3`, `/etc/db-logs`, the script,
      systemd units; does **not** start the timer)
- [ ] `id dblogs` shows the user. `ls -l /usr/local/bin/db-logs-to-s3.sh /etc/systemd/system/db-logs-to-s3.*`

### A4. Place the certificate files
- [ ] Copy the files from DevOps:
  ```
  /etc/db-logs/certificate.pem      certificate
  /etc/db-logs/private_key.pem      private key (unencrypted PKCS#8 after option 1 in section 0)
  /etc/db-logs/certificate_chain.pem     chain / intermediates
  ```
- [ ] Permissions: `sudo chown root:dblogs /etc/db-logs/* && sudo chmod 0640 /etc/db-logs/private_key.pem /etc/db-logs/certificate.pem /etc/db-logs/certificate_chain.pem`
- [ ] The key matches the certificate (the two hashes must be equal):
  ```
  openssl x509 -in /etc/db-logs/certificate.pem -noout -pubkey | openssl sha256
  openssl pkey -in /etc/db-logs/private_key.pem -pubout | openssl sha256
  ```
- [ ] CN equals the host name: `openssl x509 -in /etc/db-logs/certificate.pem -noout -subject` vs `hostname -s`
- [ ] Not expired: `openssl x509 -in /etc/db-logs/certificate.pem -noout -enddate`; note the date for the rotation calendar
- [ ] The chain verifies: `openssl verify -CAfile /etc/db-logs/certificate_chain.pem /etc/db-logs/certificate.pem` prints `OK`
- [ ] Key format handled as described in "Encrypted private key" (section 0). After decrypting, `head -1 /etc/db-logs/private_key.pem` shows `-----BEGIN PRIVATE KEY-----` and the encrypted original is removed from the node. With option 2, the openssl hash check above needs `-passin`.

### A5. Configure AWS
- [ ] `sudo install -m 0640 -o root -g dblogs linux/aws_config.example /etc/db-logs/aws_config`, then edit:
      `<TRUST_ANCHOR_ARN>`, `<PROFILE_ARN>`, `<ROLE_ARN>`, region. If the chain must be supplied explicitly,
      add `--intermediates /etc/db-logs/certificate_chain.pem` to the `credential_process` line.
      (I did not verify that flag name: confirm with `aws_signing_helper credential-process --help`.)
- [ ] **Credential test as the service user** (no S3 write yet):
  ```
  sudo -u dblogs env AWS_CONFIG_FILE=/etc/db-logs/aws_config aws sts get-caller-identity --profile dblogs
  ```
  Expected: an assumed-role ARN for the shipper role.
  - `AccessDenied` / `not authorized to perform sts:AssumeRole` or `TagSession`: the role trust policy (see section 0).
  - `certificate ... not trusted` / `unable to verify`: wrong chain or wrong trust anchor.
  - connection errors: proxy/firewall (step A8).

### A6. Configure the shipper
- [ ] `sudoedit /etc/db-logs-to-s3.conf`: `BUCKET`, `HEARTBEAT_BUCKET` (default `<BUCKET>-heartbeat`), `PROFILE=dblogs`,
      `AWS=/usr/local/bin/aws` (use the real path: `command -v aws`), `HOST` (leave unset: default is `hostname -s`,
      which must equal the certificate CN), `SOURCES` (only the sources that exist on this node).
- [ ] Optional `SSE_KMS_KEY_ID="<kms-key-arn>"` if the bucket does not apply KMS by default.
- [ ] `dblogs` can read the logs: `sudo -u dblogs head -c 200 /var/log/postgresql/postgresql-*.json`. If denied, add the
      right group in `SupplementaryGroups=` of the unit (`adm`, `postgres`, `mongod`) or use `setfacl`, then `systemctl daemon-reload`.
- [ ] Heads up: on the first run the shipper uploads the **whole current file from offset 0** (history in that file included).
      Files older than `MAX_NEW_FILE_AGE_HOURS` (48 h) that it has never seen are skipped with a WARN. All of it will be locked for 365 days.
      That is normally what SecOps wants. If not, decide before step A7.

### A7. First run by hand (watch it)
- [ ] `sudo -u dblogs env AWS_CONFIG_FILE=/etc/db-logs/aws_config DBLOGS_CONFIG=/etc/db-logs-to-s3.conf /usr/local/bin/db-logs-to-s3.sh`
- [ ] Output ends with `host=<name> chunks=N bytes=... failed=0 warnings=0` and the exit code is 0 (`echo $?`).
- [ ] State exists: `sudo ls -l /var/lib/db-logs-to-s3` (one `<engine>__<inode>` file per log file).
- [ ] Ask DevOps/SecOps to confirm in S3 (the shipper role cannot list): `onprem/<engine>/<host>/<YYYY>/<MM>/<dd>/<HH>/...gz`
      exists, encrypted with the KMS key, with the expected size, and `heartbeat/<host>.json` exists in the heartbeat bucket.
- [ ] Run it a second time: `chunks=0` (nothing duplicated). Add a line to the log (or wait), run again: only new bytes ship.

### A8. Proxy / firewall (only if step A5 or A7 fails with network errors)
- [ ] Allow 443 outbound to: `s3.<region>.amazonaws.com`, `sts` is not needed for Roles Anywhere but
      `rolesanywhere.<region>.amazonaws.com` and `kms.<region>.amazonaws.com` are.
- [ ] Proxy: add `Environment=HTTPS_PROXY=http://proxy:8080` and `Environment=NO_PROXY=...` to the systemd unit (and use `env` in manual tests).

### A9. Enable scheduling
- [ ] `sudo ./linux/install.sh --enable`
- [ ] `systemctl list-timers db-logs-to-s3.timer` shows the next run; `journalctl -u db-logs-to-s3 -n 30` shows `failed=0`.
- [ ] After 5 minutes: new audit lines appear in S3 (latency <= 5 min), heartbeat object is refreshed (ask DevOps to check `LastModified`).
- [ ] Remove the **old** script/cron job if one exists (`/etc/cron.d/db-logs-to-s3`), so two shippers never run.

### A10. Rollback
- [ ] `sudo systemctl disable --now db-logs-to-s3.timer`. Nothing local is deleted. Uploaded objects stay (locked).
      Re-enabling continues from the saved offsets.

### A11. Sign-off
- [ ] Certificate expiry date recorded, reminder 30 days before.
- [ ] DevOps confirmed the node is healthy in the monitoring (no SILENT/FAILING alert for 30 min).
- [ ] Silent-host test: `systemctl stop db-logs-to-s3.timer` for ~20 minutes, confirm the alert arrives, start it again.

---

## B. Windows node (SQL Server, Always On)

Assumptions: Windows Server with SQL Server and SQL Agent, PowerShell 5.1, admin rights, outbound HTTPS.
Do this on **each** AG replica separately (the audit and the job are per instance).

Accounts: the dedicated account `sql_service` (written `KW\sql_service` below; use the real domain/computer
prefix) is used to deploy and to run the exporter by hand on this first node. The scheduled job runs as the
**SQL Agent service account** (or a proxy), and that account must be able to read the certificate folder:

- [ ] Confirm which account the SQL Agent service runs as: `Get-CimInstance Win32_Service -Filter "Name like 'SQLAgent%'" | Select Name, StartName`.
      If it is `sql_service`, nothing more to do. If it is another account, grant that account read access to
      `C:\ProgramData\AWS\certs` in B4 (in addition to `sql_service`), or give the CmdExec job step a proxy
      (credential `sql_service`).
- [ ] `sql_service` has local admin (or equivalent) rights for this deployment (copy files, `icacls`, create the job).
      Remove the extra rights afterwards if they are not needed to run it.

### B1. Confirm the audit exists
- [ ] Run `windows/sql/01-audit-setup.sql` (edit `@AuditPath`) **only if** `TAP_Audit` does not exist:
      `SELECT name FROM sys.server_audits;`
- [ ] The audit is started and writing: `SELECT status_desc, audit_file_path FROM sys.dm_server_audit_status;`
      `STARTED`, and `.sqlaudit` files exist in that folder (rollover 1 GB; `MAX_ROLLOVER_FILES` high enough).
- [ ] Note the SQL Server version: `SELECT SERVERPROPERTY('ProductMajorVersion')` (decides the permission: 16+ = `VIEW SERVER SECURITY AUDIT`, older = `CONTROL SERVER`).
- [ ] Change request raised if the server audit setup is new (it affects production performance, review action groups with SecOps).

### B2. Copy binaries (no installer for the helper)
- [ ] AWS CLI v2 MSI installed: `& "C:\Program Files\Amazon\AWSCLIV2\aws.exe" --version`
- [ ] `aws_signing_helper.exe` copied to `C:\Program Files\Amazon\aws_signing_helper.exe`; verify the checksum and run `& "...\aws_signing_helper.exe" version`

### B3. Create folders and set permissions
- [ ] ```powershell
  New-Item -ItemType Directory -Force C:\Scripts, C:\ProgramData\dblogs, C:\ProgramData\AWS\certs | Out-Null
  icacls C:\ProgramData\dblogs /inheritance:r /grant "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "KW\sql_service:(OI)(CI)M"
  ```
- [ ] **Lock down the certificate folder before the key is placed in it.** `C:\ProgramData` is readable by every local
      user by default, and a new subfolder inherits that. Remove the inheritance and grant only what is needed:
  ```powershell
  icacls C:\ProgramData\AWS /inheritance:r /grant "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F"
  icacls C:\ProgramData\AWS\certs /inheritance:r /grant "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "KW\sql_service:(OI)(CI)R"
  icacls C:\ProgramData\AWS /T       # verify: no Users, Authenticated Users or Everyone entries anywhere
  ```
  If the SQL Agent runs as another account, add `"<AgentAccount>:(OI)(CI)R"` to the `certs` line.

### B4. Place and check the certificate files
Copy the three files from DevOps (over a secure channel, never email) into `C:\ProgramData\AWS\certs\`:

  ```
  certificate.pem          certificate
  private_key.pem          private key (unencrypted PKCS#8 after option 1 in section 0)
  certificate_chain.pem    chain / intermediates
  ```

- [ ] The folder ACL from B3 still holds after copying: `icacls C:\ProgramData\AWS\certs /T` shows only Administrators, SYSTEM,
      `sql_service` (read) and, if needed, the Agent account. If the files were copied with their own permissions, re-run the `certs` line of B3 with `/T`.
- [ ] No other copies of the key or its passphrase exist (Downloads, desktop, email, temp folders, shares, the previous `C:\Users\sql_service\Documents\AWS` folder). Delete them after confirming the files here work.
- [ ] CN equals `%COMPUTERNAME%` (upper case): `certutil -dump C:\ProgramData\AWS\certs\certificate.pem | findstr /i "Subject: NotAfter"`
- [ ] Not expired (`NotAfter`); record the date for the rotation calendar.
- [ ] Chain valid: `certutil -verify -urlfetch C:\ProgramData\AWS\certs\certificate.pem` (a private CA may report
      "revocation offline": acceptable only if DevOps confirms there is no CRL).
- [ ] Key and certificate belong together (ask DevOps for the check, or run the same openssl commands as A4 on a machine that has openssl).
- [ ] The key is handled as described in "Encrypted private key" (section 0): decrypted to an unencrypted PKCS#8 key (on a machine with openssl), or `--pkcs8-password` in `aws_config`. The encrypted original is deleted afterwards. For a `.pfx`, use the certificate-store variant (`windows/aws_config.example`, Variant B) and import it as the service account.

### B5. Configure AWS
- [ ] Copy `windows/aws_config.example` to `C:\ProgramData\dblogs\aws_config`, use **Variant A** (files), fill in
      `<TRUST_ANCHOR_ARN>`, `<PROFILE_ARN>`, `<ROLE_ARN>`, region. If the chain must be passed explicitly, add
      `--intermediates C:\ProgramData\AWS\certs\certificate_chain.pem` (flag name not verified: check `aws_signing_helper.exe credential-process --help`).
- [ ] **Credential test as `sql_service`** (sign in as `sql_service`, open `cmd`):
  ```
  set AWS_CONFIG_FILE=C:\ProgramData\dblogs\aws_config
  "C:\Program Files\Amazon\AWSCLIV2\aws.exe" sts get-caller-identity --profile dblogs
  ```
  Expected: an assumed-role ARN. Errors: see A5 (trust policy / chain / network).
  If the job will run under a different account or proxy, repeat this test **as that account** (for example with
  `runas /user:<account> "cmd /k ..."`, or a temporary CmdExec job whose output you read in the job history).
- [ ] If a proxy is needed, set `HttpsProxy` in the config file in step B6.

### B6. Install the exporter and its config
- [ ] Copy `windows/Export-SqlAuditToS3.ps1` to `C:\Scripts\`
- [ ] Copy `windows/audit-export.psd1.example` to `C:\ProgramData\dblogs\audit-export.psd1` and edit:
      `SqlInstance` (this replica, e.g. `localhost\TAPDB` / `localhost\TAPDB_01`), `AuditName`, `AuditPath` (leave empty to read it from SQL Server),
      `Bucket`, `HeartbeatBucket`, `AwsProfile=dblogs`, `AwsConfigFile`, `AwsExe`, `HttpsProxy`.
- [ ] Decide how much history to start with: `InitialFiles = 2` reads the last two audit files (up to ~2 x 1 GB).
      All of it will be locked in S3 for 365 days. Use `1` for less, then adjust.
- [ ] Set `MaxRows` if you want to cap each run (default 500000); a large backlog drains over several runs.
- [ ] Unblock if the file came from a download: `Unblock-File C:\Scripts\Export-SqlAuditToS3.ps1`

### B7. Permissions and bookmark database
- [ ] Run `windows/sql/02-exporter-login-and-job.sql` in SQLCMD mode with `ExporterAccount=KW\sql_service`,
      `ScriptPath`, `ConfigPath`. It creates the local `[DBA]` database (**not** in the AG), the grants, and the SQL Agent job.
- [ ] **Immediately disable the job** until the manual test passes:
      `EXEC msdb.dbo.sp_update_job @job_name = N'DBA - Audit export to S3', @enabled = 0;`
- [ ] On SQL Server 2019 or older the script grants `CONTROL SERVER`: get security approval first.
- [ ] `DBA` is a local database that is **not** in the availability group: `SELECT name FROM sys.availability_databases_cluster;` must not list it.

### B8. First run by hand (watch it)
- [ ] Signed in as `sql_service` (cmd or PowerShell), once manually:
  ```
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\Scripts\Export-SqlAuditToS3.ps1 -ConfigFile C:\ProgramData\dblogs\audit-export.psd1
  ```
  (SQL Agent runs PowerShell 5.1; the script was tested on PowerShell 7 with mocks, so this run is the real compatibility test.)
- [ ] Exit code 0; `Get-Content C:\ProgramData\dblogs\export.log -Tail 30` shows `exported N events`, `uploaded s3://...`, and `done failed=False`.
- [ ] Expected warning on the first run: `no bookmark - reading only the last N of M audit file(s)`. Anything else with `WARNING` or `ERROR` must be understood first.
- [ ] Bookmark exists: `SELECT * FROM DBA.dbo.audit_export_bookmark;`
- [ ] Outbox is empty after success: `Get-ChildItem C:\ProgramData\dblogs\staging -Recurse -File` (only `.last_success`).
- [ ] Ask DevOps/SecOps to confirm in S3: `onprem/sqlserver/<COMPUTERNAME>/<YYYY>/<MM>/<dd>/<HH>/<host>_<instance>_<stamp>.jsonl.gz`,
      readable JSON lines (decompress one and check `event_time`, `action_name`, `server_principal_name`, `ag_role`),
      and `heartbeat/<COMPUTERNAME>.json` in the heartbeat bucket.
- [ ] Run it again: `exported 0` or only new events (no repeats).

### B9. Enable scheduling
- [ ] `EXEC msdb.dbo.sp_update_job @job_name = N'DBA - Audit export to S3', @enabled = 1;`
- [ ] The job runs every minute and shows success in the history (`SELECT TOP 10 * FROM msdb.dbo.sysjobhistory ... ORDER BY run_date DESC`).
- [ ] After 5 minutes: new events in S3 (latency <= 5 min), heartbeat refreshed.
- [ ] Remove or disable the **old** export job/script if one exists, so two exporters never run against the same bookmark.

### B10. Rollback
- [ ] `EXEC msdb.dbo.sp_update_job @job_name = N'DBA - Audit export to S3', @enabled = 0;`
      The bookmark and outbox are kept; re-enabling continues where it stopped. Audit files stay on disk.
      Do **not** let the audit files fill the disk: keep `MAX_ROLLOVER_FILES` x 1 GB within the free space of the audit drive.

### B11. Sign-off
- [ ] Certificate expiry date recorded, reminder 30 days before.
- [ ] No SILENT/FAILING/GAP alert for this host for 30 minutes.
- [ ] Silent-host test: disable the job for ~20 minutes, confirm the alert, enable it again.
- [ ] Repeat B1 to B11 for the other replica(s) (own certificate with its own CN, own `SqlInstance`).

---

## C. Quick troubleshooting

| Symptom | Likely cause |
|---|---|
| `sts get-caller-identity` AccessDenied / not authorized to `TagSession` | role trust policy is not the Roles Anywhere one (section 0) |
| unable to verify certificate / invalid certificate | chain missing or wrong CA in the trust anchor; certificate expired |
| helper reports a password/decrypt/format error | key is traditional-encrypted PEM or the passphrase is wrong: convert/decrypt (section 0) |
| `AccessDenied` on `PutObject` | host name does not equal the certificate CN (the policy scopes by CN), or KMS permission missing |
| `Checksum`/`Content-MD5` error on Object Lock bucket | an older AWS CLI or a proxy stripping headers: use AWS CLI v2 |
| Linux WARN `tracked file vanished with N unshipped bytes` | log rotation compresses/moves too early (`delaycompress`) |
| Windows `GAP` in log/heartbeat | audit file rolled over before it was read: raise `MAX_ROLLOVER_FILES`, find why the job was down |
| Heartbeat missing but data present | heartbeat bucket name/permission wrong (data and heartbeat use different buckets) |

## D. Evidence to keep for the change record
- [ ] Command output of `get-caller-identity` (role ARN), the first-run log, the S3 object keys (from DevOps), certificate subject and expiry, the rollback owner.

## E. Changing the account that runs the shipper
See `docs/new-account-todo.md` (Windows and Linux checklists for a new service account).
