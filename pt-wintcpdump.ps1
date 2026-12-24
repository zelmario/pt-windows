# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Capture network packets on a Windows host into a pcapng file that tcpdump
    and Wireshark read, the Windows equivalent of tcpdump.

.DESCRIPTION
    Windows has no tcpdump, but it ships Packet Monitor (pktmon.exe) since
    Windows 10 1809 and Windows Server 2019. pt-wintcpdump.ps1 drives pktmon:

      1. Saves the current pktmon filters, then sets a filter for -Port.
      2. Captures for -Duration seconds, keeping -PacketSize bytes per packet.
      3. Stops the capture, also on Ctrl+C, and removes its filters.
      4. Converts the trace to pcapng (pktmon etl2pcap, Windows 10 2004+),
         which you read on Linux with tcpdump -r or Wireshark.

    On hosts without pktmon, it falls back to netsh trace, which writes only
    an ETL file. Converting that file needs Microsoft's etl2pcapng tool.

    By default only 128 bytes of each packet are kept: enough for TCP/IP
    headers and the start of the PostgreSQL protocol message, not whole query
    results. Use -PacketSize 0 for full packets.

    pktmon does not see loopback traffic: a client on the same host that
    connects through localhost or 127.0.0.1 is not captured. When the capture
    has no packets, the tool says so.

    Requires Administrator.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-wintcpdump-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Duration
    Seconds to capture. Default 60.

.PARAMETER Port
    TCP/UDP ports to capture. Default 5432. Use 0 to capture all traffic.

.PARAMETER IpAddress
    Also filter on these IP addresses (either direction).

.PARAMETER PacketSize
    Bytes kept per packet. Default 128. 0 keeps full packets.

.PARAMETER MaxFileMB
    Maximum size of the capture file in MB. Default 512. pktmon stops
    logging when the file is full.

.PARAMETER ReplaceFilters
    pktmon filters are global. If filters exist from another capture, the tool
    stops, unless this switch is given; then it removes them and lists them in
    pt-wintcpdump.log.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-wintcpdump.ps1 -Dest C:\temp\pt -Duration 120

.EXAMPLE
    .\pt-wintcpdump.ps1 -Dest C:\temp\pt -Port 5432,6432 -IpAddress 10.1.2.3
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [ValidateRange(1, 86400)][int]$Duration = 60,
    [string[]]$Port = @('5432'),
    [string[]]$IpAddress = @(),
    [ValidateRange(0, 65535)][int]$PacketSize = 128,
    [ValidateRange(1, 102400)][int]$MaxFileMB = 512,
    [switch]$ReplaceFilters,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Log  = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-wintcpdump.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-wintcpdump.ps1 requires Windows.'; exit 1
}

