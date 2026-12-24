# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Collect crash evidence for database processes on Windows, and take process
    dumps on demand: the Windows equivalent of core dumps, gdb and pt-pmp.

.DESCRIPTION
    On Linux, a crashed postgres leaves a core file and gdb prints its stacks.
    On Windows, the evidence is in Windows Error Reporting (WER): crash reports
    with the faulting module and exception code, and dump files only if
    LocalDumps is configured beforehand. Most hosts do not have it configured,
    so the first crash leaves no dump.

    By default pt-wincrash.ps1 only reads, and writes crash-summary.txt with:

      - the WER service state and WER settings
      - LocalDumps configuration, global and for each process in -ProcessName
      - kernel crash dump settings (CrashControl) and existing kernel dumps
      - WER crash and hang reports of the last -Days, with faulting module,
        exception code and offset; the Report.wer files of database processes
        are copied
      - dump files in the LocalDumps folders (listed, copied with -CopyDumps)

    Changes only with an explicit switch:

      -EnableLocalDumps   Configure LocalDumps for the processes in
                          -ProcessName, so the next crash writes a dump.
      -DisableLocalDumps  Remove that configuration.

    On-demand dumps, the equivalent of gdb -p or pt-pmp:

      -DumpPid / -DumpProcessName   Write a dump of running processes with
                                    MiniDumpWriteDump (dbghelp.dll, part of
                                    Windows). If cdb.exe from Debugging Tools for
                                    Windows is in PATH, the stacks of all threads
                                    are also written as text.

    Dumps contain process memory, which can include data and passwords. Review
    them before you share them.

    Run it as Administrator: the WER folders, other accounts' processes and the
    LocalDumps registry key need it.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-wincrash-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER Days
    Report WER entries from the last N days. Default 30.

.PARAMETER ProcessName
    Executable names to focus on. Default postgres.exe, pgbouncer.exe.

.PARAMETER CopyDumps
    Copy existing dump files of those processes into -Dest.

.PARAMETER EnableLocalDumps
    Configure WER LocalDumps for each process in -ProcessName.

.PARAMETER DumpFolder
    Folder for LocalDumps. Default C:\CrashDumps. Created with -EnableLocalDumps.

.PARAMETER DumpType
    1 = minidump (stacks, small), 2 = full dump (all memory, large). Default 2.

.PARAMETER DisableLocalDumps
    Remove the LocalDumps configuration of each process in -ProcessName.

.PARAMETER DumpPid
    Process IDs to dump now.

.PARAMETER DumpProcessName
    Dump every running process with this name now, for example postgres.

.PARAMETER Full
    With -DumpPid or -DumpProcessName, include all process memory. Without it,
    the dump has thread stacks, modules and handles, enough for stack analysis.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-wincrash.ps1 -Dest C:\temp\pt

.EXAMPLE
    .\pt-wincrash.ps1 -EnableLocalDumps -DumpFolder D:\dumps

.EXAMPLE
    .\pt-wincrash.ps1 -Dest C:\temp\pt -DumpProcessName postgres
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [ValidateRange(1, 3650)][int]$Days = 30,
    [string[]]$ProcessName = @('postgres.exe', 'pgbouncer.exe'),
    [switch]$CopyDumps,
    [switch]$EnableLocalDumps,
    [string]$DumpFolder = 'C:\CrashDumps',
    [ValidateSet(1, 2)][int]$DumpType = 2,
    [switch]$DisableLocalDumps,
    [int[]]$DumpPid = @(),
    [string]$DumpProcessName,
    [switch]$Full,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-wincrash.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-wincrash.ps1 requires Windows.'; exit 1
}
if ($EnableLocalDumps -and $DisableLocalDumps) { Write-Error 'Use -EnableLocalDumps or -DisableLocalDumps, not both.'; exit 1 }

