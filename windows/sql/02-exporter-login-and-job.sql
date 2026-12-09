/*
  02-exporter-login-and-job.sql - least-privilege login for the exporter + the SQL Agent job.

  Run on EVERY replica. Use SQLCMD mode (SSMS: Query > SQLCMD Mode) or replace the variables:
    :setvar ExporterAccount "KW\sql_service"       -- account that runs the SQL Agent job step
    :setvar ScriptPath      "C:\Scripts\Export-SqlAuditToS3.ps1"
    :setvar ConfigPath      "C:\ProgramData\dblogs\audit-export.psd1"

  Permissions (verified against Microsoft docs for sys.fn_get_audit_file):
    SQL Server 2022 and later : VIEW SERVER SECURITY AUDIT   (granular, preferred)
    SQL Server 2019 and older : CONTROL SERVER                (no narrower option exists)
  The exporter also reads sys.dm_server_audit_status and sys.dm_hadr_availability_replica_states
  (VIEW SERVER STATE) and writes only to the local [DBA] bookmark table.
*/
:setvar ExporterAccount "KW\sql_service"
:setvar ScriptPath      "C:\Scripts\Export-SqlAuditToS3.ps1"
:setvar ConfigPath      "C:\ProgramData\dblogs\audit-export.psd1"

USE master;
GO
-- ---------------------------------------------------------------- bookmark database (local, NOT in the AG)
IF DB_ID(N'DBA') IS NULL CREATE DATABASE [DBA];
GO

-- ---------------------------------------------------------------- permissions
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$(ExporterAccount)')
    CREATE LOGIN [$(ExporterAccount)] FROM WINDOWS;
GO
GRANT VIEW SERVER STATE TO [$(ExporterAccount)];
GO
IF CAST(SERVERPROPERTY('ProductMajorVersion') AS int) >= 16
    EXEC (N'GRANT VIEW SERVER SECURITY AUDIT TO [$(ExporterAccount)];');
ELSE
BEGIN
    PRINT 'SQL Server < 2022: fn_get_audit_file needs CONTROL SERVER. Granting it (review with your DBA/security team).';
    EXEC (N'GRANT CONTROL SERVER TO [$(ExporterAccount)];');
END
GO
USE [DBA];
GO
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'$(ExporterAccount)')
    CREATE USER [$(ExporterAccount)] FOR LOGIN [$(ExporterAccount)];
ALTER ROLE db_owner ADD MEMBER [$(ExporterAccount)];     -- creates/maintains only dbo.audit_export_bookmark in this local DB
GO

-- ---------------------------------------------------------------- SQL Agent job, every minute
USE msdb;
GO
IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'DBA - Audit export to S3')
    EXEC dbo.sp_delete_job @job_name = N'DBA - Audit export to S3';
GO
EXEC dbo.sp_add_job      @job_name = N'DBA - Audit export to S3', @enabled = 1,
     @description = N'Ships new SQL Server Audit events to S3 (Export-SqlAuditToS3.ps1). Failure = exit code 1.';
EXEC dbo.sp_add_jobstep  @job_name = N'DBA - Audit export to S3', @step_name = N'export',
     @subsystem = N'CmdExec',
     @command   = N'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(ScriptPath)" -ConfigFile "$(ConfigPath)"',
     @retry_attempts = 0, @on_fail_action = 2;
IF EXISTS (SELECT 1 FROM dbo.sysschedules WHERE name = N'DBA - audit export every 1 minute')
    EXEC dbo.sp_delete_schedule @schedule_name = N'DBA - audit export every 1 minute', @force_delete = 1;
EXEC dbo.sp_add_schedule @schedule_name = N'DBA - audit export every 1 minute', @freq_type = 4, @freq_interval = 1,
     @freq_subday_type = 4, @freq_subday_interval = 1;
EXEC dbo.sp_attach_schedule @job_name = N'DBA - Audit export to S3', @schedule_name = N'DBA - audit export every 1 minute';
EXEC dbo.sp_add_jobserver   @job_name = N'DBA - Audit export to S3';
GO
-- SQL Agent never starts a job that is still running, so slow runs cannot overlap.