function Split-List($v) { @($v | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$Ports = @(Split-List $Port | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Where-Object { $_ -gt 0 })
$IpAddress = Split-List $IpAddress

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

# Runs a native command, logs the command and its output, returns the output.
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

if (-not (Test-Admin)) { Write-Error 'pt-wintcpdump.ps1 requires Administrator: packet capture is a privileged operation.'; exit 1 }

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-wintcpdump-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$etl  = Join-Path $Dest 'capture.etl'
$pcap = Join-Path $Dest 'capture.pcapng'
$script:Log.Add((Fmt '# pt-wintcpdump.ps1 {0} on {1}, {2:yyyy-MM-dd HH:mm:ss zzz}' $ToolVersion $env:COMPUTERNAME $start))
$script:Log.Add("# duration $Duration s, ports $(if ($Ports) { $Ports -join ',' } else { 'all' }), ip $(if ($IpAddress) { $IpAddress -join ',' } else { 'any' }), packet size $PacketSize")

$pktmon = Get-Command pktmon.exe -ErrorAction SilentlyContinue
$mode = 'none'
if ($pktmon) {
    $pktHelp = (Run 'pktmon.exe' @('start', 'help')) -join "`n"
    # The 1809 pktmon has another syntax and no pcapng export: use netsh there.
    $mode = if ($pktHelp -match '--capture') { 'pktmon' } else { 'netsh' }
} else {
    $mode = 'netsh'
}

$saved = @()
$started = $false
try {
    if ($mode -eq 'pktmon') {
        $saved = @(Run 'pktmon.exe' @('filter', 'list'))
        $hadFilters = ($saved -join "`n") -match '(?m)^\s*\d+\s'
        if ($hadFilters -and -not $ReplaceFilters) {
            throw 'pktmon already has packet filters, probably from another capture. Rerun with -ReplaceFilters to remove them (they are listed in pt-wintcpdump.log).'
        }
        if ($hadFilters) { $script:Log.Add('# NOTE: pktmon had filters before this run (listed above). -ReplaceFilters removes them.') }
        $null = Run 'pktmon.exe' @('filter', 'remove')
        $n = 0
        foreach ($p in $Ports) {
            $n++
            if ($IpAddress) { foreach ($ip in $IpAddress) { $null = Run 'pktmon.exe' @('filter', 'add', "pt$n", '-i', $ip, '-p', [string]$p) } }
            else { $null = Run 'pktmon.exe' @('filter', 'add', "pt$n", '-p', [string]$p) }
        }
        if ($Ports.Count -eq 0 -and $IpAddress) {
            foreach ($ip in $IpAddress) { $n++; $null = Run 'pktmon.exe' @('filter', 'add', "pt$n", '-i', $ip) }
        }
        $null = Run 'pktmon.exe' @('start', '--capture', '--pkt-size', [string]$PacketSize, '--file-name', $etl, '--file-size', [string]$MaxFileMB)
        if ($LASTEXITCODE -ne 0) { throw "pktmon start failed, see pt-wintcpdump.log" }
        $started = $true
    } else {
        if ($Ports.Count -gt 0 -or $IpAddress) { $script:Log.Add('# NOTE: netsh trace captures all traffic; -Port and -IpAddress are not applied.') }
        $null = Run 'netsh.exe' @('trace', 'start', 'capture=yes', "tracefile=$etl", "maxsize=$MaxFileMB", 'persistent=no', 'overwrite=yes', 'report=disabled')
        if ($LASTEXITCODE -ne 0) { throw "netsh trace start failed, see pt-wintcpdump.log" }
        $started = $true
    }

    $end = (Get-Date).AddSeconds($Duration)
    while ((Get-Date) -lt $end) {
        $left = [int]($end - (Get-Date)).TotalSeconds
        Write-Progress -Activity 'pt-wintcpdump' -Status "Capturing with $mode, $left s left (Ctrl+C stops early and keeps the file)" -PercentComplete (100 * ($Duration - $left) / $Duration)
        Start-Sleep -Seconds 1
    }
}
finally {
    Write-Progress -Activity 'pt-wintcpdump' -Completed
    if ($started) {
        if ($mode -eq 'pktmon') {
            $null = Run 'pktmon.exe' @('stop')
            $null = Run 'pktmon.exe' @('filter', 'remove')
        } else {
            Write-Host 'Stopping netsh trace, this can take a minute...'
            $null = Run 'netsh.exe' @('trace', 'stop')
        }
    }
    if ($started -and $mode -eq 'pktmon' -and (Test-Path -LiteralPath $etl)) {
        $conv = (Run 'pktmon.exe' @('etl2pcap', $etl, '--out', $pcap)) -join "`n"
        if ($conv -match 'Packets total:\s*(\d+)') { $script:Packets = [int]$Matches[1] }
        $null = Run 'pktmon.exe' @('counters')
    }
    [IO.File]::WriteAllText((Join-Path $Dest 'pt-wintcpdump.log'), (([string[]]$script:Log) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
}

if ((Test-Path -LiteralPath $pcap) -and $script:Packets -eq 0) {
    $msg = "pt-wintcpdump.ps1 captured no packets on port(s) $($Ports -join ',') in $Duration s. pktmon does not see loopback traffic: clients on this host that connect to localhost or 127.0.0.1 are not captured."
    [IO.File]::AppendAllText((Join-Path $Dest 'pt-wintcpdump.log'), "# NOTE: $msg`n", (New-Object Text.UTF8Encoding $false))
    $msg
} elseif (Test-Path -LiteralPath $pcap) {
    $n = if ($null -ne $script:Packets) { "$($script:Packets) packets, " } else { '' }
    "pt-wintcpdump.ps1 wrote $pcap ($n" + 'read it with: tcpdump -nn -r capture.pcapng, or Wireshark)'
} elseif (Test-Path -LiteralPath $etl) {
    "pt-wintcpdump.ps1 wrote $etl. It is an ETL trace: convert it on Windows with etl2pcapng, or open it with Microsoft Network Monitor."
} else {
    "pt-wintcpdump.ps1 did not produce a capture. See $(Join-Path $Dest 'pt-wintcpdump.log')."
}
