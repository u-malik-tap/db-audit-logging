<#
.SYNOPSIS
  Ship new SQL Server Audit events (.sqlaudit files) to S3 as gzipped JSON lines.

.DESCRIPTION
  Runs every minute from a SQL Agent job (one job per AG replica). Works with Windows
  PowerShell 5.1 (what SQL Agent CmdExec launches) and PowerShell 7.

  Pipeline (all state is local, nothing is read twice):
    1. EXPORT  - read audit records after the bookmark (file + offset, kept in
                 [DBA].[dbo].[audit_export_bookmark]) and stream them into a gzipped
                 JSONL file in <StagingDir>\pending.
                 Crash-safe, exactly-once hand-over to the outbox:
                   data -> .tmp ; meta (end bookmark) ; rename to final ; commit bookmark ; delete meta
                 A leftover .tmp is discarded (rows are re-read); a final file that still has
                 a meta file is "exported but not yet bookmarked" and the bookmark is applied
                 from the meta on the next run.
    2. BATCH   - pending files are merged (re-compressed as ONE gzip) into one batch when
                 >= BatchBytes are waiting or the oldest is >= BatchMaxAgeSec old. This keeps
                 latency < 5 min without uploading a tiny object every minute.
    3. UPLOAD  - every batch is uploaded with an explicit SHA256 checksum to a key derived
                 from the batch file name, so a retry always targets the same key.
    4. HEARTBEAT - a small JSON object (last success, backlog, gaps, AG role) is written to
                 the heartbeat bucket so a central check can alert on silent hosts.

  Detected problems are written to the log as WARNING and reported in the heartbeat:
    * "GAP": the bookmarked audit file was deleted by rollover before it was fully read.
    * first run without a bookmark (only the last -InitialFiles files are read).

  Credentials: IAM Roles Anywhere through the profile in -AwsConfigFile (no access keys).
  Exit code 0 = OK, 1 = failure (so the SQL Agent job shows the failure).

  Per-host settings can live in a PowerShell data file (-ConfigFile, default
  C:\ProgramData\dblogs\audit-export.psd1, see audit-export.psd1.example). Command line
  parameters win over the file.

