# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Watch a Windows database host and collect diagnostic data when a condition
    triggers, the Windows equivalent of Percona Toolkit's pt-stalk.

.DESCRIPTION
    Intermittent problems are gone by the time someone logs in. pt-stalk solves
    that on Linux: it checks a variable every second and, when the value stays
    above a threshold for a few checks, it collects data while the problem is
    happening. pt-winstalk.ps1 does the same on Windows.

    Each -Interval seconds it reads -Variable:

      cpu          total CPU busy %
      runqueue     processor queue length
      diskqueue    current disk queue length (all disks)
      availmb      available memory in MB (triggers when BELOW the threshold)
      tcpconn      established TCP connections to -Port
      pgactive     active PostgreSQL sessions (state = 'active'), through psql
      pgwaiting    PostgreSQL sessions waiting on a lock, through psql
      script       the number printed by -TriggerScript, like pt-stalk --function

    When the condition holds for -Cycles consecutive checks, it collects for
    -RunTime seconds into a timestamped directory under -Dest:

      - pt-winstat.ps1 (vmstat, mpstat, iostat, pidstat, pidstat_d, top)
      - pg_stat_activity and blocking locks every 5 seconds, through psql
      - pt-winnet.ps1 at the start
      - pt-winevents.ps1 for the 30 minutes before the trigger, at the end
      - pt-winperf.ps1 with -CollectPerf, pt-wintcpdump.ps1 with -CollectTcpdump

    Then it sleeps -Sleep seconds and resumes watching, until -Iterations
    collections are done or you press Ctrl+C. -CollectNow skips watching and
    collects once, like pt-stalk --no-stalk.

    The other pt-win*.ps1 scripts must be in the same directory. Collection
    stops when the destination volume drops below -DiskPctFree percent free.
    Collections older than -RetentionDays are deleted from -Dest.

.PARAMETER Dest
    Directory for collections. Default C:\pt-winstalk.

.PARAMETER Variable
    What to watch. Default cpu.

.PARAMETER Threshold
    Trigger value. Default 90.

.PARAMETER Cycles
    Consecutive checks above the threshold needed to trigger. Default 5.

.PARAMETER Interval
    Seconds between checks. Default 1.

.PARAMETER RunTime
    Seconds to collect when triggered. Default 30.

.PARAMETER Sleep
    Seconds to wait after a collection before watching again. Default 300.

.PARAMETER Iterations
    Stop after this many collections. Default 0 (no limit).

.PARAMETER CollectNow
    Collect once immediately, without watching.

.PARAMETER Port
    Port for -Variable tcpconn. Default 5432.

.PARAMETER TriggerScript
    PowerShell script that prints one number, for -Variable script.

.PARAMETER PgHost
    PostgreSQL host for pg variables and pg_stat_activity snapshots. Default localhost.

.PARAMETER PgPort
    PostgreSQL port. Default 5432.

.PARAMETER PgUser
    PostgreSQL user. Default postgres. Set PGPASSWORD or use pgpass.conf.

.PARAMETER PgDatabase
    PostgreSQL database. Default postgres.

.PARAMETER Psql
    Full path to psql.exe. Default: from PATH, then the newest under
    C:\Program Files\PostgreSQL.

.PARAMETER NoPg
    Do not query PostgreSQL during collections.

.PARAMETER CollectPerf
    Also record a CPU trace with pt-winperf.ps1 (Administrator).

.PARAMETER CollectTcpdump
    Also capture packets on -PgPort with pt-wintcpdump.ps1 (Administrator).

.PARAMETER DiskPctFree
    Do not collect when the destination volume has less free space. Default 10.

.PARAMETER RetentionDays
    Delete collections older than this. Default 30. 0 keeps everything.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winstalk.ps1 -Variable cpu -Threshold 90 -Cycles 5

.EXAMPLE
    .\pt-winstalk.ps1 -Variable pgactive -Threshold 50 -Dest D:\stalk -CollectPerf

.EXAMPLE
    .\pt-winstalk.ps1 -CollectNow -Dest C:\temp\pt
