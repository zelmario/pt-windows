# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Show which processes hold files open under a directory, and what is loaded
    and opened by the database processes: the Windows equivalent of lsof.

.DESCRIPTION
    Windows has no lsof. Two questions come up in database cases:

      1. Who else has PGDATA files open? Antivirus, backup agents and indexers
         that open data or WAL files cause sharing violations, "could not
         rename file" and "Permission denied" errors in PostgreSQL.
      2. What runs inside postgres.exe? Security products inject DLLs into
         database processes, which shows up as crashes or slowness.

    pt-winlsof.ps1 answers the first with the Restart Manager API (rstrtmgr.dll,
    part of Windows), which reports the processes that have a file open. It
    checks files in batches and, when a process other than the database holds
    something, repeats the check file by file to name the exact files.

    It answers the second by listing the modules loaded in each matching
    process, grouped as Windows, application, and third-party. It also lists
    the TCP sockets of those processes.

    Files written:

      lsof             lsof-style lines: COMMAND PID TYPE NAME
      lsof-summary.txt holders of files under -Path, third-party modules,
                       socket counts

    The tool is read-only. Run it as Administrator to see modules and handles
    of services that run under other accounts.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winlsof-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Path
    Directories or files to check for open handles, for example PGDATA.
    Default: none (only the process part runs).

.PARAMETER MaxFiles
    Maximum files checked under -Path. Default 20000.

.PARAMETER ProcessName
    Process names to inspect (modules and sockets), without .exe.
    Default: postgres, pgbouncer.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winlsof.ps1 -Dest C:\temp\pt -Path "D:\pgdata\17"
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [string[]]$Path = @(),
    [ValidateRange(1, 10000000)][int]$MaxFiles = 20000,
    [string[]]$ProcessName = @('postgres', 'pgbouncer'),
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winlsof.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winlsof.ps1 requires Windows.'; exit 1
}

