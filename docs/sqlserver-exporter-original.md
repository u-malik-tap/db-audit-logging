> **Superseded** by [sqlserver-exporter.md](sqlserver-exporter.md) (hardened exporter v2). Kept for reference only: the
> `--system-store-name` flag and the hard-coded `CN=LEGACY-SQL-02` below should not be copied; see [roles-anywhere.md](roles-anywhere.md).

The full script is Export-SqlAuditToS3.ps1. I checked that it parses cleanly in PowerShell and tested its JSON formatting. I couldn’t run it against SQL Server or S3 here, so do the first run on one server and check the log.

What it does each minute

1. Finds where TAP_Audit writes its files, so no path is hard-coded.

2. Reads only new records, from the bookmarked file and offset onward. If there’s no bookmark yet, or that file has already rolled over, it reads only the last two audit files, never the whole folder.

3. Writes the records to a gzipped JSON-lines file in a local outbox, moves the bookmark forward, then uploads to s3://tap-db-audit-logs/onprem/sqlserver/<HOST>/YYYY/MM/DD/HH/.

4. If an upload fails, the file stays in the outbox and is retried on every run. Nothing is lost and nothing is sent twice.

5. Each event includes a readable action_name (LOGIN SUCCEEDED, LOGOUT, ...) next to the action_id, plus the login, client IP, application and host.

6. It logs to C:\ProgramData\dblogs\export.log and exits with 1 on any error, so the Agent job shows as failed.

Setup, on each server (LEGACY-SQL-01 and -02)
1. Folders and files
```
C:\Scripts\Export-SqlAuditToS3.ps1
C:\ProgramData\dblogs\aws_config
C:\Program Files\Amazon\AWSCLIV2\aws.exe        (AWS CLI v2 installer)
C:\Program Files\Amazon\aws_signing_helper.exe     (IAM Roles Anywhere signing 
helper)
```
Give KW\sql_service (the SQL Agent account) modify rights on C:\ProgramData\dblogs.

2. C:\ProgramData\dblogs\aws_config (no keys):

```ini
[profile dblogs]
credential_process = "C:\Program Files\Amazon\aws_signing_helper.exe" credential-process --cert-selector "Key=x509Subject,Value=CN=LEGACY-SQL-02" --system-store-name MY --trust-anchor-arn <trust-anchor-arn> --profile-arn <profile-arn> --role-arn <role-arn>
region = eu-west-1
```

Import the server’s certificate, with a non-exportable private key, so that KW\sql_service can use it. Check `aws_signing_helper credential-process --help` on your version to see whether it reads the computer store or that account’s personal store, and import the certificate into the right one. Then test as that account:

cmd
```PS
runas /user:KW\sql_service "cmd /k set AWS_CONFIG_FILE=C:\ProgramData\dblogs\aws_config && aws sts get-caller-identity --profile dblogs"

```

3. Bookmark database (the script creates the table itself):

```sql
IF DB_ID(N'DBA') IS NULL CREATE DATABASE [DBA];   -- local, NOT in the AG4. 
```

SQL Agent job, every 1 minute. Change -SqlInstance to localhost\TAPDB_01 on LEGACY-SQL-01:

```sql
USE msdb;
EXEC dbo.sp_add_job      @job_name = N'DBA - Audit export to S3', @enabled = 1;
EXEC dbo.sp_add_jobstep  @job_name = N'DBA - Audit export to S3', @step_name = N'export',
     @subsystem = N'CmdExec',
     @command   = N'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Scripts\Export-SqlAuditToS3.ps1" -SqlInstance "localhost\TAPDB"',
     @retry_attempts = 0;
EXEC dbo.sp_add_schedule @schedule_name = N'every 1 minute', @freq_type = 4, @freq_interval = 1,
     @freq_subday_type = 4, @freq_subday_interval = 1;
EXEC dbo.sp_attach_schedule @job_name = N'DBA - Audit export to S3', @schedule_name = N'every 1 minute';
EXEC dbo.sp_add_jobserver   @job_name = N'DBA - Audit export to S3';
```

SQL Agent never starts a job that’s still running, so slow runs can’t overlap.
