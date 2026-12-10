# TODO when a new account has to run the shipper

Use this when a **different OS/service account** must run the exporter or shipper than the one it was
deployed for, for example: the SQL Agent service account changes, a job step gets a proxy, a new
`sql_service`-style user is created on another node, or the Linux `dblogs` user is replaced.

Nothing in AWS has to change for a new *account*: IAM Roles Anywhere identifies the **host** by its
certificate CN, not by the OS account that uses it. Anyone who can read the key can act as that host, so
every item below is about giving the new account exactly the access it needs, and taking it away from the old one.

> If you meant a new **AWS account** (for example a second Log Archive account), that is a different task:
> new bucket/KMS/role/trust anchor via Terraform and new `aws_config` values on every host. Tell me and I will document that instead.

## Windows (SQL Server exporter)

Replace `NEWACCT` with the new account, e.g. `KW\svc_auditexport`.

### 1. Files and folders
- [ ] **Certificate folder:** grant read on `C:\ProgramData\AWS\certs` (and keep inheritance off):
      `icacls C:\ProgramData\AWS\certs /grant "NEWACCT:(OI)(CI)R"` then `icacls C:\ProgramData\AWS /T`
      shows only Administrators, SYSTEM and the intended service accounts.
- [ ] **Working folder:** grant modify on `C:\ProgramData\dblogs` (config, `aws_config`, `staging`, `export.log`, `.last_success`):
      `icacls C:\ProgramData\dblogs /grant "NEWACCT:(OI)(CI)M"`.
- [ ] **Existing files owned by the old account:** `staging\pending`, `staging\batches` and `export.log` keep working
      (the new account has Modify), but check with `icacls C:\ProgramData\dblogs\staging /T`. A file left unreadable would stall the outbox.
- [ ] **Script and binaries:** `C:\Scripts\Export-SqlAuditToS3.ps1`, `C:\Program Files\Amazon\aws_signing_helper.exe` and
      `C:\Program Files\Amazon\AWSCLIV2\aws.exe` are readable and executable by the new account (default for Program Files; verify, and `C:\Scripts` too).
- [ ] **Config values that name the account:** `windows/aws_config.example` copy and `audit-export.psd1` contain no account name,
      but check any custom paths (for example under `C:\Users\<old account>`) and change them.
- [ ] **Certificate store variant only (Variant B):** the helper reads the *current user's* "MY" store, so the certificate
      has to be imported again as the new account (`certutil -user -importPFX "MY" ...`). The file variant needs nothing.
- [ ] **Passphrase / `--pkcs8-password`:** if `aws_config` carries the passphrase, the file's ACL must include the new account and exclude the old one.

### 2. SQL Server permissions
- [ ] Create the login and grants: re-run `windows/sql/02-exporter-login-and-job.sql` with `:setvar ExporterAccount "NEWACCT"`,
      or grant by hand:
      * SQL Server 2022+: `GRANT VIEW SERVER SECURITY AUDIT TO [NEWACCT];`  (2019 and older: `GRANT CONTROL SERVER TO [NEWACCT];`, needs security sign-off)
      * `GRANT VIEW SERVER STATE TO [NEWACCT];`
      * in the local `[DBA]` database: `CREATE USER [NEWACCT] FOR LOGIN [NEWACCT]; ALTER ROLE db_owner ADD MEMBER [NEWACCT];`
- [ ] **Do this on every replica** that the account will run on. `[DBA]` stays a local database that is not in the availability group.
- [ ] **Bookmark is not tied to the account:** `DBA.dbo.audit_export_bookmark` is keyed by audit name, so the new account continues
      where the old one stopped. Do not recreate or reset it (that would re-export history, which is locked in S3 for 365 days).

### 3. SQL Agent: who runs the job
- [ ] Find the current setting: `Get-CimInstance Win32_Service -Filter "Name like 'SQLAgent%'" | Select Name, StartName`.
- [ ] **Option A, change the Agent service account** (SQL Server Configuration Manager, not `services.msc`). The account needs
      the usual SQL Agent rights (sysadmin membership or the documented minimum) and a restart of the Agent is required.
