# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Summarize PostgreSQL instances on a Windows host, in the spirit of Percona
    Toolkit's pt-pg-summary, plus the Windows settings that affect PostgreSQL.

.DESCRIPTION
    pt-pg-summary collects host information with Linux commands, so it does not
    run on Windows. pt-pg-summary.ps1 finds every PostgreSQL instance on the
    host, from services (pg_ctl runservice), running postgres.exe processes and
    the installer registry keys, so it works with any distribution. For each
    instance it reports:

      Instance     service, account, binaries, PGDATA, port, version, uptime
      Files        copies of postgresql.conf, postgresql.auto.conf, pg_hba.conf,
                   pg_ident.conf (passwords redacted), pg_controldata output and
                   the latest server log files
      Windows      antivirus exclusions, Lock Pages in Memory vs huge_pages,
                   NTFS compression, encryption and indexing on PGDATA,
                   desktop heap vs max_connections, orphaned postgres.exe
                   processes, pgevent.dll registration, service recovery
      SQL          the pt-pg-summary sections: databases, tablespaces, cache hit
                   ratios, wait events, clients, counters diff, replication,
                   slots, archiver, checkpoints, settings

    SQL sections need psql.exe and a connection. The tool never prompts for a
    password: set PGPASSWORD, use pgpass.conf, or pass -AskPassword.

    The tool is read-only. Run it as Administrator to read PGDATA files owned
    by the service account, Defender exclusions and user rights.

.PARAMETER Dest
    Directory for the output. Created if missing.
    Default: .\pt-pg-summary-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER PgHost
    Host to connect to. Default localhost.

.PARAMETER PgPort
    Connect only to the instance on this port. By default each instance is
    reached on the port in its postmaster.pid.

.PARAMETER PgUser
    User to connect as. Default postgres. Superuser or pg_monitor recommended.

.PARAMETER PgDatabase
    Database to connect to. Default postgres.

.PARAMETER AskPassword
    Prompt once for the password, and pass it to psql through PGPASSWORD for
    this run only.

.PARAMETER Psql
    Full path to psql.exe. By default the one next to each instance's binaries,
    then the one in PATH.

.PARAMETER Sleep
    Seconds between the two pg_stat_database samples of the counters diff
    section. Default 10. 0 skips it.

.PARAMETER LogFiles
    How many of the newest server log files to copy. Default 3.

.PARAMETER LogMB
    Maximum MB copied from each log file, from its end. Default 20.

.PARAMETER NoSql
    Do not connect to PostgreSQL. Only host-side information is collected.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-pg-summary.ps1 -Dest C:\temp\pt -AskPassword

.EXAMPLE
    $env:PGPASSWORD = '...'; .\pt-pg-summary.ps1 -Dest C:\temp\pt -PgPort 5433 -PgUser monitor
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [string]$PgHost = 'localhost',
    [int]$PgPort = 0,
    [string]$PgUser = 'postgres',
    [string]$PgDatabase = 'postgres',
    [switch]$AskPassword,
    [string]$Psql,
    [ValidateRange(0, 600)][int]$Sleep = 10,
    [ValidateRange(0, 100)][int]$LogFiles = 3,
    [ValidateRange(1, 10240)][int]$LogMB = 20,
    [switch]$NoSql,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:Out = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-pg-summary.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-pg-summary.ps1 requires Windows.'; exit 1
}

# ###########################################################################
# Helpers
# ###########################################################################

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Say([string]$s) { $script:Out.Add($s) }
function Section([string]$name) { Say ''; Say "##### --- $name --- #####" }
function NameVal([string]$n, $v) { Say (Fmt '{0,24} | {1}' $n $v) }
function Warn([string]$msg) { $script:Warnings.Add($msg) }

function Step([string]$what) { Write-Progress -Activity 'pt-pg-summary' -Status $what }

