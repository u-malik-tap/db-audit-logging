the sql query to fetch the data



DECLARE @cur nvarchar(260) =
  (SELECT audit_file_path FROM sys.dm_server_audit_status WHERE name = N'TAP_Audit');

SELECT *
FROM sys.fn_get_audit_file(@cur, DEFAULT, DEFAULT)
 WHERE event_time > DATEADD(MINUTE, -30, SYSUTCDATETIME())  -- optional, times are UTC
ORDER BY event_time DESC;



