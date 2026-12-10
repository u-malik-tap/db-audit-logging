# SQL Server audit exporter

`windows/Export-SqlAuditToS3.ps1` reads new records from the `.sqlaudit` files of the server audit
(`TAP_Audit`, files rolled at 1 GB) and ships them to S3 as gzipped JSON lines. It runs every minute from
a SQL Agent job, **one job per AG replica** (the audit and its files are per instance).

Works under Windows PowerShell 5.1 (what a CmdExec step starts) and PowerShell 7. I could only run the
test suite on PowerShell 7 and with SQL Server and AWS mocked; the first run on a real replica is part of
Task 8 and should be watched (`C:\ProgramData\dblogs\export.log`).

## Pipeline

```
fn_get_audit_file --> pending\*.jsonl.gz --> batches\*.jsonl.gz --> S3
   (bookmark)           (exactly-once        (>=5 MB or >=4 min,    (key from file name,
                         hand-over)           one gzip member)       SHA256 checksum)
```

1. **Export.** Reads after the bookmark `(file, offset)` kept in `[DBA].[dbo].[audit_export_bookmark]`
   (a local database, not in the AG). The audit folder comes from `sys.server_file_audits` unless
   `AuditPath` is set. Rows are ordered by `file_name, audit_file_offset`, capped by `MaxRows` per run.
2. **Crash-safe hand-over.** `.tmp` data -> meta file with the end bookmark -> rename to final -> commit
   the bookmark in SQL -> delete the meta. On the next start:
   * a `.tmp` without final file is discarded (the rows are read again);
   * a final file that still has a meta file is "exported, bookmark not committed": the bookmark is applied from the meta;
   * pending files already merged into a batch are removed.
   So a crash at any point yields neither loss nor duplicates in the outbox.
3. **Batch.** Pending files are merged when >= `BatchBytes` (5 MB) wait or the oldest is >= `BatchMaxAgeSec`
   (240 s) old. Output is a single gzip member (safe for Athena).
4. **Upload.** `aws s3api put-object --checksum-algorithm SHA256`. The S3 key is derived only from the batch
   file name (`<Prefix>/<HOST>/<YYYY/MM/DD/HH>/<name>`), so a retry always hits the same key. Batches
   upload oldest first and stop at the first failure. Uploading continues even when SQL Server is
   unreachable, so a backlog drains.
5. **Heartbeat.** `heartbeat/<HOST>.json` in the heartbeat bucket (last success, backlog, `gap`, `ag_role`, warnings).

Every event carries `server`, `instance` and `ag_role` (PRIMARY / SECONDARY / NONE / UNKNOWN) so SecOps can
tell which replica produced it. Audit records are written on the replica where the activity happened;
the same event is **not** duplicated across replicas.

## Gap detection

If the bookmarked file no longer exists (rolled over and deleted before it was fully read), the script
reads **all newer files**, logs `WARNING GAP ...`, and sets `"gap": true` in the heartbeat, which alerts
SecOps/ops. The records after the bookmarked offset in the deleted file are unrecoverable, which is why
`MAX_ROLLOVER_FILES` should leave hours-to-days of headroom (`windows/sql/01-audit-setup.sql` uses 200 x 1 GB).
With no bookmark yet, only the last `InitialFiles` (2) files are read, with a warning.

## Setup per replica

1. **Audit** (once per replica): run `windows/sql/01-audit-setup.sql` after agreeing the action groups with SecOps.
2. **Files:**
   ```
   C:\Scripts\Export-SqlAuditToS3.ps1
   C:\ProgramData\dblogs\audit-export.psd1     (from windows/audit-export.psd1.example)
   C:\ProgramData\dblogs\aws_config            (from windows/aws_config.example; see docs/roles-anywhere.md)
   C:\Program Files\Amazon\AWSCLIV2\aws.exe
   C:\Program Files\Amazon\aws_signing_helper.exe  (single exe, copy only)
   ```
   Give the SQL Agent service account (`KW\sql_service`) Modify rights on `C:\ProgramData\dblogs`.
3. **Login, permissions and job:** run `windows/sql/02-exporter-login-and-job.sql` (SQLCMD mode).
4. **Test by hand as the service account**, then enable the job:
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Scripts\Export-SqlAuditToS3.ps1 -ConfigFile C:\ProgramData\dblogs\audit-export.psd1
   Get-Content C:\ProgramData\dblogs\export.log -Tail 20
   ```

### Permissions (verified in Microsoft docs)

| SQL Server | Needed for `sys.fn_get_audit_file` |
|---|---|
| 2022 and later | `VIEW SERVER SECURITY AUDIT` (granular) |
| 2019 and earlier | `CONTROL SERVER` (no narrower option) |

Plus `VIEW SERVER STATE` (audit status, AG role) and `db_owner` on the local `[DBA]` bookmark database.
Check the actual version of each replica: `SELECT SERVERPROPERTY('ProductMajorVersion')`.

## Upgrade from the first version

The first version kept its outbox directly in `C:\ProgramData\dblogs\staging`. On the first run the new
script moves those files into `staging\batches` and uploads them, and keeps using the same
`audit_export_bookmark` table, so no events are skipped or repeated.

## Output fields

`server, instance, ag_role, event_time (UTC ISO-8601), sequence_number, action_id, action_name, succeeded,
session_id, server_principal_name, database_principal_name, target_server_principal_name, client_ip,
application_name, host_name, database_name, schema_name, object_name, statement, additional_information,
file_name, audit_file_offset`.

## Tests

`make test-windows` (Pester): JSON escaping and types, row limits, key stability, read plan (initial, resume,
gap, empty), every crash window of the hand-over, batching by size and age, ordering and retries of uploads,
heartbeat.
