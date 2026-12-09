/*
  01-audit-setup.sql - SQL Server Audit for the S3 export.

  Run on EVERY replica of the availability group (server audits are instance-level and are not
  replicated). Review the action groups with SecOps before running in production.

  Change @AuditPath. Use a local disk with enough room for MAX_ROLLOVER_FILES x 1 GB.
  Rollover files are deleted by SQL Server once MAX_ROLLOVER_FILES is reached, so size it so the
  exporter (runs every minute) can never fall behind by more than that: 200 x 1 GB is hours-to-days of
  headroom on a busy server; the exporter logs a GAP warning if a file disappears before it was read.
*/
USE master;
GO
DECLARE @AuditPath nvarchar(260) = N'D:\SQLAudit\';          -- <== EDIT (must exist, SQL Server service account needs write access)

IF NOT EXISTS (SELECT 1 FROM sys.server_audits WHERE name = N'TAP_Audit')
BEGIN
    DECLARE @sql nvarchar(max) = N'
    CREATE SERVER AUDIT [TAP_Audit]
    TO FILE (FILEPATH = N''' + @AuditPath + N''', MAXSIZE = 1 GB, MAX_ROLLOVER_FILES = 200, RESERVE_DISK_SPACE = OFF)
    WITH (QUEUE_DELAY = 1000, ON_FAILURE = CONTINUE);';   -- CONTINUE: an audit problem must not stop production
    EXEC (@sql);
END
GO
ALTER SERVER AUDIT [TAP_Audit] WITH (STATE = ON);
GO

IF NOT EXISTS (SELECT 1 FROM sys.server_audit_specifications WHERE name = N'TAP_Audit_Server_Spec')
BEGIN
    CREATE SERVER AUDIT SPECIFICATION [TAP_Audit_Server_Spec]
    FOR SERVER AUDIT [TAP_Audit]
        ADD (FAILED_LOGIN_GROUP),
        ADD (SUCCESSFUL_LOGIN_GROUP),                      -- chatty on busy servers: remove if SecOps agrees
        -- ADD (LOGOUT_GROUP),                             -- very chatty, normally not needed for investigations
        ADD (SERVER_ROLE_MEMBER_CHANGE_GROUP),
        ADD (DATABASE_ROLE_MEMBER_CHANGE_GROUP),
        ADD (SERVER_PRINCIPAL_CHANGE_GROUP),
        ADD (DATABASE_PRINCIPAL_CHANGE_GROUP),
        ADD (SERVER_PERMISSION_CHANGE_GROUP),
        ADD (DATABASE_PERMISSION_CHANGE_GROUP),
        ADD (SCHEMA_OBJECT_PERMISSION_CHANGE_GROUP),
        ADD (SERVER_OBJECT_CHANGE_GROUP),
        ADD (DATABASE_OBJECT_CHANGE_GROUP),
        ADD (SCHEMA_OBJECT_CHANGE_GROUP),
        ADD (AUDIT_CHANGE_GROUP),
        ADD (BACKUP_RESTORE_GROUP),
        ADD (DBCC_GROUP),
        ADD (TRACE_CHANGE_GROUP),
        ADD (SERVER_OPERATION_GROUP)
    WITH (STATE = ON);
END
GO

/*
  Database-level specification (DML on sensitive data). Repeat per database that needs it; edit the
  USE, the schema/table list and the principals. Database audit specifications live INSIDE the user
  database, so they are replicated to the secondary replicas by the availability group, but the
  server audit they reference must exist (and be started) on every replica.

USE [TAPDB_LV];
GO
CREATE DATABASE AUDIT SPECIFICATION [TAP_Audit_DB_Spec]
FOR SERVER AUDIT [TAP_Audit]
    ADD (SELECT, INSERT, UPDATE, DELETE ON SCHEMA::[dbo] BY [public]),
    ADD (SCHEMA_OBJECT_ACCESS_GROUP)
WITH (STATE = ON);
GO
*/

-- Verify
SELECT a.name, s.status_desc, s.audit_file_path, f.max_file_size, f.max_rollover_files
FROM sys.server_audits a
JOIN sys.server_file_audits f ON f.audit_id = a.audit_id
LEFT JOIN sys.dm_server_audit_status s ON s.audit_id = a.audit_id
WHERE a.name = N'TAP_Audit';