.EXAMPLE
  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass `
    -File "C:\Scripts\Export-SqlAuditToS3.ps1" -ConfigFile "C:\ProgramData\dblogs\audit-export.psd1"
#>
[CmdletBinding()]
param(
    [string]$ConfigFile    = "C:\ProgramData\dblogs\audit-export.psd1",
    [string]$SqlInstance   = "localhost",
    [string]$AuditName     = "TAP_Audit",
    [string]$AuditPath     = "",                          # folder of the .sqlaudit files; empty = look it up in sys.server_file_audits
    [string]$BookmarkDb    = "DBA",                       # local admin DB, NOT in the AG
    [string]$Bucket        = "tap-db-audit-logs",
    [string]$HeartbeatBucket = "",                        # empty = "<Bucket>-heartbeat"; "none" disables
    [string]$Prefix        = "onprem/sqlserver",
    [string]$AwsProfile    = "dblogs",
    [string]$AwsConfigFile = "C:\ProgramData\dblogs\aws_config",
    [string]$AwsExe        = "C:\Program Files\Amazon\AWSCLIV2\aws.exe",
    [string]$StagingDir    = "C:\ProgramData\dblogs\staging",
    [string]$LogFile       = "C:\ProgramData\dblogs\export.log",
    [string]$HttpsProxy    = "",                          # e.g. http://proxy.kw.tap.local:8080
    [int]   $MaxRows       = 500000,                      # safety cap per run; the rest goes next run
    [int]   $InitialFiles  = 2,                           # files to read when there is no bookmark
    [int64] $BatchBytes    = 5242880,                     # upload when >= 5 MB (compressed) is waiting ...
    [int]   $BatchMaxAgeSec = 240                         # ... or the oldest waiting file is >= 4 min old
)

$script:Version = "2.0.0"

# --------------------------------------------------------------------------- config file
function Import-ExporterConfig {
    param([string]$Path, [hashtable]$Bound)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    $cfg = Import-PowerShellDataFile -LiteralPath $Path
    foreach ($k in $cfg.Keys) {
        if ($k -eq 'ConfigFile') { continue }
        if (-not $Bound.ContainsKey($k)) { Set-Variable -Name $k -Value $cfg[$k] -Scope Script }
    }
}

# --------------------------------------------------------------------------- JSON serializer
# Compiled once per process: much faster than formatting every field in PowerShell.
# Kept to C# 5 so Windows PowerShell 5.1 can compile it.
function Initialize-AuditJson {
    if ('AuditJson' -as [type]) { return }
    $src = @'
using System;
using System.Data;
using System.Globalization;
using System.IO;
using System.Text;

public static class AuditJson
{
    public static void WriteRecord(IDataRecord r, TextWriter w, string extraJson)
    {
        StringBuilder sb = new StringBuilder(512);
        sb.Append('{');
        sb.Append(extraJson);
        for (int i = 0; i < r.FieldCount; i++)
        {
            sb.Append(sb.Length > 1 ? "," : "");
            AppendString(sb, r.GetName(i));
            sb.Append(':');
            AppendValue(sb, r.IsDBNull(i) ? null : r.GetValue(i));
        }
        sb.Append('}');
        w.Write(sb.ToString());
        w.Write('\n');
    }

    public static string Quote(string s)
    {
        StringBuilder sb = new StringBuilder();
        AppendString(sb, s);
        return sb.ToString();
    }

    static void AppendValue(StringBuilder sb, object v)
    {
        if (v == null) { sb.Append("null"); return; }
        if (v is bool) { sb.Append((bool)v ? "true" : "false"); return; }
        if (v is DateTime)
        {
            sb.Append('"').Append(((DateTime)v).ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", CultureInfo.InvariantCulture)).Append('"');
            return;
        }
        if (v is DateTimeOffset)
        {
            sb.Append('"').Append(((DateTimeOffset)v).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", CultureInfo.InvariantCulture)).Append('"');
            return;
        }
        if (v is byte[])
        {
            byte[] b = (byte[])v;
            sb.Append("\"0x");
            for (int i = 0; i < b.Length; i++) sb.Append(b[i].ToString("X2", CultureInfo.InvariantCulture));
            sb.Append('"');
            return;
        }
        if (v is byte || v is short || v is int || v is long || v is decimal || v is sbyte || v is ushort || v is uint || v is ulong)
        {
            sb.Append(Convert.ToString(v, CultureInfo.InvariantCulture));
            return;
        }
        if (v is float || v is double)
        {
            double d = Convert.ToDouble(v, CultureInfo.InvariantCulture);
            if (double.IsNaN(d) || double.IsInfinity(d)) sb.Append("null");
            else sb.Append(d.ToString("R", CultureInfo.InvariantCulture));
            return;
        }
        AppendString(sb, Convert.ToString(v, CultureInfo.InvariantCulture));
    }

    static void AppendString(StringBuilder sb, string s)
    {
        sb.Append('"');
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            switch (c)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                case '\b': sb.Append("\\b"); break;
                case '\f': sb.Append("\\f"); break;
                default:
                    if (c < ' ') sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                    else if (char.IsSurrogate(c))
                    {
                        // keep valid pairs, replace lone surrogates (invalid in UTF-8 / JSON)
                        if (char.IsHighSurrogate(c) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1])) { sb.Append(c).Append(s[i + 1]); i++; }
                        else sb.Append("\\ufffd");
                    }
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
    }
}
'@
    $refs = if ($PSVersionTable.PSEdition -eq 'Core') { @('System.Data.Common') } else { @('System.Data') }
    Add-Type -TypeDefinition $src -Language CSharp -ReferencedAssemblies $refs
}

# --------------------------------------------------------------------------- logging
function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0:yyyy-MM-ddTHH:mm:ssZ} {1} {2}" -f (Get-Date).ToUniversalTime(), $Level, $Message
    if ($script:LogFile) {
        try { Add-Content -Path $script:LogFile -Value $line } catch { }
    }
    Write-Host $line
    if ($Level -eq "WARNING") { $script:Warnings++ }
}

# --------------------------------------------------------------------------- outbox naming
$script:StampRegex = '(?<first>\d{8}_\d{6,9})(?:__(?<last>\d{8}_\d{6,9}))?\.jsonl\.gz$'

function New-Stamp([datetime]$Utc) { return $Utc.ToString("yyyyMMdd_HHmmssfff", [Globalization.CultureInfo]::InvariantCulture) }

function ConvertFrom-Stamp([string]$Stamp) {
    $fmt = if ($Stamp.Length -eq 15) { "yyyyMMdd_HHmmss" } else { "yyyyMMdd_HHmmssfff" }   # 15 = legacy names without ms
    return [datetime]::ParseExact($Stamp, $fmt, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
}

# S3 key derived ONLY from the file name -> identical on every retry.
function Get-S3Key {
    param([string]$Prefix, [string]$HostName, [string]$FileName)
    if ($FileName -notmatch $script:StampRegex) { throw "Unexpected outbox file name: $FileName" }
    $t = ConvertFrom-Stamp $Matches['first']
    return "{0}/{1}/{2:yyyy}/{2:MM}/{2:dd}/{2:HH}/{3}" -f $Prefix, $HostName, $t, $FileName
}

# --------------------------------------------------------------------------- SQL helpers
function New-Cmd($conn, [string]$sql) {
    $c = $conn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 0; return $c
}

function Initialize-BookmarkTable($conn, [string]$Db) {
    (New-Cmd $conn @"
IF OBJECT_ID(N'[$Db].dbo.audit_export_bookmark') IS NULL
    EXEC(N'CREATE TABLE [$Db].dbo.audit_export_bookmark (
        audit_name   sysname       NOT NULL PRIMARY KEY,
        last_file    nvarchar(400) NOT NULL,
        last_offset  bigint        NOT NULL,
        last_run_utc datetime2     NOT NULL,
        last_rows    int           NOT NULL)');
"@).ExecuteNonQuery() | Out-Null
}

function Get-Bookmark($conn, [string]$Db, [string]$Audit) {
    $c = New-Cmd $conn "SELECT last_file, last_offset FROM [$Db].dbo.audit_export_bookmark WHERE audit_name = @n"
    [void]$c.Parameters.AddWithValue("@n", $Audit)
    $r = $c.ExecuteReader()
    try {
        if ($r.Read()) { return [pscustomobject]@{ File = [string]$r["last_file"]; Offset = [int64]$r["last_offset"] } }
        return $null
    } finally { $r.Close() }
}

function Set-Bookmark($conn, [string]$Db, [string]$Audit, [string]$File, [int64]$Offset, [int]$Rows) {
    $u = New-Cmd $conn @"
MERGE [$Db].dbo.audit_export_bookmark AS t
USING (SELECT @n AS audit_name) AS s ON t.audit_name = s.audit_name
WHEN MATCHED THEN UPDATE SET last_file = @f, last_offset = @o, last_run_utc = SYSUTCDATETIME(), last_rows = @r
WHEN NOT MATCHED THEN INSERT (audit_name, last_file, last_offset, last_run_utc, last_rows)
                      VALUES (@n, @f, @o, SYSUTCDATETIME(), @r);
"@
    [void]$u.Parameters.AddWithValue("@n", $Audit)
    [void]$u.Parameters.AddWithValue("@f", $File)
    [void]$u.Parameters.AddWithValue("@o", $Offset)
    [void]$u.Parameters.AddWithValue("@r", $Rows)
    [void]$u.ExecuteNonQuery()
}

function Get-AgRole($conn) {
    try {
        $c = New-Cmd $conn "SELECT TOP 1 role_desc FROM sys.dm_hadr_availability_replica_states WHERE is_local = 1"
        $v = $c.ExecuteScalar()
        if ($null -eq $v -or $v -is [DBNull]) { return "NONE" }
        return [string]$v
    } catch { return "UNKNOWN" }
}

# --------------------------------------------------------------------------- read plan
$script:Cols = @"
f.event_time, f.sequence_number, f.action_id, a.action_name, f.succeeded, f.session_id,
f.server_principal_name, f.database_principal_name, f.target_server_principal_name,
f.client_ip, f.application_name, f.host_name, f.database_name, f.schema_name, f.object_name,
f.statement, f.additional_information, f.file_name, f.audit_file_offset
"@
$script:ActJoin = "LEFT JOIN (SELECT action_id, MIN(name) AS action_name FROM sys.dm_audit_actions GROUP BY action_id) a ON a.action_id = f.action_id"

# Decide what to read. Returns Mode (Resume | Initial | Gap | Empty), the files to read, and a message.
#   Resume : bookmarked file still exists -> continue at file+offset, then any newer files
#   Gap    : bookmarked file is gone (rolled over / deleted) -> read ALL newer files, WARN that its tail is unknown
#   Initial: no bookmark -> only the last N files
function Get-ReadPlan {
    param([string]$Folder, [string]$AuditName, $Bookmark, [int]$InitialFiles)
    $files = @(Get-ChildItem -Path $Folder -Filter ("{0}_*.sqlaudit" -f $AuditName) -File -ErrorAction SilentlyContinue |
               Sort-Object Name)
    if ($files.Count -eq 0) { return [pscustomobject]@{ Mode = "Empty"; Files = @(); Message = "no audit files in $Folder" } }
    if ($null -eq $Bookmark) {
        $take = @($files | Select-Object -Last $InitialFiles)
        return [pscustomobject]@{ Mode = "Initial"; Files = $take
            Message = "no bookmark - reading only the last $($take.Count) of $($files.Count) audit file(s)" }
    }
    if (Test-Path -LiteralPath $Bookmark.File) {
        $leaf  = Split-Path -Leaf $Bookmark.File
        $newer = @($files | Where-Object { [string]::CompareOrdinal($_.Name, $leaf) -gt 0 })
        return [pscustomobject]@{ Mode = "Resume"; Files = $newer; Message = "" }
    }
    $leaf  = Split-Path -Leaf $Bookmark.File
    $newer = @($files | Where-Object { [string]::CompareOrdinal($_.Name, $leaf) -gt 0 })
    return [pscustomobject]@{ Mode = "Gap"; Files = $newer
        Message = "GAP: bookmarked file '$leaf' no longer exists; its records after offset $($Bookmark.Offset) cannot be recovered. Reading $($newer.Count) newer file(s). Check MAX_ROLLOVER_FILES / exporter lag." }
}

# --------------------------------------------------------------------------- streaming export
# Open-AuditWriter / Write-AuditRows / Close-AuditWriter: reader rows -> JSONL -> one gzip file.
# Several readers can be appended to the same writer.
function Open-AuditWriter([string]$TmpPath) {
    Initialize-AuditJson
    $fs = [IO.File]::Create($TmpPath)
    $gz = New-Object IO.Compression.GZipStream($fs, [IO.Compression.CompressionLevel]::Optimal)
    $sw = New-Object IO.StreamWriter($gz, (New-Object Text.UTF8Encoding($false)))
    return [pscustomobject]@{ Fs = $fs; Gz = $gz; Sw = $sw }
}
function Close-AuditWriter($Writer) { $Writer.Sw.Close(); $Writer.Gz.Close(); $Writer.Fs.Close() }

# Appends up to $Limit rows; $Position is updated with the file/offset of the last row. Returns the row count.
function Write-AuditRows {
    param($Writer, [System.Data.IDataReader]$Reader, [string]$ExtraJson, [int]$Limit, $Position)
    $rows = 0
    while ($rows -lt $Limit -and $Reader.Read()) {
        [AuditJson]::WriteRecord($Reader, $Writer.Sw, $ExtraJson)
        $Position.File   = [string]$Reader["file_name"]
        $Position.Offset = [int64]$Reader["audit_file_offset"]
        $rows++
    }
    return $rows
}

# --------------------------------------------------------------------------- outbox protocol
function Get-PendingDir([string]$Staging) { Join-Path $Staging "pending" }
function Get-BatchDir([string]$Staging)   { Join-Path $Staging "batches" }

# Hand a finished .tmp file to the outbox and advance the bookmark, crash-safely (see .DESCRIPTION).
function Complete-Export {
    param([string]$TmpPath, [string]$FinalPath, [string]$EndFile, [int64]$EndOffset, [int]$Rows, [scriptblock]$CommitBookmark)
    $meta = "$FinalPath.meta"
    $json = '{{"file":{0},"offset":{1},"rows":{2}}}' -f [AuditJson]::Quote($EndFile), $EndOffset, $Rows
    [IO.File]::WriteAllText("$meta.tmp", $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath "$meta.tmp" -Destination $meta -Force
    Move-Item -LiteralPath $TmpPath -Destination $FinalPath -Force          # data is now in the outbox
    & $CommitBookmark $EndFile $EndOffset $Rows                              # bookmark moves on
    Remove-Item -LiteralPath $meta -Force                                    # meta present == bookmark not yet committed
}

# Run first on every start: repair what a crash left behind.
function Restore-Outbox {
    param([string]$Staging, [scriptblock]$CommitBookmark)
    $pending = Get-PendingDir $Staging; $batches = Get-BatchDir $Staging
    New-Item -ItemType Directory -Force -Path $pending, $batches | Out-Null

    # files from the previous script version lived directly in the staging folder: they are complete batches
    foreach ($old in @(Get-ChildItem -Path $Staging -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue)) {
        Move-Item -LiteralPath $old.FullName -Destination (Join-Path $batches $old.Name) -Force
        Write-Log "migrated legacy outbox file $($old.Name)"
    }
    # never-finalized exports: the bookmark was not advanced, the rows will be read again
    foreach ($t in @(Get-ChildItem -Path $pending -Filter "*.tmp" -File -ErrorAction SilentlyContinue)) {
        if ($t.Name -like "*.meta.tmp") { Remove-Item -LiteralPath $t.FullName -Force; continue }
        $final = $t.FullName.Substring(0, $t.FullName.Length - 4)
        if (-not (Test-Path -LiteralPath $final)) {
            Remove-Item -LiteralPath $t.FullName -Force
            Remove-Item -LiteralPath "$final.meta" -Force -ErrorAction SilentlyContinue
            Write-Log "discarded incomplete export $($t.Name) (rows will be re-read)"
        }
    }
    # exported but bookmark not committed: apply it now
    foreach ($m in @(Get-ChildItem -Path $pending -Filter "*.jsonl.gz.meta" -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $data = $m.FullName.Substring(0, $m.FullName.Length - 5)
        if (Test-Path -LiteralPath $data) {
            $j = Get-Content -LiteralPath $m.FullName -Raw | ConvertFrom-Json
            & $CommitBookmark ([string]$j.file) ([int64]$j.offset) ([int]$j.rows)
            Write-Log "recovered bookmark from $($m.Name)"
        } else {
            Write-Log "dropping stale meta $($m.Name)"
        }
        Remove-Item -LiteralPath $m.FullName -Force
    }
    # pending files already merged into a batch (crash before they were deleted): drop them
    foreach ($b in @(Get-ChildItem -Path $batches -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue)) {
        if ($b.Name -match $script:StampRegex -and $Matches['last']) {
            $last = $Matches['last']
            foreach ($p in @(Get-ChildItem -Path $pending -Filter "*.jsonl.gz" -File)) {
                if ($p.Name -match $script:StampRegex -and [string]::CompareOrdinal($Matches['first'], $last) -le 0) {
                    Remove-Item -LiteralPath $p.FullName -Force
                    Write-Log "removed $($p.Name): already part of batch $($b.Name)"
                }
            }
        }
    }
    foreach ($t in @(Get-ChildItem -Path $batches -Filter "*.tmp" -File -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $t.FullName -Force          # incomplete batch: its sources are still in pending
    }
}

# Merge pending files into one batch when big or old enough. Returns the batch path or $null.
function New-Batch {
    param([string]$Staging, [string]$HostName, [string]$InstTag, [int64]$BatchBytes, [int]$BatchMaxAgeSec, [datetime]$NowUtc)
    $pending = Get-PendingDir $Staging; $batches = Get-BatchDir $Staging
    $files = @(Get-ChildItem -Path $pending -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue |
               Where-Object { -not (Test-Path -LiteralPath ($_.FullName + ".meta")) } | Sort-Object Name)
    if ($files.Count -eq 0) { return $null }
    $total = ($files | Measure-Object -Property Length -Sum).Sum
    $null = $files[0].Name -match $script:StampRegex
    $firstStamp = $Matches['first']
    $age = ($NowUtc - (ConvertFrom-Stamp $firstStamp)).TotalSeconds
    if ($total -lt $BatchBytes -and $age -lt $BatchMaxAgeSec) { return $null }

    $null = $files[-1].Name -match $script:StampRegex
    $lastStamp = $Matches['first']
    $name  = "{0}_{1}_{2}__{3}.jsonl.gz" -f $HostName, $InstTag, $firstStamp, $lastStamp
    $final = Join-Path $batches $name
    $tmp   = "$final.tmp"
    # Re-compress into ONE gzip member: readers such as Athena/Hadoop are not guaranteed to handle
    # multi-member gzip. Inputs are small (a few MB), so the extra CPU is negligible.
    $out = [IO.File]::Create($tmp)
    $gzOut = New-Object IO.Compression.GZipStream($out, [IO.Compression.CompressionLevel]::Optimal)
    try {
        foreach ($f in $files) {
            $in = [IO.File]::OpenRead($f.FullName)
            $gzIn = New-Object IO.Compression.GZipStream($in, [IO.Compression.CompressionMode]::Decompress)
            try { $gzIn.CopyTo($gzOut) } finally { $gzIn.Close(); $in.Close() }
        }
    } finally { $gzOut.Close(); $out.Close() }
    Move-Item -LiteralPath $tmp -Destination $final -Force
    foreach ($f in $files) { Remove-Item -LiteralPath $f.FullName -Force }
    return $final
}

# Upload with an explicit SHA256 checksum. $Uploader is injectable for tests.
function Send-ToS3 {
    param([string]$File, [string]$Bucket, [string]$Key)
    $prev = $ErrorActionPreference; $ErrorActionPreference = "Continue"   # native stderr must not throw on 5.1
    try {
        $out = & $script:AwsExe s3api put-object --bucket $Bucket --key $Key --body $File `
                   --checksum-algorithm SHA256 --profile $script:AwsProfile 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($code -ne 0) { foreach ($l in @($out)) { Write-Log "aws: $l" "ERROR" } }
    return ($code -eq 0)
}

