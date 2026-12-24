# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Collect vmstat, mpstat, iostat, pidstat and top style samples on a Windows
    host, one file per tool.

.DESCRIPTION
    On Linux, Support asks for this set of commands to see how a database host
    behaves over a minute:

      vmstat 1 60;  mpstat -u -P ALL 1 60;  iostat -dx 1 60
      pidstat 1 60; pidstat -d 1 60;        top -b -c -n 24 -d 5

    Windows has none of them. pt-winstat.ps1 reads the raw performance counters
    once per interval and writes the same six files, with the Linux column
    names wherever Windows has an equivalent counter:

      vmstat      CPU queue, disk queue, memory lists, commit, paging, disk kB/s,
                  interrupts, context switches, CPU split
      mpstat      %usr %sys %irq %soft %idle per logical CPU, plus frequency
      iostat      r/s rkB/s r_await rareq-sz w/s wkB/s w_await wareq-sz aqu-sz
                  %util per physical disk
      pidstat     %usr %system %CPU per process with CPU activity
      pidstat_d   I/O bytes and operations per process with I/O activity
      top         full process table every -TopDelay seconds

    It uses the Win32_PerfRawData_* CIM classes, which are not localized, so it
    works on non-English Windows. Rates are computed from the raw counters'
    own timestamps, so a slow sample does not distort the numbers.

    The tool is read-only. As a standard user it still runs, but the USER column
    shows "?" for processes owned by other accounts.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winstat-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Interval
    Seconds between samples. Default 1.

.PARAMETER Count
    Number of samples (rows) per tool. Default 60.

.PARAMETER TopDelay
    Seconds between top snapshots. Default 5. Each snapshot shows CPU usage
    averaged over that delay, like top -d.

.PARAMETER Tools
    Which files to write. Default: vmstat, mpstat, iostat, pidstat, pidstat_d, top.

.PARAMETER CommandLine
    Show full command lines in top, like top -c. Off by default, because
    command lines can contain passwords. Without it, top shows the executable path.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winstat.ps1 -Dest C:\temp\pt

.EXAMPLE
    .\pt-winstat.ps1 -Dest C:\temp\pt -Interval 5 -Count 720 -Tools vmstat,iostat
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [ValidateRange(1, 3600)][int]$Interval = 1,
    [ValidateRange(1, 86400)][int]$Count = 60,
    [ValidateRange(1, 3600)][int]$TopDelay = 5,
    [string[]]$Tools = @('vmstat', 'mpstat', 'iostat', 'pidstat', 'pidstat_d', 'top'),
    [switch]$CommandLine,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winstat.ps1 $ToolVersion"; exit 0 }
