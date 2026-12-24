# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Export the Windows Event Log as plain text, the Windows equivalent of
    dmesg and journalctl for a support case.

.DESCRIPTION
    On Linux, Support asks for dmesg and journalctl to see crashes, OOM kills,
    disk errors and reboots around an incident. On Windows that information is
    in the Event Log, and customers usually send .evtx files, which cannot be
    read on Linux, or screenshots of Event Viewer.

    pt-winevents.ps1 reads the System and Application logs for a time window and
    writes:

      eventlog-System.txt        one line per event, syslog style
      eventlog-Application.txt   one line per event, syslog style
      eventlog.csv               every event, for filtering
      eventlog-summary.txt       log coverage, top error sources, and the
                                 events that matter for a database host
      postgresql-eventlog.txt    PostgreSQL's own events, which are its server
                                 log when log_destination = eventlog

    The summary groups events by provider and event ID, which are the same in
    every Windows language. Messages are in the server's language.

    The tool is read-only. System and Application are readable by standard
    users. Run it as Administrator to also read the Windows Defender log.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winevents-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Days
    How many days back to export. Default 7. Ignored when -Since is given.

.PARAMETER Since
    Export events from this time on, for example "2026-12-20 08:00".

.PARAMETER Logs
    Logs to export in full. Default System, Application. Any channel name
    works, for example Microsoft-Windows-TaskScheduler/Operational.

.PARAMETER MaxEvents
    Maximum events per log, newest first. Default 50000.

.PARAMETER MaxPerSection
    Maximum events printed per summary section, newest kept. Default 50.

.PARAMETER PgEventSource
    Event sources used by PostgreSQL (the event_source setting). Default PostgreSQL.

.PARAMETER ServicePattern
    Regular expression for services whose start and stop events are listed.
    Default: postgres, pgbouncer, pgagent, patroni, etcd, pmm, mysql, mariadb, mongo.

.PARAMETER Evtx
    Also save each log as .evtx with wevtutil, for tools that need the native
    format. The text files are always written.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winevents.ps1 -Dest C:\temp\pt

.EXAMPLE
    .\pt-winevents.ps1 -Dest C:\temp\pt -Since "2026-12-20 08:00" -PgEventSource PostgreSQL,pg17
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [ValidateRange(1, 3650)][int]$Days = 7,
    [datetime]$Since,
    [string[]]$Logs = @('System', 'Application'),
    [ValidateRange(1, 10000000)][int]$MaxEvents = 50000,
    [ValidateRange(1, 100000)][int]$MaxPerSection = 50,
    [string[]]$PgEventSource = @('PostgreSQL'),
    [string]$ServicePattern = 'postgres|pgbouncer|pgagent|patroni|etcd|pmm|mysql|mariadb|mongo',
    [switch]$Evtx,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winevents.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winevents.ps1 requires Windows.'; exit 1
}

