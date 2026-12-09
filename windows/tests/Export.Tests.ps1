#Requires -Modules Pester
# Pester tests for Export-SqlAuditToS3.ps1 (dot-sourced: only the functions are loaded).
# SQL Server and AWS are never touched: readers are DataTableReaders and uploads are scriptblocks.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'Export-SqlAuditToS3.ps1')
    Initialize-AuditJson

    function script:New-AuditTable {
        $t = New-Object System.Data.DataTable
        [void]$t.Columns.Add('event_time', [datetime])
        [void]$t.Columns.Add('action_id', [string])
        [void]$t.Columns.Add('succeeded', [bool])
        [void]$t.Columns.Add('statement', [string])
        [void]$t.Columns.Add('sid', [byte[]])
        [void]$t.Columns.Add('file_name', [string])
        [void]$t.Columns.Add('audit_file_offset', [int64])
        return , $t
    }
    function script:Add-AuditRow($Table, $Statement, [int64]$Offset, [string]$File = 'f1.sqlaudit') {
        $r = $Table.NewRow()
        $r['event_time'] = [datetime]::new(2026, 12, 9, 10, 11, 12, [DateTimeKind]::Utc)
        $r['action_id'] = 'LGIS'; $r['succeeded'] = $true
        if ($null -eq $Statement) { $r['statement'] = [DBNull]::Value } else { $r['statement'] = $Statement }
        $r['sid'] = [byte[]](1, 171, 255)
        $r['file_name'] = $File; $r['audit_file_offset'] = $Offset
        $Table.Rows.Add($r)
    }
    function script:Read-Gz([string]$Path) {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $gz = New-Object IO.Compression.GZipStream($fs, [IO.Compression.CompressionMode]::Decompress)
            $sr = New-Object IO.StreamReader($gz, [Text.Encoding]::UTF8)
            try { return $sr.ReadToEnd() } finally { $sr.Close() }
        } finally { $fs.Close() }
    }
    function script:Write-Gz([string]$Path, [string]$Text) {
        $fs = [IO.File]::Create($Path)
        $gz = New-Object IO.Compression.GZipStream($fs, [IO.Compression.CompressionLevel]::Optimal)
        $sw = New-Object IO.StreamWriter($gz, (New-Object Text.UTF8Encoding($false)))
        $sw.Write($Text); $sw.Close(); $gz.Close(); $fs.Close()
    }
    function script:New-Staging {
        $d = Join-Path ([IO.Path]::GetTempPath()) ("audtest_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Force -Path (Join-Path $d 'pending'), (Join-Path $d 'batches') | Out-Null
        return $d
    }
}

Describe "JSON serializer" {
    It "produces valid JSON for every supported type" {
        $t = New-AuditTable
        Add-AuditRow $t 'SELECT 1' 100
        $rd = $t.CreateDataReader(); [void]$rd.Read()
        $sw = New-Object IO.StringWriter
        [AuditJson]::WriteRecord($rd, $sw, '"server":"S1","ag_role":"PRIMARY"')
        $line = $sw.ToString()
        $line | Should -Match '\n$'
        $o = $line | ConvertFrom-Json
        $o.server | Should -Be 'S1'
        $o.ag_role | Should -Be 'PRIMARY'
        $o.succeeded | Should -BeTrue
        $o.audit_file_offset | Should -Be 100
        $o.sid | Should -Be '0x01ABFF'
        $o.event_time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') | Should -Be '2026-12-09T10:11:12'
        $line | Should -Match '"event_time":"2026-12-09T10:11:12\.0000000Z"'
        $o.statement | Should -Be 'SELECT 1'
    }
    It "escapes quotes, backslashes, control characters and newlines" {
        $stmt = "SELECT `"a\b`"`r`n`tFROM x" + [char]1 + [char]31
        $t = New-AuditTable; Add-AuditRow $t $stmt 1
        $rd = $t.CreateDataReader(); [void]$rd.Read()
        $sw = New-Object IO.StringWriter; [AuditJson]::WriteRecord($rd, $sw, '"x":1')
        ($sw.ToString().TrimEnd("`n") -split "`n").Count | Should -Be 1       # one record per line
        ($sw.ToString() | ConvertFrom-Json).statement | Should -Be $stmt
    }
    It "keeps unicode and replaces lone surrogates" {
        $t = New-AuditTable; Add-AuditRow $t ("caf" + [char]0xE9 + " " + [char]::ConvertFromUtf32(0x1F600) + " bad" + [char]0xD800 + "x") 1
        $rd = $t.CreateDataReader(); [void]$rd.Read()
        $sw = New-Object IO.StringWriter; [AuditJson]::WriteRecord($rd, $sw, '"x":1')
        $o = $sw.ToString() | ConvertFrom-Json
        $o.statement | Should -BeLike ("caf" + [char]0xE9 + " * badx*".Replace('badx', 'bad' + [char]0xFFFD + 'x'))
    }
    It "writes null for DBNull" {
        $t = New-AuditTable; Add-AuditRow $t $null 1
        $rd = $t.CreateDataReader(); [void]$rd.Read()
        $sw = New-Object IO.StringWriter; [AuditJson]::WriteRecord($rd, $sw, '"x":1')
        ($sw.ToString() | ConvertFrom-Json).statement | Should -BeNullOrEmpty
        $sw.ToString() | Should -Match '"statement":null'
    }
}