function Safe([string]$what, [scriptblock]$sb) {
    try { & $sb }
    catch {
        $msg = ($_.Exception.Message -split "`r?`n")[0].Trim()
        Warn "${what}: $msg"
        $null
    }
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

function Cim([string]$class, [string]$filter) {
    $p = @{ ClassName = $class; ErrorAction = 'Stop' }
    if ($filter) { $p.Filter = $filter }
    @(Get-CimInstance @p)
}

function Write-Utf8([string]$path, $lines) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $w = New-Object IO.StreamWriter($path, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    try { foreach ($l in $lines) { $w.WriteLine([string]$l) } } finally { $w.Dispose() }
}

function Human($bytes) {
    if ($null -eq $bytes) { return '?' }
    $b = [double]$bytes
    $units = 'B', 'K', 'M', 'G', 'T', 'P'
    $i = 0
    while ($b -ge 1024 -and $i -lt $units.Count - 1) { $b /= 1024; $i++ }
    if ($i -eq 0) { return Fmt '{0:0}B' $b }
    Fmt '{0:0.0}{1}' $b $units[$i]
}

# PostgreSQL accepts "/" in paths on Windows. Compare paths in one form.
function Norm-Path([string]$p) {
    if (-not $p) { return $null }
    $p = $p.Trim().Trim('"').Replace('/', '\')
    try { $p = [IO.Path]::GetFullPath($p) } catch { }
    $p.TrimEnd('\').ToLowerInvariant()
}

function Under([string]$path, [string]$root) {
    $a = Norm-Path $path; $b = Norm-Path $root
    if (-not $a -or -not $b) { return $false }
    ($a -eq $b) -or $a.StartsWith("$b\")
}

# Passwords can appear in primary_conninfo, ldapbindpasswd and similar.
function Redact([string]$line) {
    $line = $line -replace "(?i)(password\s*=\s*)('[^']*'|`"[^`"]*`"|[^\s'`"]+)", '$1<redacted>'
    $line -replace "(?i)(ldapbindpasswd\s*=\s*)('[^']*'|`"[^`"]*`"|[^\s'`"]+)", '$1<redacted>'
}

# ###########################################################################
# Instance discovery
# ###########################################################################

function Get-Arg([string]$cmd, [string]$flag) {
    if (-not $cmd) { return $null }
    $m = [regex]::Match($cmd, "(?:^|\s)`"?$flag`"?\s*(?:`"([^`"]+)`"|(\S+))")
    if (-not $m.Success) { return $null }
    if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
}

function Get-Exe([string]$cmd) {
    if (-not $cmd) { return $null }
    $m = [regex]::Match($cmd, '^\s*(?:"([^"]+)"|(\S+))')
    if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
}

function Get-Instances {
    $byData = [ordered]@{}
    function Add-Inst([string]$data) {
        $k = Norm-Path $data
        if (-not $k) { return $null }
        if (-not $byData.Contains($k)) {
            $byData[$k] = [ordered]@{ Data = ($data.Trim('"').Replace('/', '\')); Key = $k; Service = $null; Bin = $null
                Postmaster = $null; Source = @(); Registry = $null }
        }
        $byData[$k]
    }

    $svcs = Safe 'Win32_Service' { Cim Win32_Service }
    foreach ($s in @($svcs)) {
        $pn = [string]$s.PathName
        if ($pn -notmatch '(?i)pg_ctl(\.exe)?"?\s+runservice' -and $pn -notmatch '(?i)\\postgres\.exe') { continue }
        $data = Get-Arg $pn '-D'
        if (-not $data) { continue }
        $i = Add-Inst $data
        $i.Service = $s
        $i.Bin = Split-Path -Parent ((Get-Exe $pn).Replace('/', '\'))
        $i.Source += 'service'
    }

    $script:PgProcs = @(Safe 'Win32_Process' { Cim Win32_Process "Name='postgres.exe'" })
    foreach ($p in $script:PgProcs) {
        if ([string]$p.CommandLine -match '--fork') { continue }
        $data = Get-Arg ([string]$p.CommandLine) '-D'
        if (-not $data) { continue }
        $i = Add-Inst $data
        $i.Postmaster = $p
        if (-not $i.Bin -and $p.ExecutablePath) { $i.Bin = Split-Path -Parent $p.ExecutablePath }
        $i.Source += 'process'
    }

    foreach ($root in 'HKLM:\SOFTWARE\PostgreSQL\Installations', 'HKLM:\SOFTWARE\WOW6432Node\PostgreSQL\Installations') {
        if (-not (Test-Path $root)) { continue }
        foreach ($k in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p.'Data Directory') { continue }
            $i = Add-Inst $p.'Data Directory'
            $i.Registry = $p
            if (-not $i.Bin -and $p.'Base Directory') { $i.Bin = Join-Path $p.'Base Directory' 'bin' }
            $i.Source += 'registry'
        }
    }
    @($byData.Values)
}

# postmaster.pid: pid, data dir, start time (epoch), port, socket dir,
# listen address, shared memory key, status.
function Read-PostmasterPid([string]$data) {
    $f = Join-Path $data 'postmaster.pid'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    $l = @(Get-Content -LiteralPath $f -ErrorAction Stop)
    [pscustomobject]@{
        Pid    = if ($l.Count -gt 0) { [int]$l[0] } else { $null }
        Start  = if ($l.Count -gt 2 -and $l[2] -match '^\d+$') { [DateTimeOffset]::FromUnixTimeSeconds([int64]$l[2]).LocalDateTime } else { $null }
        Port   = if ($l.Count -gt 3 -and $l[3] -match '^\d+$') { [int]$l[3] } else { $null }
        Listen = if ($l.Count -gt 5) { $l[5] } else { $null }
        Status = if ($l.Count -gt 7) { $l[7].Trim() } else { $null }
    }
}

# Simple postgresql.conf reader for the settings needed before connecting.
# The last occurrence wins, and postgresql.auto.conf overrides the file.
function Read-Conf([string]$data) {
    $h = @{}
    foreach ($f in 'postgresql.conf', 'postgresql.auto.conf') {
        $p = Join-Path $data $f
        if (-not (Test-Path -LiteralPath $p)) { continue }
        foreach ($line in @(Get-Content -LiteralPath $p -ErrorAction SilentlyContinue)) {
            $m = [regex]::Match($line, "^\s*([A-Za-z_.]+)\s*=?\s*('(?:[^']|'')*'|[^#\s]+)")
            if ($m.Success) { $h[$m.Groups[1].Value.ToLowerInvariant()] = $m.Groups[2].Value.Trim("'").Replace("''", "'") }
        }
    }
    $h
}

# ###########################################################################
# psql
# ###########################################################################

function Find-Psql($inst) {
    if ($Psql) { return $Psql }
    if ($inst.Bin) {
        $p = Join-Path $inst.Bin 'psql.exe'
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $c = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $c = Get-Command psql -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $null
}

# Runs one query. Output goes to a file, so it is read as UTF-8 regardless of
# the console code page. Returns @{ Ok; Lines; Error }.
function Invoke-Psql([string]$query, [switch]$Tuples, [switch]$Expanded) {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        $argv = @('-X', '-w', '-h', $script:Conn.Host, '-p', [string]$script:Conn.Port, '-U', $PgUser, '-d', $PgDatabase,
                  '-v', 'ON_ERROR_STOP=1', '-P', 'pager=off', '-o', $tmp, '-c', $query)
        if ($Tuples) { $argv = @('-A', '-t', '-F', "`t") + $argv }
        if ($Expanded) { $argv = @('-x') + $argv }
        $err = @(& $script:Conn.Psql @argv 2>&1 | ForEach-Object { "$_" })
        $ok = ($LASTEXITCODE -eq 0)
        $lines = @()
        if (Test-Path -LiteralPath $tmp) { $lines = @([IO.File]::ReadAllLines($tmp, [Text.Encoding]::UTF8)) }
        [pscustomobject]@{ Ok = $ok; Lines = $lines; Error = (($err | Where-Object { $_ }) -join ' ') }
    } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

function Sql-Value([string]$query) {
    $r = Invoke-Psql $query -Tuples
    if ($r.Ok -and $r.Lines.Count -gt 0) { return $r.Lines[0] }
    $null
}

function Sql-Section([string]$name, [string]$query, [switch]$Expanded) {
    Section $name
    $r = Invoke-Psql $query -Expanded:$Expanded
    if (-not $r.Ok) { Say "  ERROR: $($r.Error)"; Warn "${name}: $($r.Error)"; return }
    foreach ($l in $r.Lines) { Say $l }
}

# ###########################################################################
# Windows checks
# ###########################################################################

$script:LockPages = $null
function Get-LockPagesSids {
    # The leading comma keeps an empty array an array: PowerShell turns a
    # returned empty array into $null, which would read as "unknown".
    if ($null -ne $script:LockPages) { return ,$script:LockPages }
    if (-not $script:IsAdmin) { return $null }
    $tmp = [IO.Path]::GetTempFileName()
    try {
        $null = & secedit.exe /export /cfg $tmp /areas USER_RIGHTS /quiet 2>&1
        if ($LASTEXITCODE -ne 0) { Warn "secedit /export exit code $LASTEXITCODE"; return $null }
        # No SeLockMemoryPrivilege line means no account has the privilege.
        $script:LockPages = @()
        $line = @(Get-Content -LiteralPath $tmp -Encoding Unicode | Where-Object { $_ -match '^SeLockMemoryPrivilege\s*=' })[0]
        if ($line) { $script:LockPages = @(($line -split '=', 2)[1].Split(',') | ForEach-Object { $_.Trim().TrimStart('*') } | Where-Object { $_ }) }
    } catch { Warn "secedit: $($_.Exception.Message)" }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
    ,$script:LockPages
}

function Get-AccountSid([string]$account) {
    switch -Regex ($account) {
        '^(LocalSystem|NT AUTHORITY\\SYSTEM)$'        { return 'S-1-5-18' }
        '^NT AUTHORITY\\Local ?Service$'              { return 'S-1-5-19' }
        '^NT AUTHORITY\\Network ?Service$'            { return 'S-1-5-20' }
    }
    $name = $account -replace '^\.\\', "$env:COMPUTERNAME\"
    try { (New-Object Security.Principal.NTAccount $name).Translate([Security.Principal.SecurityIdentifier]).Value } catch { $null }
}

$script:MpPref = $null
function Get-Exclusions {
    if ($null -eq $script:MpPref) {
        $script:MpPref = Safe 'Get-MpPreference' { Get-MpPreference -ErrorAction Stop }
        if (-not $script:MpPref) { $script:MpPref = $false }
    }
    if (-not $script:MpPref) { return $null }
    $paths = @($script:MpPref.ExclusionPath | Where-Object { $_ })
    if ($paths.Count -gt 0 -and $paths[0] -match '^N/A') { return $null }
    [pscustomobject]@{
        Paths     = @($paths | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) })
        Processes = @($script:MpPref.ExclusionProcess | Where-Object { $_ })
    }
}