# With powershell -File, comma-separated lists arrive as one string.
function Split-List($v) { @($v | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$Path = Split-List $Path
$ProcessName = @(Split-List $ProcessName | ForEach-Object { $_ -replace '\.exe$', '' })

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

function Warn([string]$msg) { $script:Warnings.Add($msg) }

function Write-Utf8([string]$name, $lines) {
    $p = Join-Path $script:DestPath $name
    $w = New-Object IO.StreamWriter($p, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    try { foreach ($l in $lines) { $w.WriteLine([string]$l) } } finally { $w.Dispose() }
}

# ###########################################################################
# Restart Manager
# ###########################################################################

$rmSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class PtRestartManager {
    [StructLayout(LayoutKind.Sequential)]
    struct RM_UNIQUE_PROCESS {
        public int dwProcessId;
        public System.Runtime.InteropServices.ComTypes.FILETIME ProcessStartTime;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct RM_PROCESS_INFO {
        public RM_UNIQUE_PROCESS Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string strAppName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string strServiceShortName;
        public int ApplicationType;
        public uint AppStatus;
        public uint TSSessionId;
        [MarshalAs(UnmanagedType.Bool)] public bool bRestartable;
    }

    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);
    [DllImport("rstrtmgr.dll")]
    static extern int RmEndSession(uint pSessionHandle);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
    static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames,
        uint nApplications, IntPtr rgApplications, uint nServices, string[] rgsServiceNames);
    [DllImport("rstrtmgr.dll")]
    static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo,
        [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);

    public class Holder { public int Pid; public string App; public string Service; }

    public static List<Holder> WhoHolds(string[] files) {
        uint h;
        int rc = RmStartSession(out h, 0, Guid.NewGuid().ToString("N"));
        if (rc != 0) throw new Exception("RmStartSession failed: " + rc);
        try {
            rc = RmRegisterResources(h, (uint)files.Length, files, 0, IntPtr.Zero, 0, null);
            if (rc != 0) throw new Exception("RmRegisterResources failed: " + rc);
            uint needed = 0, n = 0, reasons = 0;
            var list = new List<Holder>();
            rc = RmGetList(h, out needed, ref n, null, ref reasons);
            if (rc == 0) return list;
            if (rc != 234) throw new Exception("RmGetList failed: " + rc);
            var arr = new RM_PROCESS_INFO[needed];
            n = needed;
            rc = RmGetList(h, out needed, ref n, arr, ref reasons);
            if (rc != 0) throw new Exception("RmGetList failed: " + rc);
            for (int i = 0; i < n; i++) {
                list.Add(new Holder { Pid = arr[i].Process.dwProcessId, App = arr[i].strAppName, Service = arr[i].strServiceShortName });
            }
            return list;
        } finally { RmEndSession(h); }
    }
}
'@

function Get-Holders([string[]]$files) {
    @([PtRestartManager]::WhoHolds($files))
}

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winlsof-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest

$lsof = New-Object System.Collections.Generic.List[string]
$sum  = New-Object System.Collections.Generic.List[string]
$lsof.Add((Fmt '{0,-20} {1,7} {2,-5} {3}' 'COMMAND' 'PID' 'TYPE' 'NAME'))
$sum.Add((Fmt '# pt-winlsof.ps1 {0} on {1}, {2:yyyy-MM-dd HH:mm:ss zzz}' $ToolVersion $env:COMPUTERNAME $start))

$procName = @{}
foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $procName[[int]$p.Id] = $p.ProcessName }
function Name-Of([int]$procId) { if ($procName.ContainsKey($procId)) { $procName[$procId] } else { '?' } }
$isDb = { param([int]$procId) $ProcessName -contains (Name-Of $procId) }

# --- Files under -Path --------------------------------------------------------
if ($Path.Count -gt 0) {
    $rmOk = $true
    try { Add-Type -TypeDefinition $rmSource -ErrorAction Stop } catch { $rmOk = $false; Warn "Restart Manager: $($_.Exception.Message)" }
    $files = New-Object System.Collections.Generic.List[string]
    $truncated = $false
    foreach ($root in $Path) {
        Write-Progress -Activity 'pt-winlsof' -Status "Listing $root"
        if (Test-Path -LiteralPath $root -PathType Leaf) { $files.Add((Resolve-Path -LiteralPath $root).ProviderPath); continue }
        if (-not (Test-Path -LiteralPath $root)) { Warn "$root does not exist"; continue }
        foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue)) {
            if ($files.Count -ge $MaxFiles) { $truncated = $true; break }
            $files.Add($f.FullName)
        }
    }

    $sum.Add('')
    $sum.Add('##### Processes holding files open under -Path #####')
    $sum.Add((Fmt '  Checked {0} files under {1}{2}.' $files.Count ($Path -join ', ') $(if ($truncated) { " (stopped at -MaxFiles $MaxFiles)" } else { '' })))
    if ($rmOk -and $files.Count -gt 0) {
        $byPid = @{}      # pid -> holder
        $exact = @{}      # pid -> list of files (non-database holders only)
        $batch = 100
        for ($i = 0; $i -lt $files.Count; $i += $batch) {
            Write-Progress -Activity 'pt-winlsof' -Status (Fmt 'Checking files {0} of {1}' $i $files.Count) -PercentComplete (100 * $i / $files.Count)
            $chunk = $files.GetRange($i, [math]::Min($batch, $files.Count - $i)).ToArray()
            $holders = @()
            try { $holders = Get-Holders $chunk } catch { Warn "batch at file ${i}: $($_.Exception.Message)"; continue }
            $others = $false
            foreach ($h in $holders) {
                $byPid[$h.Pid] = $h
                if (-not (& $isDb $h.Pid)) { $others = $true }
            }
            if (-not $others) { continue }
            foreach ($f in $chunk) {
                $hs = @()
                try { $hs = Get-Holders @($f) } catch { continue }
                foreach ($h in $hs) {
                    if (& $isDb $h.Pid) { continue }
                    if (-not $exact.ContainsKey($h.Pid)) { $exact[$h.Pid] = New-Object System.Collections.Generic.List[string] }
                    $exact[$h.Pid].Add($f)
                    $lsof.Add((Fmt '{0,-20} {1,7} {2,-5} {3}' (Name-Of $h.Pid) $h.Pid 'REG' $f))
                }
            }
        }
        if ($byPid.Count -eq 0) {
            $sum.Add('  No process holds any of these files open.')
        } else {
            $sum.Add((Fmt '  {0,7}  {1,-24} {2,-20} {3}' 'PID' 'PROCESS' 'SERVICE' 'FILES (non-database holders only)'))
            foreach ($h in ($byPid.Values | Sort-Object Pid)) {
                $n = if ($exact.ContainsKey($h.Pid)) { $exact[$h.Pid].Count } elseif (& $isDb $h.Pid) { 'database process' } else { '?' }
                $sum.Add((Fmt '  {0,7}  {1,-24} {2,-20} {3}' $h.Pid (Name-Of $h.Pid) $h.Service $n))
            }
            foreach ($procId in ($exact.Keys | Sort-Object)) {
                $sum.Add('')
                $sum.Add((Fmt '  {0} ({1}) holds:' (Name-Of $procId) $procId))
                foreach ($f in ($exact[$procId] | Select-Object -First 20)) { $sum.Add("    $f") }
                if ($exact[$procId].Count -gt 20) { $sum.Add("    ... $($exact[$procId].Count - 20) more, see the lsof file") }
            }
        }
    }
}