# Upload all batches (oldest first). Stops at the first failure to keep ordering.
function Send-Batches {
    param([string]$Staging, [string]$Bucket, [string]$Prefix, [string]$HostName, [scriptblock]$Uploader)
    $uploaded = 0; $ok = $true
    foreach ($b in @(Get-ChildItem -Path (Get-BatchDir $Staging) -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $key = Get-S3Key -Prefix $Prefix -HostName $HostName -FileName $b.Name
        if (& $Uploader $b.FullName $Bucket $key) {
            Remove-Item -LiteralPath $b.FullName -Force
            $uploaded++
            Write-Log "uploaded s3://$Bucket/$key"
        } else {
            Write-Log "upload FAILED for $($b.Name) - kept for retry (same key)" "ERROR"
            $ok = $false; break
        }
    }
    return [pscustomobject]@{ Uploaded = $uploaded; Ok = $ok }
}

function Get-OutboxStats([string]$Staging) {
    $p = @(Get-ChildItem -Path (Get-PendingDir $Staging) -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue)
    $b = @(Get-ChildItem -Path (Get-BatchDir $Staging)   -Filter "*.jsonl.gz" -File -ErrorAction SilentlyContinue)
    $bytes = 0; foreach ($f in @($p) + @($b)) { $bytes += $f.Length }
    return [pscustomobject]@{ PendingFiles = $p.Count; Batches = $b.Count; Bytes = $bytes }
}

function Send-Heartbeat {
    param([string]$Bucket, [string]$HostName, [hashtable]$Data, [scriptblock]$Uploader)
    if (-not $Bucket -or $Bucket -eq "none") { return }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("hb_" + [guid]::NewGuid().ToString("N") + ".json")
    try {
        [IO.File]::WriteAllText($tmp, ($Data | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
        if (-not (& $Uploader $tmp $Bucket "heartbeat/$HostName.json")) { Write-Log "heartbeat upload failed" "WARNING" }
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

# --------------------------------------------------------------------------- main
function Invoke-Main {
    $ErrorActionPreference = "Stop"
    $script:Warnings = 0
    $hostName = $env:COMPUTERNAME                      # must match the certificate CN / S3 folder
    $instTag  = ($SqlInstance -split '\\')[-1]
    $script:AwsExe = $AwsExe; $script:AwsProfile = $AwsProfile
    $env:AWS_CONFIG_FILE = $AwsConfigFile
    if ($HttpsProxy) { $env:HTTPS_PROXY = $HttpsProxy }
    if (-not $HeartbeatBucket) { $HeartbeatBucket = "$Bucket-heartbeat" }
    New-Item -ItemType Directory -Force -Path $StagingDir, (Split-Path $LogFile) | Out-Null
    Initialize-AuditJson

    $uploader = { param($f, $b, $k) Send-ToS3 -File $f -Bucket $b -Key $k }
    $failed = $false; $exported = 0; $gap = $false; $agRole = "UNKNOWN"; $lastExportOk = $false
    $conn = $null
    $now = (Get-Date).ToUniversalTime()

    # ---- 1. export (needs SQL Server); failures here must not block uploading the backlog
    try {
        $conn = New-Object System.Data.SqlClient.SqlConnection(
            "Server=$SqlInstance;Database=master;Integrated Security=SSPI;Application Name=AuditExportToS3;Connect Timeout=15")
        $conn.Open()
        Initialize-BookmarkTable $conn $BookmarkDb
        $bmConn = $conn; $bmDb = $BookmarkDb; $bmAudit = $AuditName
        $commit = { param($f, $o, $r) Set-Bookmark $bmConn $bmDb $bmAudit $f $o $r }.GetNewClosure()
        Restore-Outbox -Staging $StagingDir -CommitBookmark $commit
        $agRole = Get-AgRole $conn

        if ($AuditPath) { $folder = $AuditPath; $status = "UNKNOWN" }
        else {
            $c = New-Cmd $conn @"
SELECT f.log_file_path, s.status_desc
FROM sys.server_audits a
JOIN sys.server_file_audits f ON f.audit_id = a.audit_id
LEFT JOIN sys.dm_server_audit_status s ON s.audit_id = a.audit_id
WHERE a.name = @n
"@
            [void]$c.Parameters.AddWithValue("@n", $AuditName)
            $r = $c.ExecuteReader()
            if (-not $r.Read()) { $r.Close(); throw "Audit '$AuditName' not found or not a FILE audit" }
            $folder = [string]$r["log_file_path"]; $status = [string]$r["status_desc"]
            $r.Close()
        }
        if ($status -notin @("STARTED", "UNKNOWN")) { Write-Log "audit $AuditName status = $status" "WARNING" }

        $bm   = Get-Bookmark $conn $BookmarkDb $AuditName
        $plan = Get-ReadPlan -Folder $folder -AuditName $AuditName -Bookmark $bm -InitialFiles $InitialFiles
        if ($plan.Message) { Write-Log $plan.Message "WARNING" }
        if ($plan.Mode -eq "Gap") { $gap = $true }

        $queries = @()
        if ($plan.Mode -eq "Resume") {
            $pattern = Join-Path $folder ("{0}_*.sqlaudit" -f $AuditName)
            $queries += ,@("SELECT TOP (@max) $($script:Cols) FROM sys.fn_get_audit_file(@p, @f, @o) f $($script:ActJoin)
                            WHERE NOT (f.file_name = @f AND f.audit_file_offset = @o)
                            ORDER BY f.file_name, f.audit_file_offset",
                           @{ "@p" = $pattern; "@f" = $bm.File; "@o" = $bm.Offset })
        } else {
            foreach ($fi in $plan.Files) {
                $queries += ,@("SELECT TOP (@max) $($script:Cols) FROM sys.fn_get_audit_file(@p, DEFAULT, DEFAULT) f $($script:ActJoin)
                                ORDER BY f.file_name, f.audit_file_offset", @{ "@p" = $fi.FullName })
            }
        }

        if ($queries.Count -gt 0) {
            $stamp = New-Stamp (Get-Date).ToUniversalTime()
            $name  = "{0}_{1}_{2}.jsonl.gz" -f $hostName, $instTag, $stamp
            $final = Join-Path (Get-PendingDir $StagingDir) $name
            $tmp   = "$final.tmp"
            $extra = '"server":{0},"instance":{1},"ag_role":{2}' -f ([AuditJson]::Quote($hostName)), ([AuditJson]::Quote($SqlInstance)), ([AuditJson]::Quote($agRole))
            $pos = [pscustomobject]@{ File = $null; Offset = [int64]0 }
            $rows = 0
            # one gzip file; each query appends to it, bounded by MaxRows overall
            $writer = Open-AuditWriter $tmp
            try {
                foreach ($q in $queries) {
                    if ($rows -ge $MaxRows) { break }
                    $cmd = New-Cmd $conn $q[0]
                    [void]$cmd.Parameters.AddWithValue("@max", [int]($MaxRows - $rows))
                    foreach ($k in $q[1].Keys) { [void]$cmd.Parameters.AddWithValue($k, $q[1][$k]) }
                    $rd = $cmd.ExecuteReader()
                    try { $rows += Write-AuditRows -Writer $writer -Reader $rd -ExtraJson $extra -Limit ($MaxRows - $rows) -Position $pos }
                    finally { $rd.Close() }
                }
            } finally { Close-AuditWriter $writer }

            if ($rows -eq 0) { Remove-Item -LiteralPath $tmp -Force }
            else {
                Complete-Export -TmpPath $tmp -FinalPath $final -EndFile $pos.File -EndOffset $pos.Offset -Rows $rows -CommitBookmark $commit
                $exported = $rows
                Write-Log "exported $rows events"
            }
        }
        $lastExportOk = $true
    }
    catch {
        Write-Log ("ERROR (export): " + $_.Exception.Message) "ERROR"
        $failed = $true
    }
    finally { if ($conn) { $conn.Close() } }

    # ---- 2. batch + upload (independent of SQL Server)
    try {
        $null = New-Batch -Staging $StagingDir -HostName $hostName -InstTag $instTag -BatchBytes $BatchBytes -BatchMaxAgeSec $BatchMaxAgeSec -NowUtc (Get-Date).ToUniversalTime()
        $res = Send-Batches -Staging $StagingDir -Bucket $Bucket -Prefix $Prefix -HostName $hostName -Uploader $uploader
        if (-not $res.Ok) { $failed = $true }
    } catch {
        Write-Log ("ERROR (upload): " + $_.Exception.Message) "ERROR"
        $failed = $true
    }

    # ---- 3. heartbeat
    $stats = Get-OutboxStats $StagingDir
    $lastOkFile = Join-Path $StagingDir ".last_success"
    if (-not $failed) { [IO.File]::WriteAllText($lastOkFile, [string][int64](([datetimeoffset]$now).ToUnixTimeSeconds())) }
    $lastOk = 0; if (Test-Path -LiteralPath $lastOkFile) { $lastOk = [int64](Get-Content -LiteralPath $lastOkFile -Raw) }
    try {
        Send-Heartbeat -Bucket $HeartbeatBucket -HostName $hostName -Uploader $uploader -Data @{
            host = $hostName; instance = $SqlInstance; version = $script:Version; ag_role = $agRole
            ts = [int64](([datetimeoffset]$now).ToUnixTimeSeconds()); last_success = $lastOk
            exported_rows = $exported; pending_files = $stats.PendingFiles; batches_waiting = $stats.Batches
            outbox_bytes = $stats.Bytes; gap = [bool]$gap; failed = [bool]$failed; warnings = $script:Warnings
        }
    } catch { Write-Log ("heartbeat error: " + $_.Exception.Message) "WARNING" }

    Write-Log ("done failed={0} exported={1} pending_files={2} batches_waiting={3} gap={4}" -f $failed, $exported, $stats.PendingFiles, $stats.Batches, $gap)
    if ($failed) { return 1 } else { return 0 }
}

# Dot-sourcing (tests) loads the functions only; running the file executes the export.
if ($MyInvocation.InvocationName -ne '.') {
    Import-ExporterConfig -Path $ConfigFile -Bound $PSBoundParameters
    $script:LogFile = $LogFile
    exit (Invoke-Main)
}