#>
[CmdletBinding()]
param(
    [string]$Dest = 'C:\pt-winstalk',
    [ValidateSet('cpu', 'runqueue', 'diskqueue', 'availmb', 'tcpconn', 'pgactive', 'pgwaiting', 'script')]
    [string]$Variable = 'cpu',
    [double]$Threshold = 90,
    [ValidateRange(1, 3600)][int]$Cycles = 5,
    [ValidateRange(1, 3600)][int]$Interval = 1,
    [ValidateRange(5, 3600)][int]$RunTime = 30,
    [ValidateRange(0, 86400)][int]$Sleep = 300,
    [ValidateRange(0, 100000)][int]$Iterations = 0,
    [switch]$CollectNow,
    [int]$Port = 5432,
    [string]$TriggerScript,
    [string]$PgHost = 'localhost',
    [int]$PgPort = 5432,
    [string]$PgUser = 'postgres',
    [string]$PgDatabase = 'postgres',
    [string]$Psql,
    [switch]$NoPg,
    [switch]$CollectPerf,
    [switch]$CollectTcpdump,
    [ValidateRange(0, 99)][int]$DiskPctFree = 10,
    [ValidateRange(0, 3650)][int]$RetentionDays = 30,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winstalk.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winstalk.ps1 requires Windows.'; exit 1
}
if ($Variable -eq 'script' -and -not $TriggerScript) { Write-Error '-Variable script needs -TriggerScript.'; exit 1 }

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:LogFile = Join-Path $Dest 'pt-winstalk.log'
$script:Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Shell = (Get-Process -Id $PID).Path

# Log to the console and to pt-winstalk.log, like pt-stalk's log.
function Log([string]$msg) {
    $line = Fmt '{0:yyyy-MM-dd HH:mm:ss} {1}' (Get-Date) $msg
    Write-Host $line
    [IO.File]::AppendAllText($script:LogFile, $line + "`n", (New-Object Text.UTF8Encoding $false))
}

# ###########################################################################
# psql
# ###########################################################################

function Find-Psql {
    if ($Psql) { return $Psql }
    $c = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cand = @(Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\psql.exe' -ErrorAction SilentlyContinue |
        Sort-Object { [double](($_.FullName -split '\\')[-3] -replace '[^\d.]', '') } -Descending)
    if ($cand.Count -gt 0) { return $cand[0].FullName }
    $null
}
$script:PsqlExe = if ($NoPg) { $null } else { Find-Psql }

function Invoke-PsqlTo([string]$query, [string]$outFile, [switch]$Tuples) {
    $argv = @('-X', '-w', '-h', $PgHost, '-p', [string]$PgPort, '-U', $PgUser, '-d', $PgDatabase, '-P', 'pager=off', '-c', $query)
    if ($Tuples) { $argv = @('-A', '-t') + $argv }
    if ($outFile) { $argv = @('-o', $outFile) + $argv }
    $out = @(& $script:PsqlExe @argv 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Out = $out }
}

# ###########################################################################
# Trigger variables
# ###########################################################################

$script:PrevCpu = $null
function Get-Value {
    switch ($Variable) {
        'cpu' {
            $c = Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop
            $v = $null
            if ($script:PrevCpu) {
                $dt = [double]$c.Timestamp_Sys100NS - [double]$script:PrevCpu.Timestamp_Sys100NS
                if ($dt -gt 0) { $v = 100 - 100 * ([double]$c.PercentIdleTime - [double]$script:PrevCpu.PercentIdleTime) / $dt }
            }
            $script:PrevCpu = $c
            return $v
        }
        'runqueue'  { return [double](Get-CimInstance Win32_PerfRawData_PerfOS_System -ErrorAction Stop).ProcessorQueueLength }
        'diskqueue' { return [double](Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop).CurrentDiskQueueLength }
        'availmb'   { return [double](Get-CimInstance Win32_PerfRawData_PerfOS_Memory -ErrorAction Stop).AvailableBytes / 1MB }
        'tcpconn'   { return [double]@(Get-NetTCPConnection -LocalPort $Port -State Established -ErrorAction SilentlyContinue).Count }
        'pgactive'  {
            $r = Invoke-PsqlTo "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' AND pid <> pg_backend_pid()" $null -Tuples
            if ($r.Ok) { return [double]$r.Out[0] } else { throw ($r.Out -join ' ') }
        }
        'pgwaiting' {
            $r = Invoke-PsqlTo "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'" $null -Tuples
            if ($r.Ok) { return [double]$r.Out[0] } else { throw ($r.Out -join ' ') }
        }
        'script'    { return [double](@(& $TriggerScript) | Select-Object -Last 1) }
    }
}