# --- Modules and sockets of the database processes ------------------------
$sysRoot = $env:SystemRoot.ToLowerInvariant()
$procs = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
$sum.Add('')
$sum.Add((Fmt '##### Modules loaded in {0} ({1} processes) #####' ($ProcessName -join ', ') $procs.Count))
$mods = @{}
$denied = 0
foreach ($p in $procs) {
    Write-Progress -Activity 'pt-winlsof' -Status "Modules of $($p.ProcessName) $($p.Id)"
    $appDir = $null
    try { $appDir = (Split-Path -Parent $p.Path).ToLowerInvariant() } catch { }
    $ml = $null
    try { $ml = @($p.Modules) } catch { $denied++; continue }
    foreach ($m in $ml) {
        $file = [string]$m.FileName
        $lsof.Add((Fmt '{0,-20} {1,7} {2,-5} {3}' $p.ProcessName $p.Id 'DLL' $file))
        $k = $file.ToLowerInvariant()
        if (-not $mods.ContainsKey($k)) {
            $kind = if ($k.StartsWith($sysRoot)) { 'windows' } elseif ($appDir -and $k.StartsWith($appDir)) { 'application' } else { 'third-party' }
            $vi = $m.FileVersionInfo
            $mods[$k] = [pscustomobject]@{ File = $file; Kind = $kind; Company = [string]$vi.CompanyName; Product = [string]$vi.ProductName; Version = [string]$vi.FileVersion; Count = 0 }
        }
        $mods[$k].Count++
    }
}
if ($denied -gt 0) { $sum.Add("  Modules of $denied processes could not be read (run as Administrator).") }
$third = @($mods.Values | Where-Object { $_.Kind -eq 'third-party' } | Sort-Object File)
$sum.Add((Fmt '  {0} distinct modules: {1} from Windows, {2} from the application directory, {3} third-party.' $mods.Count `
    @($mods.Values | Where-Object { $_.Kind -eq 'windows' }).Count @($mods.Values | Where-Object { $_.Kind -eq 'application' }).Count $third.Count))
if ($third.Count -gt 0) {
    $sum.Add('  Third-party modules (outside Windows and the application directory). Security products that inject')
    $sum.Add('  into database processes appear here; extensions installed elsewhere too:')
    foreach ($m in $third) { $sum.Add((Fmt '    {0}  [{1}; {2} {3}; in {4} processes]' $m.File $m.Company $m.Product $m.Version $m.Count)) }
}

$sum.Add('')
$sum.Add('##### TCP sockets of those processes #####')
try {
    $pids = @($procs | ForEach-Object { $_.Id })
    $conns = @(Get-NetTCPConnection -ErrorAction Stop | Where-Object { $pids -contains [int]$_.OwningProcess })
    foreach ($c in $conns) {
        $lsof.Add((Fmt '{0,-20} {1,7} {2,-5} TCP {3}:{4}->{5}:{6} ({7})' (Name-Of ([int]$c.OwningProcess)) $c.OwningProcess 'IPv4' $c.LocalAddress $c.LocalPort $c.RemoteAddress $c.RemotePort $c.State))
    }
    foreach ($g in ($conns | Group-Object State | Sort-Object Count -Descending)) { $sum.Add((Fmt '  {0,7}  {1}' $g.Count $g.Name)) }
    if ($conns.Count -eq 0) { $sum.Add('  none') }
} catch { Warn "Get-NetTCPConnection: $($_.Exception.Message)" }

if ($script:Warnings.Count -gt 0) {
    $sum.Add('')
    $sum.Add('##### Collection warnings #####')
    foreach ($w in $script:Warnings) { $sum.Add("  $w") }
}
Write-Utf8 'lsof' $lsof
Write-Utf8 'lsof-summary.txt' $sum
Write-Progress -Activity 'pt-winlsof' -Completed
"pt-winlsof.ps1 wrote lsof and lsof-summary.txt to $Dest"