- [ ] **Option B, give only the job step a proxy** (preferred when the Agent account should not see the key):
      ```sql
      USE msdb;
      CREATE CREDENTIAL [audit_export_cred] WITH IDENTITY = N'NEWACCT', SECRET = N'<password>';
      EXEC dbo.sp_add_proxy @proxy_name = N'audit_export_proxy', @credential_name = N'audit_export_cred', @enabled = 1;
      EXEC dbo.sp_grant_proxy_to_subsystem @proxy_name = N'audit_export_proxy', @subsystem_id = 3;   -- 3 = CmdExec
      EXEC dbo.sp_update_jobstep @job_name = N'DBA - Audit export to S3', @step_id = 1, @proxy_name = N'audit_export_proxy';
      ```
      The proxy account may need the Windows right "Log on as a batch job" (verify on the node). Keep the password out of the repo.
- [ ] Job owner: the owner of the job stays valid (`sp_update_job @owner_login_name`) and is not a disabled or removed login.

### 4. Test as the new account (before the old one is removed)
- [ ] Sign in as `NEWACCT` (or `runas /user:NEWACCT cmd`), then:
      ```
      set AWS_CONFIG_FILE=C:\ProgramData\dblogs\aws_config
      "C:\Program Files\Amazon\AWSCLIV2\aws.exe" sts get-caller-identity --profile dblogs
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Scripts\Export-SqlAuditToS3.ps1 -ConfigFile C:\ProgramData\dblogs\audit-export.psd1
      ```
- [ ] The run ends with `done failed=False`, the heartbeat refreshes, and the log shows no `ERROR`.
- [ ] Run the job once from SQL Agent (`EXEC msdb.dbo.sp_start_job N'DBA - Audit export to S3'`) and check the job history: this is the run with the real job identity.

### 5. Remove the old account's access
- [ ] `icacls` entries for the old account removed from `C:\ProgramData\AWS\certs` and `C:\ProgramData\dblogs`.
- [ ] SQL: `REVOKE`/drop the old login's `VIEW SERVER SECURITY AUDIT` / `CONTROL SERVER`, `VIEW SERVER STATE`, and `[DBA]` membership if the account is no longer used.
- [ ] Any copy of the key or passphrase in the old account's profile (Documents, Downloads, temp) is deleted.

## Linux (shell shipper)

Replace `newuser` with the new account. The default is the system user `dblogs`.

- [ ] **User exists** and can run the script: shell not required (`/usr/sbin/nologin` is fine), home `/var/lib/db-logs-to-s3`.
- [ ] **State directory** is owned by it: `chown -R newuser:newuser /var/lib/db-logs-to-s3 && chmod 0700 /var/lib/db-logs-to-s3`.
      The state files hold the offsets: keep them, do not delete (deleting makes the shipper re-ship whole files into the locked bucket).
- [ ] **Certificate and `aws_config`:** group or owner can read: `chown root:newuser /etc/db-logs/* && chmod 0640 /etc/db-logs/*`
      (or add the user to group `dblogs`). The user must be the only non-root reader of `private_key.pem`.
- [ ] **Read access to the logs:** group membership or ACL (`adm`, `postgres`, `mongod`) or `setfacl -R -m u:newuser:rX /var/log/postgresql`.
      Test: `sudo -u newuser head -c 200 /var/log/postgresql/postgresql-*.json`.
- [ ] **systemd unit:** change `User=`, `Group=` and `SupplementaryGroups=` in `/etc/systemd/system/db-logs-to-s3.service`, then
      `systemctl daemon-reload`. `ReadWritePaths=/var/lib/db-logs-to-s3` stays.
- [ ] **Lock directory:** remove a stale `/var/lib/db-logs-to-s3/.lock` left by the old user if no process is running.
- [ ] **Test as the new user:**
      `sudo -u newuser env AWS_CONFIG_FILE=/etc/db-logs/aws_config DBLOGS_CONFIG=/etc/db-logs-to-s3.conf /usr/local/bin/db-logs-to-s3.sh`
      ends with `failed=0` and no new `WARN`; then restart the timer: `systemctl restart db-logs-to-s3.timer`.
- [ ] **Old account:** remove its read access to the key, delete files it created that are no longer needed, and disable or delete it if unused.

## Terraform-driven nodes
- [ ] When the node rollout is automated, the account name must be a variable: the SQL grants (step 2), the `icacls` lines (step 1),
      the proxy or Agent account (step 3) and the Linux unit `User=` should all take it from one input, so a change is one edit and not five.
- [ ] Secrets (key passphrase, proxy credential password) come from a secret store, never from the repository or Terraform state in plain text.

## Evidence to keep
- [ ] Output of `get-caller-identity`, the first successful run log, the SQL Agent job history showing the new identity, the `icacls /T` output, and the date the old account's access was removed.