function Get-VolumeFor([string]$path) {
    $script:Vols = if ($script:Vols) { $script:Vols } else { @(Safe 'Win32_Volume' { Cim Win32_Volume }) }
    $best = $null
    foreach ($v in $script:Vols) {
        if (-not $v.Name) { continue }
        if (Under $path $v.Name) {
            if (-not $best -or ([string]$v.Name).Length -gt ([string]$best.Name).Length) { $best = $v }
        }
    }
    $best
}

function Get-DesktopHeap {
    try {
        $w = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\SubSystems' -ErrorAction Stop).Windows
        $m = [regex]::Match([string]$w, 'SharedSection=([\d,]+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    $null
}

# ###########################################################################
# Per-instance report
# ###########################################################################

function Copy-Redacted([string]$src, [string]$dst) {
    $lines = @(Get-Content -LiteralPath $src -ErrorAction Stop | ForEach-Object { Redact $_ })
    Write-Utf8 $dst $lines
}

function Copy-Tail([string]$src, [string]$dst, [int64]$maxBytes) {
    $fs = New-Object IO.FileStream($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    try {
        $len = $fs.Length
        $startAt = [math]::Max([int64]0, $len - $maxBytes)
        $null = $fs.Seek($startAt, [IO.SeekOrigin]::Begin)
        $dir = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $out = [IO.File]::Create($dst)
        try { $fs.CopyTo($out) } finally { $out.Dispose() }
        $startAt -gt 0
    } finally { $fs.Dispose() }
}

function Report-Instance($inst, [int]$n) {
    $data = $inst.Data
    $id = if ($inst.Service) { $inst.Service.Name } else { 'pgdata' + $n }
    $idir = Join-Path $script:DestPath ($id -replace '[\\/:*?"<>|\s]', '_')
    New-Item -ItemType Directory -Path $idir -Force | Out-Null

    Say ''
    Say (Fmt '###################### Instance {0}: {1} ######################' $n $id)
    Step "$id`: files"
    $pid_ = Safe "${id} postmaster.pid" { Read-PostmasterPid $data }
    $conf = Safe "${id} postgresql.conf" { Read-Conf $data }
    if (-not $conf) { $conf = @{} }
    $pgver = Safe "${id} PG_VERSION" { (Get-Content -LiteralPath (Join-Path $data 'PG_VERSION') -ErrorAction Stop | Select-Object -First 1).Trim() }

    Section 'Instance'
    NameVal 'Data directory' $data
    NameVal 'Found by' (($inst.Source | Select-Object -Unique) -join ', ')
    NameVal 'PG_VERSION' $(if ($pgver) { $pgver } else { '? (cannot read PGDATA, run as Administrator)' })
    NameVal 'Binaries' $(if ($inst.Bin) { $inst.Bin } else { '?' })
    if ($inst.Bin) {
        $exe = Join-Path $inst.Bin 'postgres.exe'
        $fv = Safe "${id} postgres.exe version" { (Get-Item -LiteralPath $exe -ErrorAction Stop).VersionInfo }
        if ($fv) { NameVal 'postgres.exe' (Fmt '{0} ({1})' $fv.ProductVersion $fv.CompanyName) }
    }
    if ($inst.Service) {
        $s = $inst.Service
        NameVal 'Service' (Fmt '{0} ({1})' $s.Name $s.DisplayName)
        NameVal 'Service state' (Fmt '{0}, start mode {1}' $s.State $s.StartMode)
        NameVal 'Service account' $s.StartName
        $qf = Safe "${id} sc qfailure" { ,@(& sc.exe qfailure $s.Name 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ -match '(RESTART|RUN PROCESS|REBOOT)\s+--\s+Delay' } | ForEach-Object { $_ -replace '^FAILURE_ACTIONS\s*:\s*', '' }) }
        if ($null -eq $qf) { NameVal 'Recovery on failure' 'unknown (sc.exe qfailure failed)' }
        elseif ($qf.Count -gt 0) { NameVal 'Recovery on failure' ($qf -join '; ') }
        else { NameVal 'Recovery on failure' 'none configured (the service stays down after a crash)' }
    } else {
        NameVal 'Service' 'none (started manually or by another tool)'
    }
    if ($pid_) {
        NameVal 'postmaster.pid' (Fmt 'pid {0}, port {1}, listen {2}, status {3}' $pid_.Pid $pid_.Port $pid_.Listen $pid_.Status)
        if ($pid_.Start) { NameVal 'Started' (Fmt '{0:yyyy-MM-dd HH:mm:ss}' $pid_.Start) }
        $alive = $script:PgProcs | Where-Object { [int]$_.ProcessId -eq $pid_.Pid }
        if (-not $alive) { NameVal 'Running' 'NO: postmaster.pid exists but its PID is not a postgres.exe process (stale file after a crash?)' }
    } else {
        NameVal 'postmaster.pid' 'absent (instance stopped) or not readable'
    }

    # Processes of this instance
    if ($inst.Postmaster) {
        $pm = [int]$inst.Postmaster.ProcessId
        $kids = @($script:PgProcs | Where-Object { [int]$_.ParentProcessId -eq $pm })
        $ws = ($kids + @($inst.Postmaster) | Measure-Object -Property WorkingSetSize -Sum).Sum
        NameVal 'Processes' (Fmt '{0} (postmaster {1} + {2} children), working sets {3}' ($kids.Count + 1) $pm $kids.Count (Human $ws))
    }

    # Files
    Section 'Configuration files'
    foreach ($f in 'postgresql.conf', 'postgresql.auto.conf', 'pg_hba.conf', 'pg_ident.conf') {
        $p = Join-Path $data $f
        $target = $p
        if ($f -eq 'pg_hba.conf' -and $conf['hba_file']) { $target = $conf['hba_file'] }
        if ($f -eq 'pg_ident.conf' -and $conf['ident_file']) { $target = $conf['ident_file'] }
        if (-not (Test-Path -LiteralPath $target)) { Say "  $f`: not found at $target"; continue }
        $ok = Safe "${id} copy $f" { Copy-Redacted $target (Join-Path $idir $f); $true }
        if ($ok) { Say "  $f`: copied from $target" }
    }
    if ($inst.Bin) {
        $cd = Join-Path $inst.Bin 'pg_controldata.exe'
        if (Test-Path -LiteralPath $cd) {
            $out = Safe "${id} pg_controldata" { @(& $cd -D $data 2>&1 | ForEach-Object { "$_" }) }
            if ($out) {
                Write-Utf8 (Join-Path $idir 'pg_controldata.txt') $out
                Say '  pg_controldata: saved'
                foreach ($l in $out) { if ($l -match '^(Database cluster state|Latest checkpoint location|Time of latest checkpoint|Database block size|WAL block size|Bytes per WAL segment|Data page checksum version|Latest checkpoint.s NextXID)') { Say "    $l" } }
            }
        }
    }

    # Logs
    Section 'Server logs'
    $logDest = if ($conf['log_destination']) { $conf['log_destination'] } else { 'stderr' }
    $collector = if ($conf['logging_collector']) { $conf['logging_collector'] } else { 'off' }
    $logDir = if ($conf['log_directory']) { $conf['log_directory'] } elseif ($pgver -and [int]($pgver -replace '\..*$', '') -lt 10) { 'pg_log' } else { 'log' }
    if (-not [IO.Path]::IsPathRooted($logDir)) { $logDir = Join-Path $data $logDir }
    Say "  log_destination = $logDest, logging_collector = $collector, log_directory = $logDir"
    if ($logDest -match 'eventlog') { Say '  Messages also go to the Windows Event Log: run pt-winevents.ps1 to export them.' }
    if ($collector -notmatch '^(on|true|yes|1)$' -and $logDest -notmatch 'eventlog') {
        Say '  logging_collector is off: stderr goes wherever the service sends it, often nowhere. Server messages may be lost.'
    }
    if ($LogFiles -gt 0 -and (Test-Path -LiteralPath $logDir)) {
        $files = @(Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First $LogFiles)
        foreach ($f in $files) {
            $cut = Safe "${id} copy log $($f.Name)" { Copy-Tail $f.FullName (Join-Path $idir "log\$($f.Name)") ([int64]$LogMB * 1MB) }
            if ($null -ne $cut) { Say (Fmt '  {0} ({1}, {2:yyyy-MM-dd HH:mm}){3}' $f.Name (Human $f.Length) $f.LastWriteTime $(if ($cut) { ", last $LogMB MB copied" } else { '' })) }
        }
        if ($files.Count -eq 0) { Say '  no log files found' }
    }

    # WAL
    $wal = Join-Path $data 'pg_wal'
    if (-not (Test-Path -LiteralPath $wal)) { $wal = Join-Path $data 'pg_xlog' }
    if (Test-Path -LiteralPath $wal) {
        Section 'WAL directory'
        $segs = @(Get-ChildItem -LiteralPath $wal -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^[0-9A-F]{24}$' })
        $sz = ($segs | Measure-Object -Property Length -Sum).Sum
        Say (Fmt '  {0}: {1} segments, {2}' $wal $segs.Count (Human $sz))
        $ready = @(Get-ChildItem -LiteralPath (Join-Path $wal 'archive_status') -Filter '*.ready' -ErrorAction SilentlyContinue).Count
        if ($ready -gt 0) { Say "  $ready segments waiting to be archived (.ready files): archive_command is failing or slow." }
    }

    # Connect first: the Windows checks need the tablespace locations.
    $connected = $false
    if (-not $NoSql) { $connected = Connect-Instance $inst $id $pid_ $conf }

    # Windows checks
    Step "$id`: Windows checks"
    Section 'Windows settings for this instance'
    $vol = Get-VolumeFor $data
    if ($vol) {
        NameVal 'PGDATA volume' (Fmt '{0} {1}, cluster {2}, {3} free of {4}' $vol.Name $vol.FileSystem $vol.BlockSize (Human $vol.FreeSpace) (Human $vol.Capacity))
        if ($vol.IndexingEnabled) { NameVal 'Volume indexing' 'enabled (Windows Search may read data files)' }
    }
    $item = Safe "${id} PGDATA attributes" { Get-Item -LiteralPath $data -Force -ErrorAction Stop }
    if ($item) {
        $attr = $item.Attributes
        $flags = @()
        if ($attr -band [IO.FileAttributes]::Compressed) { $flags += 'COMPRESSED (NTFS compression slows writes and fragments files)' }
        if ($attr -band [IO.FileAttributes]::Encrypted) { $flags += 'ENCRYPTED (EFS)' }
        if (-not ($attr -band [IO.FileAttributes]::NotContentIndexed)) { $flags += 'content indexing allowed' }
        NameVal 'PGDATA attributes' $(if ($flags) { $flags -join ', ' } else { 'not compressed, not encrypted, not indexed' })
    }

    $ex = Get-Exclusions
    $paths = @($data)
    if ($inst.Bin) { $paths += $inst.Bin }
    if (Test-Path -LiteralPath $logDir) { $paths += $logDir }
    $paths += @($script:Tablespaces[$inst.Key])
    if ($null -eq $ex) {
        NameVal 'Defender exclusions' 'unknown (run as Administrator, or Defender is not in use)'
    } else {
        foreach ($p in ($paths | Where-Object { $_ } | Select-Object -Unique)) {
            $hit = @($ex.Paths | Where-Object { Under $p $_ })[0]
            NameVal 'Defender exclusion' $(if ($hit) { "$p -> excluded by $hit" } else { "$p -> NOT EXCLUDED" })
        }
        $pe = @($ex.Processes | Where-Object { $_ -match 'postgres(\.exe)?$' })
        NameVal 'Defender process excl.' $(if ($pe) { $pe -join ', ' } else { 'postgres.exe not excluded' })
    }

    if ($inst.Service) {
        $sid = Get-AccountSid $inst.Service.StartName
        $lp = Get-LockPagesSids
        $hp = if ($conf['huge_pages']) { $conf['huge_pages'] } else { 'try (default)' }
        if ($null -eq $lp) {
            NameVal 'Lock Pages in Memory' "unknown (run as Administrator). huge_pages = $hp"
        } else {
            $has = $sid -and ($lp -contains $sid)
            $msg = if ($has) { "granted to $($inst.Service.StartName)" } else { "NOT granted to $($inst.Service.StartName) ($sid)" }
            if (-not $has -and $hp -match '^on') { $msg += ': huge_pages = on will prevent startup' }
            elseif (-not $has) { $msg += ": huge_pages = $hp falls back to normal pages" }
            NameVal 'Lock Pages in Memory' $msg
        }
    }

    $mc = $conf['max_connections']
    $heap = Get-DesktopHeap
    if ($heap) { NameVal 'Desktop heap' (Fmt 'SharedSection={0}, max_connections = {1}' $heap $(if ($mc) { $mc } else { '100 (default)' })) }

    $src = if ($conf['event_source']) { $conf['event_source'] } else { 'PostgreSQL' }
    $ev = $null
    try { $ev = (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\$src" -ErrorAction Stop).EventMessageFile } catch { }
    NameVal 'Event Log source' $(if ($ev) { "$src registered ($ev)" } else { "$src not registered: Event Log entries show no message text (register pgevent.dll)" })

    $ld = $null
    try { $ld = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps\postgres.exe' -ErrorAction Stop } catch { }
    NameVal 'Crash dumps (WER)' $(if ($ld) { Fmt 'LocalDumps configured for postgres.exe: DumpFolder {0}, DumpType {1}' $ld.DumpFolder $ld.DumpType } else { 'LocalDumps not configured for postgres.exe: a crash leaves no dump' })

    if ($connected) { Report-Sql $inst $script:Conn.Vnum $idir }
}

# Finds psql and checks the connection. Prints why SQL sections are skipped.
function Connect-Instance($inst, [string]$id, $pid_, $conf) {
    $port = if ($PgPort) { $PgPort } elseif ($pid_ -and $pid_.Port) { $pid_.Port } elseif ($conf['port']) { [int]$conf['port'] } else { 5432 }
    if (-not $pid_ -and -not $inst.Postmaster) { Say ''; Say '  Instance is not running: SQL sections skipped.'; return $false }
    $psqlExe = Find-Psql $inst
    if (-not $psqlExe) { Say ''; Say '  psql.exe not found: SQL sections skipped. Use -Psql.'; Warn "${id}: psql.exe not found"; return $false }
    $script:Conn = @{ Psql = $psqlExe; Host = $PgHost; Port = $port; Vnum = 0 }
    Step "$id`: connecting"
    $vnum = Sql-Value 'SHOW server_version_num'
    if (-not $vnum) {
        $r = Invoke-Psql 'SELECT 1'
        Say ''; Say "  Cannot connect to ${PgHost}:$port as ${PgUser}: $($r.Error)"
        Say '  Set PGPASSWORD, use pgpass.conf, or pass -AskPassword. SQL sections skipped.'
        Warn "${id}: cannot connect: $($r.Error)"
        return $false
    }
    $script:Conn.Vnum = [int]$vnum
    $tsq = Invoke-Psql "SELECT pg_tablespace_location(oid) FROM pg_tablespace WHERE pg_tablespace_location(oid) <> ''" -Tuples
    if ($tsq.Ok) { $script:Tablespaces[$inst.Key] = @($tsq.Lines | Where-Object { $_ }) }
    $true
}

# ###########################################################################
# SQL sections, modeled on pt-pg-summary
# ###########################################################################

function Report-Sql($inst, [int]$v, [string]$idir) {
    Sql-Section 'Cluster Information' @"
SELECT version() AS version, pg_postmaster_start_time() AS started, now() - pg_postmaster_start_time() AS uptime,
       pg_is_in_recovery() AS in_recovery, current_setting('data_directory') AS data_directory,
       current_setting('port') AS port, current_setting('server_encoding') AS encoding,
       (SELECT datcollate FROM pg_database WHERE datname = current_database()) AS datcollate
"@ -Expanded
    Sql-Section 'Databases' @"
SELECT d.datname, pg_size_pretty(pg_database_size(d.datname)) AS size, pg_encoding_to_char(d.encoding) AS encoding,
       d.datcollate, age(d.datfrozenxid) AS xid_age, d.datconnlimit AS conn_limit
FROM pg_database d WHERE d.datallowconn ORDER BY pg_database_size(d.datname) DESC
"@
    Sql-Section 'List of Tablespaces' @"
SELECT spcname, pg_get_userbyid(spcowner) AS owner, pg_tablespace_location(oid) AS location,
       pg_size_pretty(pg_tablespace_size(oid)) AS size
FROM pg_tablespace ORDER BY 1
"@
    Sql-Section 'Cache Hit Ratios per database' @"
SELECT datname, blks_hit, blks_read,
       round(100.0 * blks_hit / nullif(blks_hit + blks_read, 0), 2) AS hit_pct,
       temp_files, pg_size_pretty(temp_bytes) AS temp_bytes, deadlocks, stats_reset
FROM pg_stat_database WHERE datname IS NOT NULL ORDER BY blks_hit + blks_read DESC
"@
    Sql-Section 'List of Wait_events for the entire Cluster - all-databases' @"
SELECT coalesce(wait_event_type, 'CPU / none') AS wait_event_type, coalesce(wait_event, '-') AS wait_event, state, count(*)
FROM pg_stat_activity WHERE pid <> pg_backend_pid() GROUP BY 1, 2, 3 ORDER BY 4 DESC
"@
    Sql-Section 'List of users and client_addr or client_hostname connected to --all-databases' @"
SELECT usename, datname, coalesce(client_addr::text, client_hostname, 'local') AS client, application_name, state, count(*)
FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2, 3, 4, 5 ORDER BY 6 DESC
"@
    Sql-Section 'Connections vs max_connections' @"
SELECT count(*) FILTER (WHERE backend_type = 'client backend') AS client_backends, count(*) AS all_processes,
       current_setting('max_connections')::int AS max_connections,
       current_setting('superuser_reserved_connections')::int AS superuser_reserved
FROM pg_stat_activity
"@
    Sql-Section 'Oldest transactions' @"
SELECT pid, usename, datname, state, now() - xact_start AS xact_age, now() - state_change AS in_state,
       wait_event_type, wait_event, left(regexp_replace(query, '\s+', ' ', 'g'), 80) AS query
FROM pg_stat_activity WHERE xact_start IS NOT NULL AND pid <> pg_backend_pid() ORDER BY xact_start LIMIT 10
"@
    Sql-Section 'Blocked sessions' @"
SELECT pid, pg_blocking_pids(pid) AS blocked_by, usename, datname, wait_event, now() - query_start AS waiting,
       left(regexp_replace(query, '\s+', ' ', 'g'), 80) AS query
FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0
"@

    if ($Sleep -gt 0) {
        $q = "SELECT datname, xact_commit, xact_rollback, blks_read, blks_hit, tup_returned, tup_fetched, tup_inserted, tup_updated, tup_deleted, temp_bytes FROM pg_stat_database WHERE datname IS NOT NULL ORDER BY datname"
        $a = Invoke-Psql $q -Tuples
        Start-Sleep -Seconds $Sleep
        $b = Invoke-Psql $q -Tuples
        Section "Counters diff after $Sleep seconds"
        if ($a.Ok -and $b.Ok) {
            $old = @{}
            foreach ($l in $a.Lines) { $c = $l -split "`t"; $old[$c[0]] = $c }
            $f = '{0,-20} {1,9} {2,9} {3,10} {4,11} {5,12} {6,11} {7,10} {8,10} {9,10} {10,10}'
            Say (Fmt $f 'datname' 'commit/s' 'rollbk/s' 'blkrd/s' 'blkhit/s' 'tupret/s' 'tupfetch/s' 'ins/s' 'upd/s' 'del/s' 'tempKB/s')
            foreach ($l in $b.Lines) {
                $c = $l -split "`t"; $o = $old[$c[0]]
                if (-not $o) { continue }
                $d = for ($i = 1; $i -le 10; $i++) { ([double]$c[$i] - [double]$o[$i]) / $Sleep }
                Say (Fmt '{0,-20} {1,9:0.0} {2,9:0.0} {3,10:0.0} {4,11:0.0} {5,12:0.0} {6,11:0.0} {7,10:0.0} {8,10:0.0} {9,10:0.0} {10,10:0.0}' $c[0] $d[0] $d[1] $d[2] $d[3] $d[4] $d[5] $d[6] $d[7] $d[8] ($d[9] / 1024))
            }
        } else { Say "  ERROR: $($a.Error) $($b.Error)" }
    }

    if ($v -ge 100000) {
        Sql-Section 'Replication: connected standbys' @"
SELECT application_name, client_addr, state, sync_state, sent_lsn, replay_lsn,
       pg_size_pretty(pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_receive_lsn() ELSE pg_current_wal_lsn() END, replay_lsn)) AS replay_lag_bytes,
       write_lag, flush_lag, replay_lag
FROM pg_stat_replication
"@
        Sql-Section 'Replication: this server as standby' @"
SELECT pg_is_in_recovery() AS in_recovery, pg_last_wal_receive_lsn() AS receive_lsn, pg_last_wal_replay_lsn() AS replay_lsn,
       pg_last_xact_replay_timestamp() AS last_replay, now() - pg_last_xact_replay_timestamp() AS replay_delay
"@
        Sql-Section 'Replication slots' @"
SELECT slot_name, slot_type, database, active, active_pid, restart_lsn,
       pg_size_pretty(pg_wal_lsn_diff(CASE WHEN pg_is_in_recovery() THEN pg_last_wal_receive_lsn() ELSE pg_current_wal_lsn() END, restart_lsn)) AS retained_wal
FROM pg_replication_slots
"@
    }
    Sql-Section 'WAL archiver' 'SELECT archived_count, last_archived_wal, last_archived_time, failed_count, last_failed_wal, last_failed_time, stats_reset FROM pg_stat_archiver'
    if ($v -ge 170000) {
        Sql-Section 'Checkpoints' 'SELECT num_timed, num_requested, write_time, sync_time, buffers_written, stats_reset FROM pg_stat_checkpointer'
    } else {
        Sql-Section 'Checkpoints' 'SELECT checkpoints_timed, checkpoints_req, checkpoint_write_time, checkpoint_sync_time, buffers_checkpoint, buffers_clean, buffers_backend, stats_reset FROM pg_stat_bgwriter'
    }
    Sql-Section 'Extensions in the connected database' 'SELECT extname, extversion FROM pg_extension ORDER BY 1'
    Sql-Section 'Shared memory and huge pages' @"
SELECT name, setting, unit FROM pg_settings
WHERE name IN ('shared_buffers', 'huge_pages', 'huge_pages_status', 'shared_memory_type', 'dynamic_shared_memory_type',
               'max_connections', 'work_mem', 'maintenance_work_mem', 'effective_cache_size', 'max_wal_size')
ORDER BY 1
"@
    $set = Invoke-Psql "SELECT name, setting, unit, source, coalesce(sourcefile, '') FROM pg_settings ORDER BY name"
    if ($set.Ok) { Write-Utf8 (Join-Path $idir 'pg_settings.txt') $set.Lines }
    Sql-Section 'Instance settings changed from default' @"
SELECT name, setting, unit, source FROM pg_settings WHERE source NOT IN ('default', 'override') ORDER BY name
"@
    Say '  (all settings in pg_settings.txt)'
}

# ###########################################################################
# Host-wide checks
# ###########################################################################

function Report-Host($instances) {
    Section 'Orphaned postgres.exe processes'
    $hidden = @($script:PgProcs | Where-Object { -not $_.CommandLine }).Count -gt 0
    $postmasters = @($script:PgProcs | Where-Object { [string]$_.CommandLine -notmatch '--fork' } | ForEach-Object { [int]$_.ProcessId })
    $orphans = @($script:PgProcs | Where-Object { [string]$_.CommandLine -match '--fork' -and $postmasters -notcontains [int]$_.ParentProcessId })
    if ($hidden) {
        Say '  unknown: Windows hides the command line of processes owned by other accounts (run as Administrator).'
    } elseif ($orphans.Count -eq 0) {
        Say '  none'
    } else {
        Say '  Child processes whose postmaster is gone. They keep the shared memory segment, and the next start fails with'
        Say '  "pre-existing shared memory block is still in use" until they are terminated.'
        foreach ($o in $orphans) { Say (Fmt '  pid {0}, parent {1} (not running), started {2:yyyy-MM-dd HH:mm:ss}' $o.ProcessId $o.ParentProcessId $o.CreationDate) }
    }

    $bouncer = @(Safe 'pgbouncer service' { Cim Win32_Service | Where-Object { $_.PathName -match '(?i)pgbouncer' } })
    if ($bouncer.Count -gt 0) {
        Section 'pgbouncer'
        foreach ($s in $bouncer) {
            NameVal 'Service' (Fmt '{0}, {1}, {2}, account {3}' $s.Name $s.State $s.StartMode $s.StartName)
            $ini = [regex]::Match([string]$s.PathName, '(?i)"?([^"]*pgbouncer[^"]*\.ini)"?').Groups[1].Value
            if ($ini -and (Test-Path -LiteralPath $ini)) {
                $ok = Safe 'copy pgbouncer.ini' { Copy-Redacted $ini (Join-Path $script:DestPath "pgbouncer\$($s.Name).ini"); $true }
                if ($ok) { NameVal 'Configuration' "copied from $ini (passwords redacted; auth_file is not copied)" }
            }
        }
    }
}

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-pg-summary-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest
$script:IsAdmin = Test-Admin
$script:Tablespaces = @{}

$savedEnv = @{}
foreach ($k in 'PGPASSWORD', 'PGCLIENTENCODING', 'PGCONNECT_TIMEOUT', 'PGAPPNAME') { $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
try {
    if ($AskPassword -and -not $NoSql) {
        $sec = Read-Host -AsSecureString "Password for $PgUser"
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    $env:PGCLIENTENCODING = 'UTF8'
    $env:PGCONNECT_TIMEOUT = '5'
    $env:PGAPPNAME = 'pt-pg-summary'

    Step 'Finding instances'
    $instances = @(Get-Instances)
    Say (Fmt '# pt-pg-summary.ps1 {0} #####################################################' $ToolVersion)
    NameVal 'Host' $env:COMPUTERNAME
    NameVal 'Date' (Fmt '{0:yyyy-MM-dd HH:mm:ss zzz}' $start)
    NameVal 'Elevated' $script:IsAdmin
    NameVal 'Instances found' $instances.Count
    foreach ($i in $instances) {
        $svc = if ($i.Service) { " (service $($i.Service.Name), $($i.Service.State))" } else { '' }
        Say (Fmt '{0,24}   {1}{2}' '' $i.Data $svc)
    }
    if ($instances.Count -eq 0) {
        Say ''
        Say '  No PostgreSQL instance found from services, postgres.exe processes or the installer registry.'
    }
    $n = 0
    foreach ($i in $instances) {
        $n++
        if ($PgPort) {
            $pp = Safe 'postmaster.pid' { Read-PostmasterPid $i.Data }
            if ($pp -and $pp.Port -and $pp.Port -ne $PgPort) { continue }
        }
        try { Report-Instance $i $n } catch { Warn "instance $($i.Data): $($_.Exception.Message)"; Say "  ERROR: $($_.Exception.Message)" }
    }
    Report-Host $instances
}
finally {
    foreach ($k in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process') }
    Write-Progress -Activity 'pt-pg-summary' -Completed
}

if ($script:Warnings.Count -gt 0) {
    Section 'Collection Warnings'
    foreach ($w in $script:Warnings) { Say "  $w" }
}
Section 'The End'
Write-Utf8 (Join-Path $Dest 'pt-pg-summary.txt') $script:Out
$script:Out -join [Environment]::NewLine