# With powershell -File, "-Tools vmstat,iostat" arrives as one string.
$AllTools = @('vmstat', 'mpstat', 'iostat', 'pidstat', 'pidstat_d', 'top')
$Tools = @($Tools | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
$bad = @($Tools | Where-Object { $AllTools -notcontains $_ })
if ($bad.Count -gt 0) { Write-Error "Unknown tool: $($bad -join ', '). Valid tools: $($AllTools -join ', ')."; exit 1 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winstat.ps1 requires Windows.'; exit 1
}

# ###########################################################################
# Helpers
# ###########################################################################

# Culture-invariant String.Format, so decimals use "." on every locale.
function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Warn([string]$msg) {
    $script:Warnings.Add((Fmt '{0:yyyy-MM-dd HH:mm:ss} {1}' (Get-Date) $msg))
}

function Cim([string]$class, [string]$filter) {
    $p = @{ ClassName = $class; ErrorAction = 'Stop' }
    if ($filter) { $p.Filter = $filter }
    @(Get-CimInstance @p)
}

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

function Clamp([double]$v, [double]$lo = 0, [double]$hi = 100) {
    [math]::Max($lo, [math]::Min($hi, $v))
}

# Raw counter arithmetic. Formulas from the Windows performance counter types:
# https://learn.microsoft.com/en-us/windows/win32/perfctrs/counter-types

# PERF_COUNTER_COUNTER / PERF_COUNTER_BULK_COUNT: events per second.
function Rate($a, $b, [string]$p) {
    $dt = ([double]$b.Timestamp_PerfTime - [double]$a.Timestamp_PerfTime) / [double]$b.Frequency_PerfTime
    if ($dt -le 0) { return 0.0 }
    [math]::Max(0.0, ([double]$b.$p - [double]$a.$p) / $dt)
}

# PERF_100NSEC_TIMER: percent of elapsed time. Not clamped, because a process
# can use more than one CPU, as in Linux top and pidstat.
function Pct100ns($a, $b, [string]$p) {
    $dt = [double]$b.Timestamp_Sys100NS - [double]$a.Timestamp_Sys100NS
    if ($dt -le 0) { return 0.0 }
    [math]::Max(0.0, 100.0 * ([double]$b.$p - [double]$a.$p) / $dt)
}

# PERF_AVERAGE_TIMER: average seconds per operation.
function AvgTimer($a, $b, [string]$p) {
    $db = [double]$b."${p}_Base" - [double]$a."${p}_Base"
    if ($db -le 0) { return 0.0 }
    (([double]$b.$p - [double]$a.$p) / [double]$b.Frequency_PerfTime) / $db
}

# PERF_AVERAGE_BULK: average value per operation (bytes per I/O).
function AvgBulk($a, $b, [string]$p) {
    $db = [double]$b."${p}_Base" - [double]$a."${p}_Base"
    if ($db -le 0) { return 0.0 }
    ([double]$b.$p - [double]$a.$p) / $db
}

# PERF_COUNTER_100NS_QUEUELEN_TYPE: average queue length.
function QueueLen($a, $b, [string]$p) {
    $dt = [double]$b.Timestamp_Sys100NS - [double]$a.Timestamp_Sys100NS
    if ($dt -le 0) { return 0.0 }
    [math]::Max(0.0, ([double]$b.$p - [double]$a.$p) / $dt)
}

# Disk % Idle Time is PERF_PRECISION_100NS_TIMER, with its own base. Older
# builds do not expose the base, so fall back to the 100ns timestamp.
function DiskIdlePct($a, $b) {
    if ($script:DiskIdleBase) {
        $db = [double]$b.PercentIdleTime_Base - [double]$a.PercentIdleTime_Base
    } else {
        $db = [double]$b.Timestamp_Sys100NS - [double]$a.Timestamp_Sys100NS
    }
    if ($db -le 0) { return 100.0 }
    Clamp (100.0 * ([double]$b.PercentIdleTime - [double]$a.PercentIdleTime) / $db)
}

# "0 C: D:" -> "disk0(C:,D:)", the iostat device name.
function Get-DiskName([string]$name) {
    $parts = @($name -split '\s+' | Where-Object { $_ })
    if ($parts.Count -eq 0) { return $name }
    $n = "disk$($parts[0])"
    if ($parts.Count -gt 1) { $n += '(' + (($parts | Select-Object -Skip 1) -join ',') + ')' }
    $n
}

function Get-Hms($seconds) {
    $ts = [TimeSpan]::FromSeconds([double]$seconds)
    Fmt '{0}:{1:00}:{2:00.00}' ([math]::Floor($ts.TotalHours)) $ts.Minutes ($ts.Seconds + $ts.Milliseconds / 1000.0)
}

function Format-Uptime([TimeSpan]$u) {
    $s = ''
    if ($u.Days -gt 0) { $s = "$($u.Days) day$(if ($u.Days -ne 1) { 's' }), " }
    $s + (Fmt '{0:00}:{1:00}' $u.Hours $u.Minutes)
}

# ###########################################################################
# Process owners. One bulk lookup when elevated, otherwise one GetOwner call
# per process that is printed, cached by PID.
# ###########################################################################

$script:Owners = @{}

function Short-User([string]$u) {
    if (-not $u) { return '?' }
    $u = ($u -split '\\')[-1]
    if ($u.Length -gt 16) { $u = $u.Substring(0, 16) }
    $u
}

function Initialize-Owners {
    if ($script:IsAdmin) {
        try {
            foreach ($p in (Get-Process -IncludeUserName -ErrorAction Stop)) {
                $script:Owners[[int]$p.Id] = Short-User $p.UserName
            }
        } catch { Warn "Get-Process -IncludeUserName: $($_.Exception.Message)" }
    }
}

function Get-User([int]$procId) {
    if ($procId -eq 0 -or $procId -eq 4) { return 'SYSTEM' }
    if ($script:Owners.ContainsKey($procId)) { return $script:Owners[$procId] }
    $u = '?'
    try {
        if ($script:IsAdmin) {
            $u = Short-User (Get-Process -Id $procId -IncludeUserName -ErrorAction Stop).UserName
        } else {
            $wp = Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop
            if ($wp) {
                $o = Invoke-CimMethod -InputObject $wp -MethodName GetOwner -ErrorAction Stop -Verbose:$false
                if ($o.ReturnValue -eq 0) { $u = Short-User $o.User }
            }
        }
    } catch { }
    $script:Owners[$procId] = $u
    $u
}

# ###########################################################################
# Sampling
# ###########################################################################

function Get-Snapshot {
    $s = @{ Time = Get-Date }
    if ($script:NeedSys) {
        $s.Sys = (Cim Win32_PerfRawData_PerfOS_System)[0]
        $s.Mem = (Cim Win32_PerfRawData_PerfOS_Memory)[0]
        $s.PageFile = @(Cim Win32_PerfRawData_PerfOS_PagingFile "Name='_Total'")[0]
    }
    if ($script:NeedCpu) {
        $s.Cpu = Cim Win32_PerfRawData_Counters_ProcessorInformation
    }
    if ($script:NeedDisk) {
        $s.Disk = Cim Win32_PerfRawData_PerfDisk_PhysicalDisk
    }
    if ($script:NeedProc) {
        $procs = @{}
        foreach ($p in (Cim Win32_PerfRawData_PerfProc_Process)) {
            if ($p.Name -eq '_Total') { $s.ProcTotal = $p; continue }
            if ($p.Name -eq 'Idle') { continue }
            $procs[[int]$p.IDProcess] = $p
        }
        $s.Proc = $procs
    }
    $s
}

function Index-ByName($list) {
    $h = @{}
    foreach ($x in $list) { $h[[string]$x.Name] = $x }
    $h
}

# Logical CPUs in a stable order. ProcessorInformation names them "group,cpu"
# and adds per-group and per-NUMA "_Total" rows, which are skipped.
function Get-CpuRows($cpuList) {
    $rows = @($cpuList | Where-Object { $_.Name -notmatch '_Total' } |
        Sort-Object @{e={[int](($_.Name -split ',')[0])}}, @{e={[int](($_.Name -split ',')[1])}})
    $multiGroup = @($rows | ForEach-Object { ($_.Name -split ',')[0] } | Select-Object -Unique).Count -gt 1
    $i = 0
    foreach ($r in $rows) {
        $label = if ($multiGroup) { $r.Name } else { [string]$i }
        [pscustomobject]@{ Label = $label; Name = $r.Name }
        $i++
    }
}

function Get-CpuSplit($a, $b) {
    $irq  = Pct100ns $a $b 'PercentInterruptTime'
    $soft = Pct100ns $a $b 'PercentDPCTime'
    $priv = Pct100ns $a $b 'PercentPrivilegedTime'
    @{
        usr  = Clamp (Pct100ns $a $b 'PercentUserTime')
        sys  = Clamp ($priv - $irq - $soft)
        irq  = Clamp $irq
        soft = Clamp $soft
        idle = Clamp (Pct100ns $a $b 'PercentIdleTime')
        intr = Rate $a $b 'InterruptsPersec'
        freq = [double]$b.PercentofMaximumFrequency
    }
}

# ###########################################################################
# Writers. Each file starts with a sysstat-style banner, so the analyst sees
# the host name and CPU count next to the numbers.
# ###########################################################################

$script:Writers = @{}

function Open-Writer([string]$tool) {
    $path = Join-Path $script:DestPath $tool
    $w = New-Object IO.StreamWriter($path, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    $w.AutoFlush = $true
    $script:Writers[$tool] = $w
    $w.WriteLine((Fmt "{0} ({1}) `t{2:yyyy-MM-dd} `t_{3}_`t({4} CPU)" $script:OsBanner $env:COMPUTERNAME $script:Start $script:Arch $script:Ncpu))
    $w.WriteLine((Fmt '# pt-winstat.ps1 {0}, interval {1}s, count {2}. {3}' $ToolVersion $Interval $Count $script:Notes[$tool]))
    $w.WriteLine('')
}

function Out-Line([string]$tool, [string]$line) {
    if ($script:Writers.ContainsKey($tool)) { $script:Writers[$tool].WriteLine($line) }
}

$script:Notes = @{
    vmstat    = 'Memory in MB. r = processor queue, dq = current disk queue (all disks). pi/po/pf = pages read from disk, pages written to disk, page faults per second. %pf = page file usage. hi = interrupt time, si = DPC time; sy excludes both. Windows has no iowait or steal column.'
    mpstat    = '%irq = interrupt time, %soft = DPC time; %sys excludes both. %maxfreq = current frequency as a percent of the maximum (below 100 means power saving or throttling). Windows has no %iowait, %nice or %steal.'
    iostat    = 'Per physical disk. r_await/w_await in ms, rareq-sz/wareq-sz in kB. aqu-sz = average queue length, qlen = queue length at the sample. %util = 100 - % Idle Time. Windows does not merge requests, so there is no rrqm/wrqm.'
    pidstat   = 'Processes with CPU activity in the interval. %CPU is a percent of one CPU, so it can exceed 100, as in Linux pidstat.'
    pidstat_d = 'Processes with I/O activity in the interval. Windows counts all I/O issued by the process: files (including cache hits), network and devices, not only disk.'
    top       = 'hi = interrupt time, si = DPC time; sy excludes both. used = total - available. standby = file cache that can be reclaimed, modified = dirty pages waiting for write. WS = working set, PRIVATE = private committed bytes.'
}

# ###########################################################################
# Report lines
# ###########################################################################

$script:VmstatRows = 0
function Write-Vmstat($a, $b) {
    if ($script:VmstatRows % 20 -eq 0) {
        Out-Line vmstat '-procs- -------------memory (MB)-------------- -swap- -------paging-------- --io (kB/s)--- ----system---- ---------cpu---------'
        Out-Line vmstat (Fmt '{0,3}{1,4} {2,8}{3,8}{4,8}{5,7}{6,8} {7,5} {8,7}{9,7}{10,8} {11,7}{12,8} {13,7}{14,7} {15,3}{16,3}{17,3}{18,3}{19,4} {20}' 'r' 'dq' 'avail' 'free' 'standby' 'modif' 'commit' '%pf' 'pi' 'po' 'pf' 'bi' 'bo' 'in' 'cs' 'us' 'sy' 'hi' 'si' 'id' 'timestamp')
    }
    $script:VmstatRows++
    $m = $b.Mem
    $standby = [double]$m.StandbyCacheNormalPriorityBytes + [double]$m.StandbyCacheReserveBytes + [double]$m.StandbyCacheCoreBytes
    $pf = 0.0
    if ($b.PageFile -and [double]$b.PageFile.PercentUsage_Base -gt 0) {
        $pf = 100.0 * [double]$b.PageFile.PercentUsage / [double]$b.PageFile.PercentUsage_Base
    }
    $dqa = @($a.Disk | Where-Object { $_.Name -eq '_Total' })[0]
    $dqb = @($b.Disk | Where-Object { $_.Name -eq '_Total' })[0]
    $ca = @($a.Cpu | Where-Object { $_.Name -eq '_Total' })[0]
    $cb = @($b.Cpu | Where-Object { $_.Name -eq '_Total' })[0]
    $c = Get-CpuSplit $ca $cb
    $bi = 0.0; $bo = 0.0; $dq = 0
    if ($dqa -and $dqb) {
        $bi = (Rate $dqa $dqb 'DiskReadBytesPersec') / 1KB
        $bo = (Rate $dqa $dqb 'DiskWriteBytesPersec') / 1KB
        $dq = [int]$dqb.CurrentDiskQueueLength
    }
    Out-Line vmstat (Fmt '{0,3}{1,4} {2,8:0}{3,8:0}{4,8:0}{5,7:0}{6,8:0} {7,5:0.0} {8,7:0}{9,7:0}{10,8:0} {11,7:0}{12,8:0} {13,7:0}{14,7:0} {15,3:0}{16,3:0}{17,3:0}{18,3:0}{19,4:0} {20:yyyy-MM-dd HH:mm:ss}' `
        ([int]$b.Sys.ProcessorQueueLength) $dq `
        ([double]$m.AvailableBytes / 1MB) ([double]$m.FreeAndZeroPageListBytes / 1MB) ($standby / 1MB) `
        ([double]$m.ModifiedPageListBytes / 1MB) ([double]$m.CommittedBytes / 1MB) $pf `
        (Rate $a.Mem $b.Mem 'PagesInputPersec') (Rate $a.Mem $b.Mem 'PagesOutputPersec') (Rate $a.Mem $b.Mem 'PageFaultsPersec') `
        $bi $bo (Rate $ca $cb 'InterruptsPersec') (Rate $a.Sys $b.Sys 'ContextSwitchesPersec') `
        $c.usr $c.sys $c.irq $c.soft $c.idle $b.Time)
}

function Write-Mpstat($a, $b, [string]$stamp) {
    $fa = Index-ByName $a.Cpu
    $fb = Index-ByName $b.Cpu
    $f = '{0,-11} {1,5} {2,7} {3,7} {4,7} {5,7} {6,7} {7,9} {8,8}'
    Out-Line mpstat (Fmt $f $stamp 'CPU' '%usr' '%sys' '%irq' '%soft' '%idle' 'intr/s' '%maxfreq')
    $rows = @([pscustomobject]@{ Label = 'all'; Name = '_Total' }) + @($script:CpuRows)
    foreach ($r in $rows) {
        $x = $fa[$r.Name]; $y = $fb[$r.Name]
        if (-not $x -or -not $y) { continue }
        $c = Get-CpuSplit $x $y
        Out-Line mpstat (Fmt '{0,-11} {1,5} {2,7:0.00} {3,7:0.00} {4,7:0.00} {5,7:0.00} {6,7:0.00} {7,9:0.00} {8,8:0}' `
            $stamp $r.Label $c.usr $c.sys $c.irq $c.soft $c.idle $c.intr $c.freq)
    }
    Out-Line mpstat ''
}

function Write-Iostat($a, $b) {
    $fa = Index-ByName $a.Disk
    Out-Line iostat (Fmt '{0:yyyy-MM-dd HH:mm:ss}' $b.Time)
    $f = '{0,-16} {1,8} {2,10} {3,8} {4,8} {5,8} {6,10} {7,8} {8,8} {9,7} {10,5} {11,6}'
    Out-Line iostat (Fmt $f 'Device' 'r/s' 'rkB/s' 'r_await' 'rareq-sz' 'w/s' 'wkB/s' 'w_await' 'wareq-sz' 'aqu-sz' 'qlen' '%util')
    foreach ($y in ($b.Disk | Where-Object { $_.Name -ne '_Total' } | Sort-Object Name)) {
        $x = $fa[[string]$y.Name]
        if (-not $x) { continue }
        Out-Line iostat (Fmt '{0,-16} {1,8:0.00} {2,10:0.00} {3,8:0.00} {4,8:0.00} {5,8:0.00} {6,10:0.00} {7,8:0.00} {8,8:0.00} {9,7:0.00} {10,5} {11,6:0.00}' `
            (Get-DiskName $y.Name) `
            (Rate $x $y 'DiskReadsPersec') ((Rate $x $y 'DiskReadBytesPersec') / 1KB) `
            (1000 * (AvgTimer $x $y 'AvgDisksecPerRead')) ((AvgBulk $x $y 'AvgDiskBytesPerRead') / 1KB) `
            (Rate $x $y 'DiskWritesPersec') ((Rate $x $y 'DiskWriteBytesPersec') / 1KB) `
            (1000 * (AvgTimer $x $y 'AvgDisksecPerWrite')) ((AvgBulk $x $y 'AvgDiskBytesPerWrite') / 1KB) `
            (QueueLen $x $y 'AvgDiskQueueLength') ([int]$y.CurrentDiskQueueLength) (100 - (DiskIdlePct $x $y)))
    }
    Out-Line iostat ''
}

# Per-process deltas between two snapshots, for processes present in both.
function Get-ProcDeltas($a, $b) {
    foreach ($procId in $b.Proc.Keys) {
        $y = $b.Proc[$procId]
        $x = $a.Proc[$procId]
        # Instance names ("svchost#3") are renumbered when processes exit, so
        # compare the base name to detect a reused PID.
        $name = $y.Name -replace '#\d+$', ''
        if (-not $x -or ($x.Name -replace '#\d+$', '') -ne $name) { continue }
        [pscustomobject]@{
            Pid  = $procId
            Name = $name
            Usr  = Pct100ns $x $y 'PercentUserTime'
            Sys  = Pct100ns $x $y 'PercentPrivilegedTime'
            Cpu  = Pct100ns $x $y 'PercentProcessorTime'
            Rd   = (Rate $x $y 'IOReadBytesPersec') / 1KB
            Wr   = (Rate $x $y 'IOWriteBytesPersec') / 1KB
            RdOp = Rate $x $y 'IOReadOperationsPersec'
            WrOp = Rate $x $y 'IOWriteOperationsPersec'
            Oth  = (Rate $x $y 'IOOtherBytesPersec') / 1KB
            P    = $y
        }
    }
}

function Write-Pidstat($deltas, [string]$stamp) {
    $f = '{0,-11} {1,-16} {2,7} {3,7} {4,7} {5,7}  {6}'
    Out-Line pidstat (Fmt $f $stamp 'USER' 'PID' '%usr' '%system' '%CPU' 'Command')
    foreach ($d in ($deltas | Where-Object { $_.Cpu -ge 0.005 } | Sort-Object Pid)) {
        Out-Line pidstat (Fmt '{0,-11} {1,-16} {2,7} {3,7:0.00} {4,7:0.00} {5,7:0.00}  {6}' $stamp (Get-User $d.Pid) $d.Pid $d.Usr $d.Sys $d.Cpu $d.Name)
    }
    Out-Line pidstat ''
}

function Write-PidstatD($deltas, [string]$stamp) {
    $f = '{0,-11} {1,-16} {2,7} {3,10} {4,10} {5,9} {6,9} {7,10}  {8}'
    Out-Line pidstat_d (Fmt $f $stamp 'USER' 'PID' 'kB_rd/s' 'kB_wr/s' 'rd_op/s' 'wr_op/s' 'kB_oth/s' 'Command')
    foreach ($d in ($deltas | Where-Object { ($_.Rd + $_.Wr + $_.RdOp + $_.WrOp) -ge 0.005 } | Sort-Object Pid)) {
        Out-Line pidstat_d (Fmt '{0,-11} {1,-16} {2,7} {3,10:0.00} {4,10:0.00} {5,9:0.00} {6,9:0.00} {7,10:0.00}  {8}' `
            $stamp (Get-User $d.Pid) $d.Pid $d.Rd $d.Wr $d.RdOp $d.WrOp $d.Oth $d.Name)
    }
    Out-Line pidstat_d ''
}

function Write-Top($a, $b) {
    $ca = @($a.Cpu | Where-Object { $_.Name -eq '_Total' })[0]
    $cb = @($b.Cpu | Where-Object { $_.Name -eq '_Total' })[0]
    $c = Get-CpuSplit $ca $cb
    $m = $b.Mem
    $total = $script:TotalMem
    $avail = [double]$m.AvailableBytes
    $standby = [double]$m.StandbyCacheNormalPriorityBytes + [double]$m.StandbyCacheReserveBytes + [double]$m.StandbyCacheCoreBytes
    $pf = 0.0
    if ($b.PageFile -and [double]$b.PageFile.PercentUsage_Base -gt 0) {
        $pf = 100.0 * [double]$b.PageFile.PercentUsage / [double]$b.PageFile.PercentUsage_Base
    }
    $handles = if ($b.ProcTotal) { [int64]$b.ProcTotal.HandleCount } else { 0 }

    $paths = @{}
    try {
        foreach ($wp in (Get-CimInstance Win32_Process -Property ProcessId, Name, ExecutablePath, CommandLine -ErrorAction Stop)) {
            $v = if ($CommandLine -and $wp.CommandLine) { $wp.CommandLine } elseif ($wp.ExecutablePath) { $wp.ExecutablePath } else { $null }
            if ($v) { $paths[[int]$wp.ProcessId] = $v }
        }
    } catch { Warn "Win32_Process: $($_.Exception.Message)" }

    $up = $b.Time - $script:BootTime
    Out-Line top (Fmt 'top - {0:HH:mm:ss} up {1},  procs: {2}, threads: {3}, handles: {4}, cpu queue: {5}' `
        $b.Time (Format-Uptime $up) ([int]$b.Sys.Processes) ([int]$b.Sys.Threads) $handles ([int]$b.Sys.ProcessorQueueLength))
    Out-Line top (Fmt '%Cpu(s): {0,5:0.0} us, {1,5:0.0} sy, {2,5:0.0} hi, {3,5:0.0} si, {4,5:0.0} id' $c.usr $c.sys $c.irq $c.soft $c.idle)
    Out-Line top (Fmt 'MiB Mem : {0,9:0.0} total, {1,9:0.0} free, {2,9:0.0} used, {3,9:0.0} standby, {4,9:0.0} modified' `
        ($total / 1MB) ([double]$m.FreeAndZeroPageListBytes / 1MB) (($total - $avail) / 1MB) ($standby / 1MB) ([double]$m.ModifiedPageListBytes / 1MB))
    Out-Line top (Fmt 'MiB Commit: {0,9:0.0} used, {1,9:0.0} limit, page file {2:0.0}% used,  pool paged {3:0.0}, nonpaged {4:0.0}' `
        ([double]$m.CommittedBytes / 1MB) ([double]$m.CommitLimit / 1MB) $pf ([double]$m.PoolPagedBytes / 1MB) ([double]$m.PoolNonpagedBytes / 1MB))
    Out-Line top ''
    $f = '{0,7} {1,-16} {2,3} {3,6} {4,5} {5,9} {6,9} {7,7} {8,5} {9,12}  {10}'
    Out-Line top (Fmt $f 'PID' 'USER' 'PRI' '%CPU' '%MEM' 'WS(MB)' 'PRIV(MB)' 'HANDLES' 'THR' 'TIME+' 'COMMAND')
    $rows = @(Get-ProcDeltas $a $b | Sort-Object @{e={$_.Cpu}; Descending=$true}, @{e={[double]$_.P.WorkingSet}; Descending=$true})
    foreach ($d in $rows) {
        $p = $d.P
        $mem = if ($total -gt 0) { 100.0 * [double]$p.WorkingSet / $total } else { 0 }
        $cmd = if ($paths.ContainsKey($d.Pid)) { $paths[$d.Pid] } else { $d.Name }
        Out-Line top (Fmt '{0,7} {1,-16} {2,3} {3,6:0.0} {4,5:0.0} {5,9:0.0} {6,9:0.0} {7,7} {8,5} {9,12}  {10}' `
            $d.Pid (Get-User $d.Pid) ([int]$p.PriorityBase) $d.Cpu $mem ([double]$p.WorkingSet / 1MB) ([double]$p.PrivateBytes / 1MB) `
            ([int]$p.HandleCount) ([int]$p.ThreadCount) (Get-Hms ([double]$p.PercentProcessorTime / 1e7)) $cmd)
    }
    Out-Line top ''
}

# ###########################################################################
# Main
# ###########################################################################

$script:Start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winstat-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $script:Start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest

$script:IsAdmin  = Test-Admin
$script:NeedSys  = ($Tools -contains 'vmstat') -or ($Tools -contains 'top')
$script:NeedCpu  = $script:NeedSys -or ($Tools -contains 'mpstat')
$script:NeedDisk = ($Tools -contains 'vmstat') -or ($Tools -contains 'iostat')
$script:NeedProc = ($Tools -contains 'pidstat') -or ($Tools -contains 'pidstat_d') -or ($Tools -contains 'top')

try {
    $os = (Cim Win32_OperatingSystem)[0]
    $cs = (Cim Win32_ComputerSystem)[0]
} catch {
    Write-Error "Cannot read Win32_OperatingSystem: $($_.Exception.Message)"; exit 1
}
$script:OsBanner = "Windows_NT $($os.Version)"
$script:Arch     = if ([Environment]::Is64BitOperatingSystem) { 'x86_64' } else { 'x86' }
$script:Ncpu     = [int]$cs.NumberOfLogicalProcessors
$script:TotalMem = [double]$cs.TotalPhysicalMemory
$script:BootTime = $os.LastBootUpTime

foreach ($t in $Tools) { Open-Writer $t }

$log = Join-Path $Dest 'pt-winstat.log'
$topEvery = [math]::Max(1, [int][math]::Round($TopDelay / [double]$Interval))
$prev = $null; $first = $null; $topBase = $null
$clock = [Diagnostics.Stopwatch]::StartNew()
$lagged = 0

try {
    Initialize-Owners
    for ($i = 0; $i -le $Count; $i++) {
        $wait = [int]($i * $Interval * 1000 - $clock.ElapsedMilliseconds)
        if ($wait -gt 0) { Start-Sleep -Milliseconds $wait }
        elseif ($i -gt 0 -and $wait -lt -500) { $lagged++ }
        Write-Progress -Activity 'pt-winstat' -Status (Fmt 'sample {0} of {1}' $i $Count) -PercentComplete (100 * $i / $Count)

        try { $snap = Get-Snapshot }
        catch { Warn "sample ${i}: $($_.Exception.Message)"; continue }

        if ($null -eq $first) {
            $first = $snap; $prev = $snap; $topBase = $snap
            if ($script:NeedCpu) { $script:CpuRows = @(Get-CpuRows $snap.Cpu) }
            if ($script:NeedDisk -and $snap.Disk.Count -gt 0) {
                $script:DiskIdleBase = $null -ne $snap.Disk[0].CimInstanceProperties['PercentIdleTime_Base']
            }
            continue
        }

        $stamp = Fmt '{0:HH:mm:ss}' $snap.Time
        try {
            if ($Tools -contains 'vmstat') { Write-Vmstat $prev $snap }
            if ($Tools -contains 'mpstat') { Write-Mpstat $prev $snap $stamp }
            if ($Tools -contains 'iostat') { Write-Iostat $prev $snap }
            if (($Tools -contains 'pidstat') -or ($Tools -contains 'pidstat_d')) {
                $deltas = @(Get-ProcDeltas $prev $snap)
                if ($Tools -contains 'pidstat')   { Write-Pidstat $deltas $stamp }
                if ($Tools -contains 'pidstat_d') { Write-PidstatD $deltas $stamp }
            }
            if (($Tools -contains 'top') -and ($i % $topEvery -eq 0)) {
                Write-Top $topBase $snap
                $topBase = $snap
            }
        } catch { Warn "report ${i}: $($_.Exception.Message)" }
        $prev = $snap
    }

    # Averages over the whole window, from the first and last snapshots, as
    # mpstat and pidstat print at the end.
    if ($first -and $prev -and -not [object]::ReferenceEquals($first, $prev)) {
        if ($Tools -contains 'mpstat') { Write-Mpstat $first $prev 'Average:' }
        if (($Tools -contains 'pidstat') -or ($Tools -contains 'pidstat_d')) {
            $deltas = @(Get-ProcDeltas $first $prev)
            if ($Tools -contains 'pidstat')   { Write-Pidstat $deltas 'Average:' }
            if ($Tools -contains 'pidstat_d') { Write-PidstatD $deltas 'Average:' }
        }
    }
}
finally {
    Write-Progress -Activity 'pt-winstat' -Completed
    foreach ($w in $script:Writers.Values) { $w.Dispose() }
    if ($lagged -gt 0) {
        Warn "$lagged samples started more than 0.5s late. Rates are still correct, because they use the counters' own timestamps, but rows are not evenly spaced."
    }
    $hdr = @(
        "pt-winstat.ps1 $ToolVersion"
        (Fmt 'host {0}, {1}, {2} CPU, {3:0.0} GiB RAM, elevated: {4}' $env:COMPUTERNAME $script:OsBanner $script:Ncpu ($script:TotalMem / 1GB) $script:IsAdmin)
        (Fmt 'started {0:yyyy-MM-dd HH:mm:ss zzz}, finished {1:yyyy-MM-dd HH:mm:ss zzz}' $script:Start (Get-Date))
        "interval $Interval, count $Count, top delay $TopDelay, tools $($Tools -join ',')"
    )
    [IO.File]::WriteAllText($log, (([string[]]($hdr + @($script:Warnings))) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
}

"pt-winstat.ps1 wrote $($Tools -join ', ') to $Dest"
if ($script:Warnings.Count -gt 0) { "$($script:Warnings.Count) warnings, see $log" }