Describe "Write-AuditRows" {
    It "honours the row limit and reports the last position" {
        $t = New-AuditTable
        1..5 | ForEach-Object { Add-AuditRow $t "s$_" ($_ * 10) }
        $rd = $t.CreateDataReader()
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("w_" + [guid]::NewGuid().ToString("N") + ".gz")
        $w = Open-AuditWriter $tmp
        $pos = [pscustomobject]@{ File = $null; Offset = [int64]0 }
        try { $n = Write-AuditRows -Writer $w -Reader $rd -ExtraJson '"x":1' -Limit 3 -Position $pos } finally { Close-AuditWriter $w }
        $n | Should -Be 3
        $pos.Offset | Should -Be 30
        ((Read-Gz $tmp) -split "`n" | Where-Object { $_ }).Count | Should -Be 3
        Remove-Item $tmp
    }
}

Describe "S3 key naming" {
    It "is derived from the file name only (stable across retries)" {
        $k1 = Get-S3Key -Prefix 'onprem/sqlserver' -HostName 'SQL01' -FileName 'SQL01_TAPDB_20261209_101112123.jsonl.gz'
        $k1 | Should -Be 'onprem/sqlserver/SQL01/2026/12/09/10/SQL01_TAPDB_20261209_101112123.jsonl.gz'
        (Get-S3Key -Prefix 'onprem/sqlserver' -HostName 'SQL01' -FileName 'SQL01_TAPDB_20261209_101112123.jsonl.gz') | Should -Be $k1
    }
    It "supports batch names and legacy names without milliseconds" {
        (Get-S3Key -Prefix 'p' -HostName 'H' -FileName 'H_I_20261209_235959123__20261210_000101456.jsonl.gz') | Should -Be 'p/H/2026/12/09/23/H_I_20261209_235959123__20261210_000101456.jsonl.gz'
        (Get-S3Key -Prefix 'p' -HostName 'H' -FileName 'H_I_20261209_235959.jsonl.gz') | Should -Be 'p/H/2026/12/09/23/H_I_20261209_235959.jsonl.gz'
    }
    It "rejects unexpected names" {
        { Get-S3Key -Prefix 'p' -HostName 'H' -FileName 'weird.gz' } | Should -Throw
    }
}

