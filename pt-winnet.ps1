# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Collect network connection state on a Windows host, the equivalent of
    netstat and ss for a support case.

.DESCRIPTION
    netstat.exe exists on Windows, but its output does not say which process
    owns a socket unless you run it elevated with -b, and it does not
    summarize anything. pt-winnet.ps1 writes:

      netstat         netstat -ano, every socket with its owning PID
      netstat_s       netstat -s, per-protocol counters since boot
                      (retransmissions, resets, failed connection attempts)
      ss              TCP connections with state, addresses and process name
      net-summary.txt connections by state, by local port, by remote address
                      and by process, and ephemeral port usage against the
                      dynamic port range

    Use -Samples to repeat the summary, for example during a connection storm.

    The tool is read-only and runs as a standard user. Process names of
    services owned by other accounts may show as "?" without elevation.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winnet-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Port
    Local ports to break down by remote address and state. Default 5432, 6432.

.PARAMETER Samples
    How many state summaries to take. Default 1.

.PARAMETER Interval
    Seconds between samples. Default 5.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winnet.ps1 -Dest C:\temp\pt

.EXAMPLE
    .\pt-winnet.ps1 -Dest C:\temp\pt -Port 5433 -Samples 12 -Interval 5
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [string[]]$Port = @('5432', '6432'),
    [ValidateRange(1, 10000)][int]$Samples = 1,
    [ValidateRange(1, 3600)][int]$Interval = 5,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winnet.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winnet.ps1 requires Windows.'; exit 1
}