# With powershell -File, "-Logs System,Application" arrives as one string.
function Split-List($v) { @($v | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$Logs = Split-List $Logs
$PgEventSource = Split-List $PgEventSource

# ###########################################################################
# Helpers
# ###########################################################################

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Warn([string]$msg) { $script:Warnings.Add($msg) }

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

function Write-Utf8([string]$name, $lines) {
    $path = Join-Path $script:DestPath $name
    $w = New-Object IO.StreamWriter($path, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    try { foreach ($l in $lines) { $w.WriteLine([string]$l) } } finally { $w.Dispose() }
}

function Safe-Name([string]$log) { $log -replace '[\\/:*?"<>|\s]', '_' }

# Level names as dmesg prints them. Level 0 (LogAlways) is informational.
$script:LevelName = @{ 0 = 'info'; 1 = 'crit'; 2 = 'err'; 3 = 'warn'; 4 = 'info'; 5 = 'verb' }

function Format-Time($t) { Fmt '{0:yyyy-MM-dd HH:mm:ss.fff zzz}' $t }

function Format-Line($e) {
    Fmt '{0} {1,-4} {2}[{3}]: {4}' (Format-Time $e.Time) $e.LevelName $e.Provider $e.Id $e.Message
}

function Shorten-Text([string]$s, [int]$n) {
    if ($s.Length -le $n) { return $s }
    $s.Substring(0, $n - 3) + '...'
}

# ###########################################################################
# Reading
# ###########################################################################

# Get-WinEvent throws when nothing matches. That is not an error here.
function Read-Events([string]$log, [datetime]$from, [int[]]$ids) {
    $f = @{ LogName = $log; StartTime = $from }
    if ($ids) { $f.Id = $ids }
    try {
        Get-WinEvent -FilterHashtable $f -MaxEvents $MaxEvents -ErrorAction Stop
    } catch {
        if ("$($_.FullyQualifiedErrorId)" -like 'NoMatchingEventsFound*') { return }
        throw
    }
}

# A flat, language-neutral record. When the provider's message file is not
# registered (common for PostgreSQL without pgevent.dll), Windows cannot
# format the message, so the raw insertion strings are kept instead.
function Convert-Event($e) {
    $msg = $null
    try { $msg = $e.Message } catch { }
    $props = @($e.Properties | ForEach-Object { "$($_.Value)" })
    if (-not $msg) {
        $raw = @($props | Where-Object { $_ }) -join ' | '
        $msg = "(message file not registered) $raw"
    }
    $flat = (@($msg -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' | ')
    $lvl = [int]$e.Level
    $name = $script:LevelName[$lvl]
    if (-not $name) { $name = "l$lvl" }
    [pscustomobject]@{
        Time      = $e.TimeCreated
        Log       = $e.LogName
        Level     = $lvl
        LevelName = $name
        Provider  = [string]$e.ProviderName
        Id        = [int]$e.Id
        RecordId  = [int64]$e.RecordId
        Message   = $flat
        P0        = if ($props.Count -gt 0) { $props[0] } else { '' }
    }
}

function Get-Coverage([string]$log, [datetime]$from) {
    $info = $null; $oldest = $null
    try { $info = Get-WinEvent -ListLog $log -ErrorAction Stop } catch { Warn "${log}: cannot read log properties: $($_.Exception.Message)" }
    try { $oldest = @(Get-WinEvent -LogName $log -Oldest -MaxEvents 1 -ErrorAction Stop)[0] } catch { }
    [pscustomobject]@{
        Log     = $log
        Records = if ($info) { [int64]$info.RecordCount } else { $null }
        MaxSize = if ($info) { [double]$info.MaximumSizeInBytes } else { $null }
        Mode    = if ($info) { [string]$info.LogMode } else { '?' }
        Oldest  = if ($oldest) { $oldest.TimeCreated } else { $null }
        Covers  = ($null -eq $oldest) -or ($oldest.TimeCreated -le $from)
    }
}

# ###########################################################################
# Summary sections. Each rule matches on provider and event ID, which do not
# change with the Windows display language.
# ###########################################################################

$script:Rules = @(
    @{ Name = 'Boots and shutdowns'
       Why  = 'EventLog 6005/6006 = boot / clean shutdown, 6008 = unexpected shutdown, Kernel-Power 41 = reboot without clean shutdown, User32 1074 = who requested a restart, BugCheck 1001 = blue screen, Kernel-General 12/13 = OS start / stop.'
       Match = { param($e)
           ($e.Provider -eq 'EventLog' -and $e.Id -in 6005, 6006, 6008) -or
           ($e.Provider -eq 'Microsoft-Windows-Kernel-Power' -and $e.Id -eq 41) -or
           ($e.Provider -eq 'User32' -and $e.Id -eq 1074) -or
           ($e.Provider -eq 'Microsoft-Windows-WER-SystemErrorReporting' -and $e.Id -eq 1001) -or
           ($e.Provider -eq 'Microsoft-Windows-Kernel-General' -and $e.Id -in 12, 13) } }
    @{ Name = 'Service failures'
       Why  = 'Service Control Manager 7031/7034 = service terminated unexpectedly, 7000/7009/7011/7022 = failed or timed out at start, 7023/7024 = stopped with an error.'
       Match = { param($e) $e.Provider -eq 'Service Control Manager' -and $e.Id -in 7000, 7009, 7011, 7022, 7023, 7024, 7031, 7032, 7034 } }
    @{ Name = 'Database service starts and stops'
       Why  = 'Service Control Manager 7036 = state change, 7040 = start type changed, for services matching -ServicePattern.'
       Match = { param($e) $e.Provider -eq 'Service Control Manager' -and $e.Id -in 7036, 7040 -and $e.P0 -match $ServicePattern } }
    @{ Name = 'Application crashes and hangs'
       Why  = 'Application Error 1000 = process crashed (faulting module and exception code), Application Hang 1002, Windows Error Reporting 1001 = crash report, .NET Runtime 1026.'
       Match = { param($e)
           ($e.Provider -eq 'Application Error' -and $e.Id -eq 1000) -or
           ($e.Provider -eq 'Application Hang' -and $e.Id -eq 1002) -or
           ($e.Provider -eq 'Windows Error Reporting' -and $e.Id -eq 1001) -or
           ($e.Provider -eq '.NET Runtime' -and $e.Id -eq 1026) } }
    @{ Name = 'Low memory'
       Why  = 'Resource-Exhaustion-Detector 2004 = low virtual memory (commit limit reached), with the processes using the most; the closest thing to the Linux OOM killer. Srv 2019/2020 = nonpaged / paged pool exhausted.'
       Match = { param($e)
           ($e.Provider -eq 'Microsoft-Windows-Resource-Exhaustion-Detector' -and $e.Id -eq 2004) -or
           ($e.Provider -eq 'Srv' -and $e.Id -in 2019, 2020) } }
    @{ Name = 'Disk, storage and file system'
       Why  = 'disk 7/11/15/51/52/153/154/157 = bad block, controller error, not ready, paging error, predicted failure, I/O retried, hardware error, surprise removal. Storage driver 129 = reset issued to the device (I/O timeout). Ntfs 55/98/137/140 = corruption or failed flush. iScsiPrt, mpio and msdsm errors.'
       Match = { param($e)
           ($e.Provider -eq 'disk' -and $e.Id -in 7, 11, 15, 51, 52, 153, 154, 157) -or
           ($e.Id -eq 129 -and $e.Level -in 2, 3 -and $e.Provider -notmatch 'Time-Service') -or
           ($e.Provider -match '^(Microsoft-Windows-)?Ntfs$' -and $e.Id -in 55, 98, 137, 140) -or
           ($e.Provider -match '^(iScsiPrt|mpio|msdsm)$' -and $e.Level -in 1, 2, 3) } }
    @{ Name = 'Hardware errors'
       Why  = 'WHEA-Logger = corrected and fatal hardware errors (CPU, memory, PCIe).'
       Match = { param($e) $e.Provider -eq 'Microsoft-Windows-WHEA-Logger' } }
    @{ Name = 'CPU throttling'
       Why  = 'Kernel-Processor-Power 37 = processor speed limited by firmware (power or thermal).'
       Match = { param($e) $e.Provider -eq 'Microsoft-Windows-Kernel-Processor-Power' -and $e.Id -eq 37 } }
    @{ Name = 'Network port exhaustion'
       Why  = 'Tcpip 4227 = outgoing connection failed, port recently used; 4231 = all ephemeral ports in use; 4266 = same for UDP.'
       Match = { param($e) $e.Provider -match 'Tcpip$' -and $e.Id -in 4227, 4231, 4266 } }
    @{ Name = 'Clock'
       Why  = 'Time-Service warnings and errors: the clock is not synchronized, which shifts log timestamps between hosts.'
       Match = { param($e) $e.Provider -eq 'Microsoft-Windows-Time-Service' -and $e.Level -in 1, 2, 3 } }
    @{ Name = 'Windows Update'
       Why  = 'WindowsUpdateClient 19/20 = update installed / failed. Often explains a planned reboot.'
       Match = { param($e) $e.Provider -eq 'Microsoft-Windows-WindowsUpdateClient' -and $e.Id -in 19, 20 } }
    @{ Name = 'Windows Defender'
       Why  = 'Defender 1116/1117 = threat detected / action taken, 5001 = real-time protection disabled, 5007 = configuration changed (including exclusions), 5010/5012 = scanning disabled.'
       Match = { param($e) $e.Provider -eq 'Microsoft-Windows-Windows Defender' } }
    @{ Name = 'PostgreSQL errors and warnings'
       Why  = 'Events from the PostgreSQL event sources (-PgEventSource) with level error or warning. The full list is in postgresql-eventlog.txt.'
       Match = { param($e) $PgEventSource -contains $e.Provider -and $e.Level -in 1, 2, 3 } }
)

# Channels read only for the summary, filtered to the events that matter.
$script:ExtraChannels = @(
    @{ Log = 'Microsoft-Windows-Windows Defender/Operational'; Ids = @(1116, 1117, 5001, 5007, 5010, 5012) }
)

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
$from = if ($PSBoundParameters.ContainsKey('Since')) { $Since } else { $start.AddDays(-$Days) }
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winevents-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest
$isAdmin = Test-Admin

$all = New-Object System.Collections.Generic.List[object]
$coverage = @()
$readCounts = @{}

foreach ($log in $Logs) {
    Write-Progress -Activity 'pt-winevents' -Status "Reading $log"
    $coverage += Get-Coverage $log $from
    $events = @()
    try {
        $events = @(Read-Events $log $from | ForEach-Object { Convert-Event $_ } | Sort-Object Time, RecordId)
    } catch {
        Warn "${log}: $($_.Exception.Message)"
        continue
    }
    $readCounts[$log] = $events.Count
    if ($events.Count -ge $MaxEvents) {
        Warn "${log}: reached -MaxEvents $MaxEvents. Events older than $(Format-Time $events[0].Time) are not included; raise -MaxEvents or shorten the window."
    }
    Write-Utf8 "eventlog-$(Safe-Name $log).txt" (@(
        (Fmt '# {0} log on {1}, events since {2}, {3} events. pt-winevents.ps1 {4}' $log $env:COMPUTERNAME (Format-Time $from) $events.Count $ToolVersion)
    ) + @($events | ForEach-Object { Format-Line $_ }))
    foreach ($e in $events) { $all.Add($e) }
}

$extra = New-Object System.Collections.Generic.List[object]
foreach ($ch in $script:ExtraChannels) {
    if ($Logs -contains $ch.Log) { continue }
    Write-Progress -Activity 'pt-winevents' -Status "Reading $($ch.Log)"
    try {
        foreach ($e in @(Read-Events $ch.Log $from $ch.Ids)) { $extra.Add((Convert-Event $e)) }
    } catch {
        $hint = if ($isAdmin) { '' } else { ' (run as Administrator)' }
        Warn "$($ch.Log): $($_.Exception.Message)$hint"
    }
}

if ($Evtx) {
    $utc = $from.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', $script:Inv)
    foreach ($log in $Logs) {
        Write-Progress -Activity 'pt-winevents' -Status "Saving $log.evtx"
        $file = Join-Path $Dest "$(Safe-Name $log).evtx"
        $out = & wevtutil.exe epl $log $file "/q:*[System[TimeCreated[@SystemTime>='$utc']]]" /ow:true 2>&1
        if ($LASTEXITCODE -ne 0) { Warn "${log}: wevtutil epl failed: $out" }
    }
}

# eventlog.csv: every exported event.
Write-Progress -Activity 'pt-winevents' -Status 'Writing CSV and summary'
$csv = @($all | Sort-Object Time, Log, RecordId | Select-Object @{n='Time';e={Format-Time $_.Time}}, Log,
    @{n='Level';e={$_.LevelName}}, Provider, Id, RecordId, Message | ConvertTo-Csv -NoTypeInformation)
Write-Utf8 'eventlog.csv' $csv

# postgresql-eventlog.txt: PostgreSQL's own events, all levels.
$pg = @($all | Where-Object { $PgEventSource -contains $_.Provider } | Sort-Object Time, RecordId)
if ($pg.Count -gt 0) {
    $hdr = Fmt '# Events from sources {0} since {1}, {2} events. With log_destination = eventlog this is the PostgreSQL server log.' ($PgEventSource -join ', ') (Format-Time $from) $pg.Count
    Write-Utf8 'postgresql-eventlog.txt' (@($hdr) + @($pg | ForEach-Object { Format-Line $_ }))
}

# eventlog-summary.txt
$S = New-Object System.Collections.Generic.List[string]
function Section([string]$name) { $S.Add(''); $S.Add((Fmt '# {0} {1}' $name ('#' * [math]::Max(3, 74 - $name.Length)))) }

$S.Add((Fmt '# pt-winevents.ps1 {0} ####################################################' $ToolVersion))
$S.Add((Fmt '       Host | {0}' $env:COMPUTERNAME))
$S.Add((Fmt '     Window | {0} to {1}' (Format-Time $from) (Format-Time $start)))
$S.Add((Fmt '   Elevated | {0}' $isAdmin))

Section 'Log coverage'
foreach ($c in $coverage) {
    $size = if ($null -ne $c.MaxSize) { Fmt '{0:0.0} MB max' ($c.MaxSize / 1MB) } else { 'size ?' }
    $old  = if ($c.Oldest) { Format-Time $c.Oldest } else { 'empty' }
    $cov  = if ($c.Covers) { 'covers the whole window' } else { 'DOES NOT cover the whole window: older events were overwritten' }
    $n    = if ($readCounts.ContainsKey($c.Log)) { $readCounts[$c.Log] } else { '?' }
    $S.Add((Fmt '  {0,-12} {1} exported, {2} records in log, {3}, {4}, oldest event {5}, {6}' $c.Log $n $c.Records $size $c.Mode $old $cov))
}

Section 'Events by level'
$S.Add((Fmt '  {0,-12} {1,7} {2,7} {3,7} {4,7}' 'Log' 'crit' 'err' 'warn' 'info'))
foreach ($g in ($all | Group-Object Log)) {
    $by = @{}; foreach ($x in ($g.Group | Group-Object LevelName)) { $by[$x.Name] = $x.Count }
    $S.Add((Fmt '  {0,-12} {1,7} {2,7} {3,7} {4,7}' $g.Name ([int]$by['crit']) ([int]$by['err']) ([int]$by['warn']) ([int]$by['info'])))
}

Section 'Top error and warning sources'
$S.Add((Fmt '  {0,6}  {1,-23}  {2,-12} {3}' 'count' 'last seen' 'log' 'provider[id]: last message'))
$top = @($all | Where-Object { $_.Level -in 1, 2, 3 } | Group-Object Log, Provider, Id |
    Sort-Object Count -Descending | Select-Object -First 25)
foreach ($g in $top) {
    $last = @($g.Group | Sort-Object Time)[-1]
    $S.Add((Fmt '  {0,6}  {1,-23}  {2,-12} {3}[{4}]: {5}' $g.Count (Fmt '{0:yyyy-MM-dd HH:mm:ss}' $last.Time) $last.Log $last.Provider $last.Id (Shorten-Text $last.Message 140)))
}
if ($top.Count -eq 0) { $S.Add('  none') }

$pool = [object[]]$all.ToArray() + [object[]]$extra.ToArray()
foreach ($r in $script:Rules) {
    $hits = @($pool | Where-Object { & $r.Match $_ } | Sort-Object Time, RecordId)
    Section (Fmt '{0} ({1})' $r.Name $hits.Count)
    $S.Add("  $($r.Why)")
    if ($hits.Count -eq 0) { $S.Add('  none'); continue }
    if ($hits.Count -gt $MaxPerSection) {
        $S.Add((Fmt '  Showing the latest {0} of {1}.' $MaxPerSection $hits.Count))
        $hits = @($hits | Select-Object -Last $MaxPerSection)
    }
    foreach ($e in $hits) { $S.Add('  ' + (Format-Line $e)) }
}

if ($pg.Count -eq 0) {
    $S.Add('')
    $S.Add((Fmt '  No events from {0}. PostgreSQL logs to files unless log_destination includes eventlog, or event_source has another name (use -PgEventSource).' ($PgEventSource -join ', ')))
} elseif (@($pg | Where-Object { $_.Message -like '(message file not registered)*' }).Count -gt 0) {
    $S.Add('')
    $S.Add('  Some PostgreSQL events have no formatted message, because pgevent.dll is not registered. The raw text is shown instead.')
}

if ($script:Warnings.Count -gt 0) {
    Section 'Collection Warnings'
    foreach ($w in $script:Warnings) { $S.Add("  $w") }
}
Section 'The End'
Write-Utf8 'eventlog-summary.txt' $S
Write-Progress -Activity 'pt-winevents' -Completed

"pt-winevents.ps1 exported $($all.Count) events since $(Format-Time $from) to $Dest"
foreach ($c in $coverage | Where-Object { -not $_.Covers }) { "WARNING: the $($c.Log) log does not cover the whole window, oldest event $(Format-Time $c.Oldest)." }
if ($script:Warnings.Count -gt 0) { "$($script:Warnings.Count) warnings, see eventlog-summary.txt" }