Describe "Get-ReadPlan" {
    BeforeEach {
        $script:dir = Join-Path ([IO.Path]::GetTempPath()) ("plan_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $script:dir | Out-Null
        foreach ($n in 'TAP_Audit_G_0_100.sqlaudit', 'TAP_Audit_G_0_200.sqlaudit', 'TAP_Audit_G_0_300.sqlaudit', 'Other_G_0_999.sqlaudit') {
            Set-Content -Path (Join-Path $script:dir $n) -Value 'x'
        }
    }
    AfterEach { Remove-Item -Recurse -Force $script:dir }

    It "Initial: only the last N files when there is no bookmark" {
        $p = Get-ReadPlan -Folder $script:dir -AuditName 'TAP_Audit' -Bookmark $null -InitialFiles 2
        $p.Mode | Should -Be 'Initial'
        ($p.Files.Name) | Should -Be @('TAP_Audit_G_0_200.sqlaudit', 'TAP_Audit_G_0_300.sqlaudit')
        $p.Message | Should -Match 'no bookmark'
    }
    It "Resume: bookmarked file exists" {
        $bm = [pscustomobject]@{ File = (Join-Path $script:dir 'TAP_Audit_G_0_200.sqlaudit'); Offset = 5 }
        $p = Get-ReadPlan -Folder $script:dir -AuditName 'TAP_Audit' -Bookmark $bm -InitialFiles 2
        $p.Mode | Should -Be 'Resume'
        $p.Message | Should -BeNullOrEmpty
    }
    It "Gap: bookmarked file is gone -> ALL newer files are read and a GAP is reported" {
        $bm = [pscustomobject]@{ File = (Join-Path $script:dir 'TAP_Audit_G_0_150.sqlaudit'); Offset = 5 }
        $p = Get-ReadPlan -Folder $script:dir -AuditName 'TAP_Audit' -Bookmark $bm -InitialFiles 2
        $p.Mode | Should -Be 'Gap'
        ($p.Files.Name) | Should -Be @('TAP_Audit_G_0_200.sqlaudit', 'TAP_Audit_G_0_300.sqlaudit')
        $p.Message | Should -Match '^GAP'
    }
    It "Empty: no matching audit files" {
        (Get-ReadPlan -Folder $script:dir -AuditName 'Nope' -Bookmark $null -InitialFiles 2).Mode | Should -Be 'Empty'
    }
}

Describe "Complete-Export (crash-safe hand-over)" {
    BeforeEach { $script:st = New-Staging; $script:calls = @() }
    AfterEach { Remove-Item -Recurse -Force $script:st }

    It "moves the file into the outbox, commits the bookmark and removes the meta" {
        $pend = Join-Path $script:st 'pending'
        $tmp = Join-Path $pend 'H_I_20261209_101112123.jsonl.gz.tmp'; Write-Gz $tmp "a`n"
        $final = Join-Path $pend 'H_I_20261209_101112123.jsonl.gz'
        $commit = { param($f, $o, $r) $script:calls += , @($f, $o, $r) }
        Complete-Export -TmpPath $tmp -FinalPath $final -EndFile 'f9.sqlaudit' -EndOffset 4096 -Rows 7 -CommitBookmark $commit
        Test-Path $final | Should -BeTrue
        Test-Path $tmp | Should -BeFalse
        Test-Path "$final.meta" | Should -BeFalse
        $script:calls.Count | Should -Be 1
        $script:calls[0][0] | Should -Be 'f9.sqlaudit'; $script:calls[0][1] | Should -Be 4096; $script:calls[0][2] | Should -Be 7
    }
    It "crash during the bookmark commit keeps data + meta, and recovery applies the bookmark exactly once" {
        $pend = Join-Path $script:st 'pending'
        $tmp = Join-Path $pend 'H_I_20261209_101112123.jsonl.gz.tmp'; Write-Gz $tmp "a`n"
        $final = Join-Path $pend 'H_I_20261209_101112123.jsonl.gz'
        { Complete-Export -TmpPath $tmp -FinalPath $final -EndFile 'f9.sqlaudit' -EndOffset 4096 -Rows 7 -CommitBookmark { throw "SQL down" } } | Should -Throw
        Test-Path $final | Should -BeTrue
        Test-Path "$final.meta" | Should -BeTrue

        $commit = { param($f, $o, $r) $script:calls += , @($f, $o, $r) }
        Restore-Outbox -Staging $script:st -CommitBookmark $commit
        $script:calls.Count | Should -Be 1
        $script:calls[0][1] | Should -Be 4096
        Test-Path "$final.meta" | Should -BeFalse
        Test-Path $final | Should -BeTrue
        Restore-Outbox -Staging $script:st -CommitBookmark $commit        # idempotent
        $script:calls.Count | Should -Be 1
    }
    It "Restore-Outbox discards a never-finalized .tmp (rows are re-read, no duplicates)" {
        $pend = Join-Path $script:st 'pending'
        Write-Gz (Join-Path $pend 'H_I_20261209_101112123.jsonl.gz.tmp') "partial`n"
        Restore-Outbox -Staging $script:st -CommitBookmark { throw "must not be called" }
        @(Get-ChildItem $pend).Count | Should -Be 0
    }
    It "Restore-Outbox drops a meta whose data file never made it into the outbox" {
        $pend = Join-Path $script:st 'pending'
        $base = Join-Path $pend 'H_I_20261209_101112123.jsonl.gz'
        Write-Gz "$base.tmp" "partial`n"; Set-Content "$base.meta" '{"file":"f","offset":1,"rows":1}'
        Restore-Outbox -Staging $script:st -CommitBookmark { throw "must not be called" }
        @(Get-ChildItem $pend).Count | Should -Be 0
    }
    It "migrates legacy files from the staging root into batches" {
        Write-Gz (Join-Path $script:st 'H_I_20261209_101112.jsonl.gz') "old`n"
        Restore-Outbox -Staging $script:st -CommitBookmark { }
        Test-Path (Join-Path $script:st 'batches' 'H_I_20261209_101112.jsonl.gz') | Should -BeTrue
    }
}

Describe "New-Batch" {
    BeforeEach {
        $script:st = New-Staging
        $script:pend = Join-Path $script:st 'pending'
        Write-Gz (Join-Path $script:pend 'H_I_20261209_101000000.jsonl.gz') "r1`nr2`n"
        Write-Gz (Join-Path $script:pend 'H_I_20261209_101100000.jsonl.gz') "r3`n"
        Write-Gz (Join-Path $script:pend 'H_I_20261209_101200000.jsonl.gz') "r4`nr5`n"
    }
    AfterEach { Remove-Item -Recurse -Force $script:st }

    It "waits while small and young" {
        $now = [datetime]::new(2026, 12, 9, 10, 10, 30, [DateTimeKind]::Utc)
        New-Batch -Staging $script:st -HostName 'H' -InstTag 'I' -BatchBytes 1MB -BatchMaxAgeSec 240 -NowUtc $now | Should -BeNullOrEmpty
        @(Get-ChildItem $script:pend -Filter *.jsonl.gz).Count | Should -Be 3
    }
    It "batches when the oldest file is old enough; the batch is one valid gzip with all rows in order" {
        $now = [datetime]::new(2026, 12, 9, 10, 15, 0, [DateTimeKind]::Utc)
        $b = New-Batch -Staging $script:st -HostName 'H' -InstTag 'I' -BatchBytes 1MB -BatchMaxAgeSec 240 -NowUtc $now
        Split-Path -Leaf $b | Should -Be 'H_I_20261209_101000000__20261209_101200000.jsonl.gz'
        (Read-Gz $b) | Should -Be "r1`nr2`nr3`nr4`nr5`n"
        @(Get-ChildItem $script:pend -Filter *.jsonl.gz).Count | Should -Be 0
    }
    It "batches when enough bytes are waiting" {
        $now = [datetime]::new(2026, 12, 9, 10, 10, 1, [DateTimeKind]::Utc)
        $b = New-Batch -Staging $script:st -HostName 'H' -InstTag 'I' -BatchBytes 10 -BatchMaxAgeSec 240 -NowUtc $now
        $b | Should -Not -BeNullOrEmpty
    }
    It "skips files whose bookmark is not committed yet (meta present)" {
        Set-Content (Join-Path $script:pend 'H_I_20261209_101200000.jsonl.gz.meta') '{}'
        $now = [datetime]::new(2026, 12, 9, 10, 15, 0, [DateTimeKind]::Utc)
        $b = New-Batch -Staging $script:st -HostName 'H' -InstTag 'I' -BatchBytes 1MB -BatchMaxAgeSec 240 -NowUtc $now
        Split-Path -Leaf $b | Should -Be 'H_I_20261209_101000000__20261209_101100000.jsonl.gz'
        Test-Path (Join-Path $script:pend 'H_I_20261209_101200000.jsonl.gz') | Should -BeTrue
    }
    It "recovery removes pending files that are already inside a batch (crash before delete)" {
        $batches = Join-Path $script:st 'batches'
        Write-Gz (Join-Path $batches 'H_I_20261209_101000000__20261209_101100000.jsonl.gz') "r1`nr2`nr3`n"
        Restore-Outbox -Staging $script:st -CommitBookmark { }
        (Get-ChildItem $script:pend -Filter *.jsonl.gz).Name | Should -Be @('H_I_20261209_101200000.jsonl.gz')
    }
}

Describe "Send-Batches" {
    BeforeEach {
        $script:st = New-Staging
        $script:b = Join-Path $script:st 'batches'
        Write-Gz (Join-Path $script:b 'H_I_20261209_101000000__20261209_101100000.jsonl.gz') "a`n"
        Write-Gz (Join-Path $script:b 'H_I_20261209_101200000__20261209_101300000.jsonl.gz') "b`n"
        $script:keys = @()
    }
    AfterEach { Remove-Item -Recurse -Force $script:st }

    It "uploads oldest first and deletes after success" {
        $up = { param($f, $bk, $k) $script:keys += $k; $true }
        $r = Send-Batches -Staging $script:st -Bucket 'bkt' -Prefix 'p' -HostName 'H' -Uploader $up
        $r.Uploaded | Should -Be 2; $r.Ok | Should -BeTrue
        $script:keys[0] | Should -BeLike 'p/H/2026/12/09/10/*101000000__*'
        @(Get-ChildItem $script:b).Count | Should -Be 0
    }
    It "keeps the batch on failure, stops there, and retries with the identical key" {
        $up = { param($f, $bk, $k) $script:keys += $k; $false }
        $r = Send-Batches -Staging $script:st -Bucket 'bkt' -Prefix 'p' -HostName 'H' -Uploader $up
        $r.Ok | Should -BeFalse; $r.Uploaded | Should -Be 0
        $script:keys.Count | Should -Be 1                     # stopped at the first failure (ordering)
        @(Get-ChildItem $script:b).Count | Should -Be 2
        $firstKey = $script:keys[0]
        (Get-Item (Join-Path $script:b 'H_I_20261209_101000000__20261209_101100000.jsonl.gz')).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(3)   # file time must not matter
        $script:keys = @()
        $ok = { param($f, $bk, $k) $script:keys += $k; $true }
        Send-Batches -Staging $script:st -Bucket 'bkt' -Prefix 'p' -HostName 'H' -Uploader $ok | Out-Null
        $script:keys[0] | Should -Be $firstKey
    }
}

Describe "Send-Heartbeat" {
    It "uploads heartbeat/<host>.json with the data" {
        $script:got = $null
        $up = { param($f, $bk, $k) $script:got = @{ Bucket = $bk; Key = $k; Body = (Get-Content $f -Raw) }; $true }
        Send-Heartbeat -Bucket 'hb' -HostName 'H1' -Data @{ host = 'H1'; failed = $false; gap = $true } -Uploader $up
        $script:got.Bucket | Should -Be 'hb'
        $script:got.Key | Should -Be 'heartbeat/H1.json'
        ($script:got.Body | ConvertFrom-Json).gap | Should -BeTrue
    }
    It "is disabled with 'none'" {
        $script:called = $false
        Send-Heartbeat -Bucket 'none' -HostName 'H1' -Data @{ a = 1 } -Uploader { $script:called = $true; $true }
        $script:called | Should -BeFalse
    }
}