function Test-Trigger([double]$v) {
    if ($Variable -eq 'availmb') { return $v -lt $Threshold }
    $v -gt $Threshold
}

# ###########################################################################
# Collection
# ###########################################################################

function Quote-Arg([string]$a) { '"' + ($a -replace '"', '\"') + '"' }

# Starts a sibling script in its own process, so tools run in parallel.
function Start-Tool([string]$script, [string[]]$argv, [string]$dir) {
    $path = Join-Path $script:Here $script
    if (-not (Test-Path -LiteralPath $path)) { Log "  $script not found next to pt-winstalk.ps1, skipped"; return $null }
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote-Arg $path)) + @($argv | ForEach-Object { if ($_ -match '\s') { Quote-Arg $_ } else { $_ } })
    $name = [IO.Path]::GetFileNameWithoutExtension($script)
    $p = Start-Process -FilePath $script:Shell -ArgumentList ($all -join ' ') -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $dir "$name.stdout") -RedirectStandardError (Join-Path $dir "$name.stderr")
    # Windows PowerShell 5.1 reports no ExitCode unless the handle is opened while the process runs.
    $null = $p.Handle
    $p
}

function Test-DiskSpace {
    if ($DiskPctFree -le 0) { return $true }
    $root = [IO.Path]::GetPathRoot($Dest)
    try {
        $d = New-Object IO.DriveInfo $root
        $pct = 100.0 * $d.AvailableFreeSpace / $d.TotalSize
        if ($pct -lt $DiskPctFree) { Log (Fmt 'Not collecting: {0} has {1:0.0}% free, below -DiskPctFree {2}' $root $pct $DiskPctFree); return $false }
    } catch { }
    $true
}

function Invoke-Collection([string]$reason) {
    if (-not (Test-DiskSpace)) { return }
    $trigTime = Get-Date
    $dir = Join-Path $Dest (Fmt '{0:yyyy_MM_dd_HH_mm_ss}' $trigTime)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Log "Collecting into $dir ($reason)"
    [IO.File]::WriteAllText((Join-Path $dir 'trigger'), "$reason`n", (New-Object Text.UTF8Encoding $false))

    $procs = @()
    $procs += Start-Tool 'pt-winstat.ps1' @('-Dest', $dir, '-Interval', '1', '-Count', [string]$RunTime) $dir
    $procs += Start-Tool 'pt-winnet.ps1' @('-Dest', (Join-Path $dir 'net'), '-Port', [string]$PgPort) $dir
    if ($CollectPerf)    { $procs += Start-Tool 'pt-winperf.ps1' @('-Dest', (Join-Path $dir 'perf'), '-Mode', 'cpu', '-Duration', [string]$RunTime) $dir }
    if ($CollectTcpdump) { $procs += Start-Tool 'pt-wintcpdump.ps1' @('-Dest', (Join-Path $dir 'tcpdump'), '-Duration', [string]$RunTime, '-Port', [string]$PgPort) $dir }

    # pg_stat_activity and blocking locks every 5 seconds, in this process.
    if ($script:PsqlExe) {
        $act = "SELECT now() AS ts, pid, usename, datname, client_addr, application_name, backend_type, state, wait_event_type, wait_event, " +
               "now() - xact_start AS xact_age, now() - query_start AS query_age, pg_blocking_pids(pid) AS blocked_by, " +
               "left(regexp_replace(query, '\s+', ' ', 'g'), 300) AS query FROM pg_stat_activity WHERE pid <> pg_backend_pid() ORDER BY state, query_start"
        $locks = "SELECT now() AS ts, l.pid, l.locktype, l.mode, l.granted, l.relation::regclass AS relation, l.transactionid, a.state, " +
                 "now() - a.query_start AS waiting FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE NOT l.granted OR l.pid IN " +
                 "(SELECT unnest(pg_blocking_pids(pid)) FROM pg_stat_activity) ORDER BY l.granted, l.pid"
        $end = (Get-Date).AddSeconds($RunTime)
        $n = 0
        while ((Get-Date) -lt $end) {
            $n++
            foreach ($q in @(@{ F = 'pg_stat_activity'; Q = $act }, @{ F = 'pg_locks'; Q = $locks })) {
                $tmp = Join-Path $dir "$($q.F).tmp"
                $r = Invoke-PsqlTo $q.Q $tmp
                $body = if (Test-Path -LiteralPath $tmp) { [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8) } else { ($r.Out -join "`n") + "`n" }
                $body = $body -replace "`r`n", "`n"
                Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
                [IO.File]::AppendAllText((Join-Path $dir $q.F), (Fmt "TS {0:yyyy-MM-dd HH:mm:ss}`n{1}`n" (Get-Date) $body), (New-Object Text.UTF8Encoding $false))
            }
            Start-Sleep -Seconds 5
        }
    } else {
        if (-not $NoPg) { Log '  psql.exe not found: no pg_stat_activity snapshots. Use -Psql.' }
        Start-Sleep -Seconds $RunTime
    }

    foreach ($p in ($procs | Where-Object { $_ })) {
        if (-not $p.WaitForExit(([int]$RunTime + 120) * 1000)) { Log "  $($p.Id) still running after the collection window, leaving it" }
    }
    $ev = Start-Tool 'pt-winevents.ps1' @('-Dest', (Join-Path $dir 'events'), '-Since', (Fmt '{0:yyyy-MM-dd HH:mm:ss}' $trigTime.AddMinutes(-30))) $dir
    if ($ev) { $null = $ev.WaitForExit(600000) }
    Log "Collection done: $dir"
}