# With powershell -File, "-Port 5432,5433" arrives as one string.
$Ports = @($Port | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Warn([string]$msg) { $script:Warnings.Add($msg) }

function Write-Utf8([string]$name, $lines) {
    $path = Join-Path $script:DestPath $name
    $w = New-Object IO.StreamWriter($path, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    try { foreach ($l in $lines) { $w.WriteLine([string]$l) } } finally { $w.Dispose() }
}

function Run-Native([string]$name, [string]$exe, [string[]]$argv) {
    try {
        $out = @(& $exe @argv 2>&1 | ForEach-Object { "$_" })
        Write-Utf8 $name (@("PS> $exe $($argv -join ' ')") + $out)
    } catch { Warn "${exe}: $(($_.Exception.Message -split "`r?`n")[0])" }
}

function Get-ProcNames {
    $h = @{}
    foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $h[[int]$p.Id] = $p.ProcessName }
    $h
}

function Get-DynamicRange {
    try {
        $r = @(Get-NetTCPSetting -ErrorAction Stop | Where-Object { $_.DynamicPortRangeStartPort } | Select-Object -First 1)[0]
        if ($r) { return @([int]$r.DynamicPortRangeStartPort, [int]$r.DynamicPortRangeNumberOfPorts) }
    } catch { }
    @(49152, 16384)
}

function Get-Conns($names) {
    foreach ($c in @(Get-NetTCPConnection -ErrorAction Stop)) {
        $procId = [int]$c.OwningProcess
        $pn = if ($names.ContainsKey($procId)) { $names[$procId] } else { '?' }
        [pscustomobject]@{
            State  = [string]$c.State
            LAddr  = [string]$c.LocalAddress
            LPort  = [int]$c.LocalPort
            RAddr  = [string]$c.RemoteAddress
            RPort  = [int]$c.RemotePort
            Pid    = $procId
            Proc   = $pn
        }
    }
}

function Format-Ep([string]$a, [int]$p) {
    if ($a -match ':') { "[$a]:$p" } else { "${a}:$p" }
}

function Get-Summary($conns, $range, [datetime]$when) {
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add((Fmt '# Sample at {0:yyyy-MM-dd HH:mm:ss}, {1} TCP sockets' $when @($conns).Count))
    $L.Add('')
    $L.Add('By state:')
    foreach ($g in ($conns | Group-Object State | Sort-Object Count -Descending)) { $L.Add((Fmt '  {0,7}  {1}' $g.Count $g.Name)) }

    $listen = @($conns | Where-Object { $_.State -eq 'Listen' })
    $lports = @($listen | ForEach-Object { $_.LPort } | Select-Object -Unique)
    $L.Add('')
    $L.Add('Listening ports and their connections (established / time_wait / close_wait / other):')
    foreach ($lp in ($lports | Sort-Object)) {
        $owners = @($listen | Where-Object { $_.LPort -eq $lp } | ForEach-Object { "$($_.Proc)($($_.Pid))" } | Select-Object -Unique) -join ','
        $cs = @($conns | Where-Object { $_.LPort -eq $lp -and $_.State -ne 'Listen' })
        $est = @($cs | Where-Object { $_.State -eq 'Established' }).Count
        $tw  = @($cs | Where-Object { $_.State -eq 'TimeWait' }).Count
        $cw  = @($cs | Where-Object { $_.State -eq 'CloseWait' }).Count
        $L.Add((Fmt '  {0,6}  {1,6} / {2,6} / {3,6} / {4,6}  {5}' $lp $est $tw $cw ($cs.Count - $est - $tw - $cw) $owners))
    }

    foreach ($p in $Ports) {
        $cs = @($conns | Where-Object { $_.LPort -eq $p -and $_.State -ne 'Listen' })
        if ($cs.Count -eq 0) { continue }
        $L.Add('')
        $L.Add("Clients of local port $p by remote address and state:")
        foreach ($g in ($cs | Group-Object RAddr, State | Sort-Object Count -Descending | Select-Object -First 30)) {
            $L.Add((Fmt '  {0,7}  {1}' $g.Count $g.Name))
        }
    }

    $L.Add('')
    $L.Add('By process (all states):')
    foreach ($g in ($conns | Group-Object Proc, Pid | Sort-Object Count -Descending | Select-Object -First 20)) {
        $L.Add((Fmt '  {0,7}  {1}' $g.Count $g.Name))
    }

    $start = $range[0]; $n = $range[1]
    $eph = @($conns | Where-Object { $_.State -ne 'Listen' -and $_.LPort -ge $start -and $_.LPort -lt ($start + $n) })
    $L.Add('')
    $L.Add((Fmt 'Ephemeral ports: {0} in use of {1} ({2}-{3}), {4:0.0}%. Per remote endpoint, the limit applies to each remote address and port.' `
        $eph.Count $n $start ($start + $n - 1) (100.0 * $eph.Count / [math]::Max(1, $n))))
    $top = @($eph | Group-Object RAddr, RPort | Sort-Object Count -Descending | Select-Object -First 5)
    foreach ($g in $top) { $L.Add((Fmt '  {0,7}  to {1}' $g.Count $g.Name)) }
    $L
}

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winnet-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest

Write-Progress -Activity 'pt-winnet' -Status 'netstat'
Run-Native 'netstat' 'netstat.exe' @('-ano')
Run-Native 'netstat_s' 'netstat.exe' @('-s')

$range = Get-DynamicRange
$summary = New-Object System.Collections.Generic.List[string]
$summary.Add((Fmt '# pt-winnet.ps1 {0} on {1}. Dynamic port range {2}-{3}.' $ToolVersion $env:COMPUTERNAME $range[0] ($range[0] + $range[1] - 1)))
$first = $null
for ($i = 1; $i -le $Samples; $i++) {
    Write-Progress -Activity 'pt-winnet' -Status (Fmt 'sample {0} of {1}' $i $Samples)
    try {
        $names = Get-ProcNames
        $conns = @(Get-Conns $names)
        if ($null -eq $first) { $first = $conns }
        $summary.Add('')
        foreach ($l in (Get-Summary $conns $range (Get-Date))) { $summary.Add($l) }
    } catch { Warn "sample ${i}: $($_.Exception.Message)" }
    if ($i -lt $Samples) { Start-Sleep -Seconds $Interval }
}

if ($first) {
    $f = '{0,-12} {1,-46} {2,-46} {3,7}  {4}'
    $ss = @((Fmt $f 'State' 'Local' 'Peer' 'PID' 'Process'))
    $ss += @($first | Sort-Object LPort, State | ForEach-Object { Fmt $f $_.State (Format-Ep $_.LAddr $_.LPort) (Format-Ep $_.RAddr $_.RPort) $_.Pid $_.Proc })
    Write-Utf8 'ss' $ss
}

if ($script:Warnings.Count -gt 0) {
    $summary.Add('')
    $summary.Add('Collection warnings:')
    foreach ($w in $script:Warnings) { $summary.Add("  $w") }
}
Write-Utf8 'net-summary.txt' $summary
Write-Progress -Activity 'pt-winnet' -Completed
"pt-winnet.ps1 wrote netstat, netstat_s, ss, net-summary.txt to $Dest"
