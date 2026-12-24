# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Record a CPU or I/O trace with Windows Performance Recorder, the Windows
    equivalent of perf record and strace.

.DESCRIPTION
    Windows has no perf or strace. Its tracing framework is ETW, and its
    recorder is wpr.exe. pt-winperf.ps1 runs wpr with the profiles that answer
    the usual database questions, for a fixed duration, and always stops the
    recording, also on Ctrl+C:

      -Mode cpu   CPU sampling with call stacks, context switches and ready
                  threads: where postgres.exe spends CPU time, and what it
                  waits on. The equivalent of perf record -a -g.
      -Mode io    File I/O, disk I/O and registry activity per process and
                  file: the closest Windows equivalent of strace -e trace=file.
      -Mode all   Both.

    The result is an .etl file. Open it with Windows Performance Analyzer (WPA),
    which is free from the Windows ADK, on any Windows machine. Call stacks of
    postgres.exe resolve to function names only when the PDB symbol files of
    the PostgreSQL build are available.

    Requires Administrator. Traces grow fast on a busy server: start with the
    default 30 seconds.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winperf-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Mode
    cpu, io or all. Default cpu.

.PARAMETER Duration
    Seconds to record. Default 30.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winperf.ps1 -Dest C:\temp\pt -Mode cpu -Duration 30
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [ValidateSet('cpu', 'io', 'all')][string]$Mode = 'cpu',
    [ValidateRange(1, 3600)][int]$Duration = 30,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Log  = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winperf.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winperf.ps1 requires Windows.'; exit 1
}

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Run([string]$exe, [string[]]$argv) {
    $script:Log.Add("PS> $exe $($argv -join ' ')")
    $out = @(& $exe @argv 2>&1 | ForEach-Object { "$_" })
    foreach ($l in $out) { $script:Log.Add("    $l") }
    $script:Log.Add("    (exit code $LASTEXITCODE)")
    $out
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

if (-not (Test-Admin)) { Write-Error 'pt-winperf.ps1 requires Administrator: ETW kernel tracing is a privileged operation.'; exit 1 }
$wpr = Get-Command wpr.exe -ErrorAction SilentlyContinue
if (-not $wpr) { Write-Error 'wpr.exe not found. Install the Windows Performance Toolkit from the Windows ADK.'; exit 1 }

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winperf-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$etl = Join-Path $Dest "wpr-$Mode.etl"
$script:Log.Add((Fmt '# pt-winperf.ps1 {0} on {1}, {2:yyyy-MM-dd HH:mm:ss zzz}, mode {3}, {4} s' $ToolVersion $env:COMPUTERNAME $start $Mode $Duration))

# A recording that is already running belongs to someone else: do not touch it.
$status = (Run 'wpr.exe' @('-status')) -join "`n"
if ($status -match '(?i)WPR is recording|recording is in progress') {
    [IO.File]::WriteAllText((Join-Path $Dest 'pt-winperf.log'), (([string[]]$script:Log) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
    Write-Error 'A WPR recording is already running on this host. Stop it first (wpr -cancel or wpr -stop), then rerun.'
    exit 1
}

$profiles = switch ($Mode) {
    'cpu' { @('CPU') }
    'io'  { @('FileIO', 'DiskIO', 'Registry') }
    'all' { @('CPU', 'FileIO', 'DiskIO', 'Registry') }
}
$argv = @()
foreach ($p in $profiles) { $argv += @('-start', $p) }
$argv += '-filemode'

$started = $false
try {
    $null = Run 'wpr.exe' $argv
    if ($LASTEXITCODE -ne 0) { throw 'wpr -start failed, see pt-winperf.log' }
    $started = $true
    $end = (Get-Date).AddSeconds($Duration)
    while ((Get-Date) -lt $end) {
        $left = [int]($end - (Get-Date)).TotalSeconds
        Write-Progress -Activity 'pt-winperf' -Status "Recording $($profiles -join ', '), $left s left (Ctrl+C stops early and keeps the trace)" -PercentComplete (100 * ($Duration - $left) / $Duration)
        Start-Sleep -Seconds 1
    }
}
finally {
    Write-Progress -Activity 'pt-winperf' -Completed
    if ($started) {
        Write-Host 'Stopping WPR and merging the trace, this can take a minute...'
        $null = Run 'wpr.exe' @('-stop', $etl, "pt-winperf $Mode $Duration s")
        if ($LASTEXITCODE -ne 0) { $null = Run 'wpr.exe' @('-cancel') }
    }
    [IO.File]::WriteAllText((Join-Path $Dest 'pt-winperf.log'), (([string[]]$script:Log) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
}

if (Test-Path -LiteralPath $etl) {
    $size = (Get-Item -LiteralPath $etl).Length / 1MB
    Fmt 'pt-winperf.ps1 wrote {0} ({1:0} MB). Open it with Windows Performance Analyzer (WPA) on a Windows machine.' $etl $size
} else {
    "pt-winperf.ps1 did not produce a trace. See $(Join-Path $Dest 'pt-winperf.log')."
}