# Deletes old collections: only directories named like ours.
function Remove-OldCollections {
    if ($RetentionDays -le 0) { return }
    $limit = (Get-Date).AddDays(-$RetentionDays)
    foreach ($d in @(Get-ChildItem -LiteralPath $Dest -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}_\d{2}_\d{2}_\d{2}_\d{2}_\d{2}$' -and $_.LastWriteTime -lt $limit })) {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
        Log "Removed collection older than $RetentionDays days: $($d.Name)"
    }
}

# ###########################################################################
# Main loop
# ###########################################################################

Log (Fmt 'pt-winstalk.ps1 {0} started. Variable {1}, threshold {2}{3}, cycles {4}, interval {5}s, run time {6}s, sleep {7}s, dest {8}' `
    $ToolVersion $Variable $(if ($Variable -eq 'availmb') { '<' } else { '>' }) $Threshold $Cycles $Interval $RunTime $Sleep $Dest)
if (-not $NoPg -and -not $script:PsqlExe) { Log 'psql.exe not found: PostgreSQL snapshots are disabled. Use -Psql or -NoPg.' }
if ($Variable -like 'pg*' -and -not $script:PsqlExe) { Write-Error "-Variable $Variable needs psql.exe."; exit 1 }

$done = 0
try {
    if ($CollectNow) {
        Invoke-Collection 'collect now (-CollectNow)'
        return
    }
    $hits = 0
    while ($true) {
        Remove-OldCollections
        $v = $null
        try { $v = Get-Value } catch { Log "Check failed: $(($_.Exception.Message -split "`r?`n")[0])" }
        if ($null -ne $v) {
            if (Test-Trigger $v) { $hits++ } else { $hits = 0 }
            if ($hits -gt 0) { Log (Fmt 'Check results: {0}={1:0.##}, matched=yes, cycles_true={2}' $Variable $v $hits) }
            if ($hits -ge $Cycles) {
                Invoke-Collection (Fmt '{0}={1:0.##} {2} {3} for {4} checks' $Variable $v $(if ($Variable -eq 'availmb') { '<' } else { '>' }) $Threshold $Cycles)
                $done++
                $hits = 0
                if ($Iterations -gt 0 -and $done -ge $Iterations) { Log "Done after $done collections (-Iterations)."; break }
                if ($Sleep -gt 0) { Log "Sleeping $Sleep seconds"; Start-Sleep -Seconds $Sleep }
                $script:PrevCpu = $null
                continue
            }
        }
        Start-Sleep -Seconds $Interval
    }
}
finally {
    Log 'pt-winstalk.ps1 stopped.'
}