function Split-List($v) { @($v | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
$ProcessName = @(Split-List $ProcessName | ForEach-Object { if ($_ -notmatch '\.exe$') { "$_.exe" } else { $_ } })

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

function Human($bytes) {
    $b = [double]$bytes; $u = 'B', 'K', 'M', 'G', 'T'; $i = 0
    while ($b -ge 1024 -and $i -lt 4) { $b /= 1024; $i++ }
    if ($i -eq 0) { Fmt '{0:0}B' $b } else { Fmt '{0:0.0}{1}' $b $u[$i] }
}

# Not named $S: variable names are case-insensitive, and that would be Say's $s.
$script:Report = New-Object System.Collections.Generic.List[string]
function Say([string]$line) { $script:Report.Add($line) }
function Section([string]$n) { Say ''; Say "##### $n #####" }

$WerKey = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
$LdKey  = "$WerKey\LocalDumps"

function Get-Reg([string]$path) {
    try { Get-ItemProperty -LiteralPath $path -ErrorAction Stop } catch { $null }
}

# ###########################################################################
# MiniDumpWriteDump
# ###########################################################################

$dumpSource = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public static class PtDump {
    [DllImport("dbghelp.dll", SetLastError = true)]
    static extern bool MiniDumpWriteDump(IntPtr hProcess, uint processId, SafeFileHandle hFile,
        uint dumpType, IntPtr exceptionParam, IntPtr userStreamParam, IntPtr callbackParam);

    public static void Write(System.Diagnostics.Process p, string path, bool full) {
        // MiniDumpWithHandleData | MiniDumpWithUnloadedModules | MiniDumpWithThreadInfo
        // | MiniDumpWithProcessThreadData | MiniDumpWithFullMemoryInfo
        uint type = 0x4 | 0x20 | 0x1000 | 0x100 | 0x800;
        if (full) type |= 0x2;  // MiniDumpWithFullMemory
        using (var fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.None)) {
            if (!MiniDumpWriteDump(p.Handle, (uint)p.Id, fs.SafeFileHandle, type, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
    }
}
'@

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-wincrash-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$isAdmin = Test-Admin
$since = $start.AddDays(-$Days)

Say (Fmt '# pt-wincrash.ps1 {0} on {1}, {2:yyyy-MM-dd HH:mm:ss zzz}, elevated: {3}' $ToolVersion $env:COMPUTERNAME $start $isAdmin)

# --- Changes, only on request ------------------------------------------------
if ($EnableLocalDumps -or $DisableLocalDumps) {
    Section 'Configuration changes'
    if (-not $isAdmin) { Write-Error 'Changing LocalDumps requires Administrator.'; exit 1 }
    foreach ($pn in $ProcessName) {
        $k = "$LdKey\$pn"
        try {
            if ($EnableLocalDumps) {
                New-Item -ItemType Directory -Path $DumpFolder -Force | Out-Null
                New-Item -Path $k -Force | Out-Null
                New-ItemProperty -Path $k -Name DumpFolder -PropertyType ExpandString -Value $DumpFolder -Force | Out-Null
                New-ItemProperty -Path $k -Name DumpType -PropertyType DWord -Value $DumpType -Force | Out-Null
                New-ItemProperty -Path $k -Name DumpCount -PropertyType DWord -Value 5 -Force | Out-Null
                Say "  $pn`: LocalDumps enabled: DumpFolder $DumpFolder, DumpType $DumpType, DumpCount 5. Undo with -DisableLocalDumps."
            } else {
                if (Test-Path -LiteralPath $k) { Remove-Item -LiteralPath $k -Recurse -Force; Say "  $pn`: LocalDumps configuration removed." }
                else { Say "  $pn`: no LocalDumps configuration to remove." }
            }
        } catch { Say "  $pn`: ERROR $($_.Exception.Message)"; Warn "LocalDumps ${pn}: $($_.Exception.Message)" }
    }
    if ($EnableLocalDumps) {
        Say "  The service account must be able to write to $DumpFolder. Dumps of a full postgres.exe can be as large as its memory."
    }
}

# --- WER settings -------------------------------------------------------------
Section 'Windows Error Reporting'
$wersvc = Get-Service -Name WerSvc -ErrorAction SilentlyContinue
Say (Fmt '  WerSvc service: {0}, start type {1}' $(if ($wersvc) { $wersvc.Status } else { 'not found' }) $(if ($wersvc) { $wersvc.StartType } else { '-' }))
$wer = Get-Reg $WerKey
$disabled = if ($wer -and $null -ne $wer.Disabled) { [int]$wer.Disabled } else { 0 }
Say "  WER Disabled = $disabled$(if ($disabled -eq 1) { ' (crash reports are not written)' })"
$pol = Get-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Error Reporting'
if ($pol -and $null -ne $pol.Disabled) { Say "  Group Policy WER Disabled = $($pol.Disabled)" }

Section 'LocalDumps (crash dumps of applications)'
$global = Get-Reg $LdKey
if ($global -and ($global.DumpFolder -or $global.DumpType)) {
    Say (Fmt '  Global: DumpFolder {0}, DumpType {1}, DumpCount {2}' $global.DumpFolder $global.DumpType $global.DumpCount)
}
$folders = @()
foreach ($pn in $ProcessName) {
    $ld = Get-Reg "$LdKey\$pn"
    if ($ld) {
        $folder = if ($ld.DumpFolder) { [Environment]::ExpandEnvironmentVariables($ld.DumpFolder) } else { '%LOCALAPPDATA%\CrashDumps of the process account' }
        Say (Fmt '  {0}: DumpFolder {1}, DumpType {2} ({3}), DumpCount {4}' $pn $folder $ld.DumpType $(if ([int]$ld.DumpType -eq 2) { 'full' } elseif ([int]$ld.DumpType -eq 1) { 'mini' } else { 'custom' }) $ld.DumpCount)
        if ($ld.DumpFolder) { $folders += $folder }
    } elseif ($global) {
        Say "  ${pn}: uses the global LocalDumps settings"
        if ($global.DumpFolder) { $folders += [Environment]::ExpandEnvironmentVariables($global.DumpFolder) }
    } else {
        Say "  ${pn}: NOT configured. A crash leaves only a WER report, no dump. Use -EnableLocalDumps to prepare for the next crash."
    }
}
# Default LocalDumps folders of the accounts database services usually run as.
$folders += @("$env:SystemRoot\ServiceProfiles\NetworkService\AppData\Local\CrashDumps",
              "$env:SystemRoot\ServiceProfiles\LocalService\AppData\Local\CrashDumps",
              "$env:SystemRoot\System32\config\systemprofile\AppData\Local\CrashDumps")

Section 'Kernel crash dumps'
$cc = Get-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
if ($cc) {
    $types = @{ 0 = 'none'; 1 = 'complete'; 2 = 'kernel'; 3 = 'small (minidump)'; 7 = 'automatic' }
    $t = $types[[int]$cc.CrashDumpEnabled]
    Say (Fmt '  CrashDumpEnabled = {0} ({1}), DumpFile {2}, MinidumpDir {3}, AutoReboot {4}' $cc.CrashDumpEnabled $(if ($t) { $t } else { '?' }) $cc.DumpFile $cc.MinidumpDir $cc.AutoReboot)
}
$kd = @()
$mem = Join-Path $env:SystemRoot 'MEMORY.DMP'
if (Test-Path -LiteralPath $mem) { $kd += Get-Item -LiteralPath $mem -Force }
$kd += @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'Minidump') -Filter '*.dmp' -ErrorAction SilentlyContinue)
if ($kd.Count -eq 0) { Say '  No kernel dumps found (no blue screen, or dumps were removed).' }
foreach ($f in $kd) { Say (Fmt '  {0}  {1}  {2:yyyy-MM-dd HH:mm:ss}' $f.FullName (Human $f.Length) $f.LastWriteTime) }

# --- WER reports --------------------------------------------------------------
Section "Crash and hang reports since $(Fmt '{0:yyyy-MM-dd}' $since)"
$werRoots = @("$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue")
$reports = @()
foreach ($r in $werRoots) {
    if (-not (Test-Path -LiteralPath $r)) { continue }
    try { $reports += @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction Stop | Where-Object { $_.Name -match '^(AppCrash|AppHang|Critical|NonCritical|Kernel|BlueScreen|LiveKernelEvent)' -and $_.LastWriteTime -ge $since }) }
    catch { Warn "${r}: $($_.Exception.Message)$(if (-not $isAdmin) { ' (run as Administrator)' })" }
}
$rows = foreach ($d in ($reports | Sort-Object LastWriteTime)) {
    $wer = Join-Path $d.FullName 'Report.wer'
    $kv = @{}
    if (Test-Path -LiteralPath $wer) {
        foreach ($l in @(Get-Content -LiteralPath $wer -Encoding Unicode -ErrorAction SilentlyContinue)) {
            $i = $l.IndexOf('='); if ($i -gt 0) { $kv[$l.Substring(0, $i)] = $l.Substring($i + 1) }
        }
    }
    # Sig[n].Name / Sig[n].Value pairs carry the localized names and the values.
    $sig = @{}
    foreach ($k in $kv.Keys) { if ($k -match '^Sig\[(\d+)\]\.Name$') { $sig[$kv[$k]] = $kv["Sig[$($Matches[1])].Value"] } }
    $app = if ($kv['AppName']) { $kv['AppName'] } else { ($d.Name -split '_')[1] }
    [pscustomobject]@{
        Time   = $d.LastWriteTime
        Kind   = ($d.Name -split '_')[0]
        App    = $app
        Path   = $kv['AppPath']
        Module = $sig['Fault Module Name']
        Code   = $sig['Exception Code']
        Offset = $sig['Exception Offset']
        Dir    = $d.FullName
        Wer    = $wer
    }
}
$rows = @($rows)
if ($rows.Count -eq 0) { Say '  none' }
foreach ($r in $rows) {
    Say (Fmt '  {0:yyyy-MM-dd HH:mm:ss}  {1,-9} {2,-24} module {3} code {4} offset {5}' $r.Time $r.Kind $r.App $r.Module $r.Code $r.Offset)
}
$wanted = @($ProcessName | ForEach-Object { $_.ToLowerInvariant() })
$db = @($rows | Where-Object {
    $n = [IO.Path]::GetFileName([string]$_.Path)
    if (-not $n) { $n = [string]$_.App }
    $wanted -contains $n.ToLowerInvariant() })
foreach ($r in $db) {
    if (Test-Path -LiteralPath $r.Wer) {
        $dst = Join-Path $Dest ("wer\" + (Split-Path -Leaf $r.Dir) + '.wer')
        New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
        try { Copy-Item -LiteralPath $r.Wer -Destination $dst -ErrorAction Stop } catch { Warn "copy $($r.Wer): $($_.Exception.Message)" }
    }
}
if ($db.Count -gt 0) { Say "  Report.wer of $($db.Count) database process reports copied to wer\." }
Say '  Exception codes: 0xc0000005 access violation, 0xc00000fd stack overflow, 0xc0000409 stack buffer overrun (fast fail),'
Say '  0xc0000374 heap corruption, 0xc000001d illegal instruction.'

# --- Existing dump files ----------------------------------------------------
Section 'Dump files of database processes'
$dumps = @()
foreach ($f in ($folders | Select-Object -Unique)) {
    if (-not (Test-Path -LiteralPath $f)) { continue }
    $dumps += @(Get-ChildItem -LiteralPath $f -Filter '*.dmp' -ErrorAction SilentlyContinue | Where-Object {
        $n = $_.Name.ToLowerInvariant(); @($ProcessName | Where-Object { $n.StartsWith($_.ToLowerInvariant()) }).Count -gt 0 })
}
if ($dumps.Count -eq 0) { Say '  none found' }
foreach ($d in ($dumps | Sort-Object LastWriteTime)) {
    Say (Fmt '  {0}  {1}  {2:yyyy-MM-dd HH:mm:ss}' $d.FullName (Human $d.Length) $d.LastWriteTime)
    if ($CopyDumps) {
        New-Item -ItemType Directory -Path (Join-Path $Dest 'dumps') -Force | Out-Null
        try { Copy-Item -LiteralPath $d.FullName -Destination (Join-Path $Dest 'dumps') -ErrorAction Stop } catch { Warn "copy $($d.FullName): $($_.Exception.Message)" }
    }
}
if ($dumps.Count -gt 0 -and -not $CopyDumps) { Say '  Not copied. Rerun with -CopyDumps to include them (they contain process memory).' }

# --- On-demand dumps ------------------------------------------------------------
$targets = @()
foreach ($procId in $DumpPid) { $p = Get-Process -Id $procId -ErrorAction SilentlyContinue; if ($p) { $targets += $p } else { Warn "process $procId not found" } }
if ($DumpProcessName) { $targets += @(Get-Process -Name ($DumpProcessName -replace '\.exe$', '') -ErrorAction SilentlyContinue) }
if ($targets.Count -gt 0) {
    Section 'On-demand dumps'
    $ok = $true
    try { Add-Type -TypeDefinition $dumpSource -ErrorAction Stop } catch { $ok = $false; Say "  ERROR: $($_.Exception.Message)" }
    $cdb = Get-Command cdb.exe -ErrorAction SilentlyContinue
    $ddir = Join-Path $Dest 'dumps'
    New-Item -ItemType Directory -Path $ddir -Force | Out-Null
    foreach ($p in $targets) {
        if (-not $ok) { break }
        $file = Join-Path $ddir (Fmt '{0}-{1}-{2:yyyyMMdd-HHmmss}.dmp' $p.ProcessName $p.Id (Get-Date))
        try {
            [PtDump]::Write($p, $file, [bool]$Full)
            Say (Fmt '  {0} ({1}): {2}, {3}' $p.ProcessName $p.Id $file (Human (Get-Item -LiteralPath $file).Length))
            if ($cdb) {
                $stk = [IO.Path]::ChangeExtension($file, '.stacks.txt')
                $out = @(& $cdb.Source -z $file -c '~*kn 50; q' 2>&1 | ForEach-Object { "$_" })
                [IO.File]::WriteAllText($stk, (([string[]]$out) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
                Say "    stacks: $stk"
            }
        } catch { Say "  $($p.ProcessName) ($($p.Id)): ERROR $($_.Exception.Message)"; Warn "dump $($p.Id): $($_.Exception.Message)" }
    }
    if (-not $cdb) { Say '  cdb.exe not in PATH: open the dumps with WinDbg and run ~*k to see all thread stacks.' }
}

if ($script:Warnings.Count -gt 0) {
    Section 'Collection warnings'
    foreach ($w in $script:Warnings) { Say "  $w" }
}
[IO.File]::WriteAllText((Join-Path $Dest 'crash-summary.txt'), (([string[]]$script:Report) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
"pt-wincrash.ps1 wrote crash-summary.txt to $Dest"
