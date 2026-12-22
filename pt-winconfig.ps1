# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Dump Windows system configuration, the Windows equivalent of sysctl -a,
    df, mount and lsblk for a support case.

.DESCRIPTION
    On Linux, Support asks for sysctl -a, df -h, mount and lsblk to see kernel
    settings and storage layout. pt-winconfig.ps1 writes the Windows
    equivalents, one file each:

      sysctl     registry settings that change database behavior: memory
                 management, file system, crash dumps, Windows Error Reporting,
                 TCP/IP, scheduler priority, desktop heap, code pages
      df         volumes with type, size, used, available and mount point
      mount      every mount point with file system, cluster size and flags
      lsblk      disks, partitions and volumes as a tree
      swapon     page files and their usage
      power      active power plan and all its settings (powercfg /q)
      boot       boot configuration (bcdedit, needs Administrator)
      net        TCP global settings, dynamic and excluded port ranges
      time       time synchronization status and configuration
      services   every service with state, start mode and account
      hotfixes   installed updates

    The tool is read-only. Values whose name contains "password" or "secret"
    are never written. Run it as Administrator for bcdedit, fsutil and the
    complete w32tm configuration.

.PARAMETER Dest
    Directory for the output files. Created if missing.
    Default: .\pt-winconfig-<hostname>-<yyyyMMdd-HHmmss>

.PARAMETER ServicePattern
    Regular expression for services whose command line (PathName) is listed.
    Default: postgres, pgbouncer, pgagent, patroni, etcd, pmm, mysql, mariadb, mongo.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-winconfig.ps1 -Dest C:\temp\pt
#>
[CmdletBinding()]
param(
    [string]$Dest,
    [string]$ServicePattern = 'postgres|pgbouncer|pgagent|patroni|etcd|pmm|mysql|mariadb|mongo',
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
# Progress bars of a script started by another one (output redirected) would draw on the parent's console.
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$script:Warnings = New-Object System.Collections.Generic.List[string]

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-winconfig.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-winconfig.ps1 requires Windows.'; exit 1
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

function Warn([string]$msg) { $script:Warnings.Add($msg) }

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object Security.Principal.WindowsPrincipal $id).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

function Cim([string]$class, [string]$ns = 'root/cimv2') {
    @(Get-CimInstance -ClassName $class -Namespace $ns -ErrorAction Stop)
}

function Write-Utf8([string]$name, $lines) {
    $path = Join-Path $script:DestPath $name
    $w = New-Object IO.StreamWriter($path, $false, (New-Object Text.UTF8Encoding $false))
    $w.NewLine = "`n"
    try { foreach ($l in $lines) { $w.WriteLine([string]$l) } } finally { $w.Dispose() }
}

# Runs one collector for a file. A failure becomes a line in the file and a
# warning, instead of stopping the tool.
function Collect([string]$name, [scriptblock]$sb) {
    Write-Progress -Activity 'pt-winconfig' -Status $name
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add((Fmt '# {0} on {1}, {2:yyyy-MM-dd HH:mm:ss zzz}. pt-winconfig.ps1 {3}' $name $env:COMPUTERNAME (Get-Date) $ToolVersion))
    try {
        foreach ($l in @(& $sb)) { $lines.Add([string]$l) }
    } catch {
        $msg = ($_.Exception.Message -split "`r?`n")[0].Trim()
        $lines.Add("# ERROR: $msg")
        Warn "${name}: $msg"
    }
    Write-Utf8 $name $lines
}

# Output of a native command, with a header like a shell transcript.
function Run([string]$exe, [string[]]$argv) {
    "PS> $exe $($argv -join ' ')"
    $out = @(& $exe @argv 2>&1 | ForEach-Object { "$_" })
    $out
    if ($LASTEXITCODE -ne 0) {
        $hint = if (-not $script:IsAdmin) { ' (run as Administrator)' } else { '' }
        Warn "$exe $($argv -join ' '): exit code $LASTEXITCODE$hint"
        "# exit code $LASTEXITCODE$hint"
    }
    ''
}

# 1024-based sizes, as df -h and lsblk print them.
function Human($bytes) {
    if ($null -eq $bytes) { return '-' }
    $b = [double]$bytes
    $units = 'B', 'K', 'M', 'G', 'T', 'P'
    $i = 0
    while ($b -ge 1024 -and $i -lt $units.Count - 1) { $b /= 1024; $i++ }
    if ($i -eq 0) { return Fmt '{0:0}B' $b }
    if ($b -ge 10) { Fmt '{0:0}{1}' $b $units[$i] } else { Fmt '{0:0.0}{1}' $b $units[$i] }
}

# ###########################################################################
# sysctl: registry settings
# ###########################################################################

$script:Secret = '(?i)password|secret|productid|digitalproductid'

function Format-RegValue($v, $kind) {
    switch ([string]$kind) {
        'DWord'       { return Fmt '{0} (0x{1:x})' ([uint32]$v) ([uint32]$v) }
        'QWord'       { return Fmt '{0} (0x{1:x})' ([uint64]$v) ([uint64]$v) }
        'MultiString' { return (@($v) -join ';') }
        'Binary'      {
            $bytes = [byte[]]$v
            $hex = (@($bytes | Select-Object -First 32 | ForEach-Object { $_.ToString('x2') }) -join ' ')
            if ($bytes.Count -gt 32) { $hex += " ... ($($bytes.Count) bytes)" }
            return "hex:$hex"
        }
        default       { return [string]$v }
    }
}

# Every value of a key as "path\name = value", like sysctl -a. $only limits
# the values printed; $depth controls recursion into subkeys.
function Dump-Key([string]$path, [string]$only, [int]$depth = 0) {
    $key = Get-Item -LiteralPath "Registry::$path" -ErrorAction Stop
    try {
        foreach ($n in ($key.GetValueNames() | Sort-Object)) {
            if ($n -match $script:Secret) { continue }
            if ($only -and $n -notmatch $only) { continue }
            $v = $key.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
            $label = if ($n) { $n } else { '(default)' }
            "$path\$label = $(Format-RegValue $v $key.GetValueKind($n))"
        }
        if ($depth -gt 0) {
            foreach ($sub in ($key.GetSubKeyNames() | Sort-Object)) {
                try { Dump-Key "$path\$sub" $only ($depth - 1) }
                catch { "# $path\${sub}: $($_.Exception.Message)" }
            }
        }
    } finally { $key.Close() }
}

$script:RegKeys = @(
    @{ Path = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion'; Only = '^(ProductName|DisplayVersion|ReleaseId|CurrentBuild|CurrentBuildNumber|UBR|EditionID|InstallationType|InstallDate)$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'; Depth = 1 }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\SubSystems'; Only = '^Windows$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'; Only = '^(Path|TEMP|TMP|NUMBER_OF_PROCESSORS|PROCESSOR_\w+|PG\w+)$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\PriorityControl' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\CrashControl' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Power'; Only = '^(HibernateEnabled|HiberbootEnabled|CsEnabled|PlatformAoAcOverride)$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Nls\CodePage'; Only = '^(ACP|OEMCP|MACCP)$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\Nls\Language'; Only = '^(Default|InstallLanguage)$' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'; Depth = 2 }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Services\AFD\Parameters' }
    @{ Path = 'HKLM\SYSTEM\CurrentControlSet\Services\W32Time\Parameters' }
    @{ Path = 'HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting'; Depth = 2 }
)

function Get-Sysctl {
    '# Registry values as "key\name = value". DWORDs also in hex. Notes:'
    '#   Memory Management: LargeSystemCache, PagingFiles, FeatureSettings*, PrefetchParameters.'
    '#   SubSystems\Windows: SharedSection=a,b,c sets the desktop heap. c limits how many'
    '#     processes a service can start, which caps PostgreSQL connections on Windows.'
    '#   PriorityControl\Win32PrioritySeparation: 0x26 favors foreground apps, 0x18 background services.'
    '#   FileSystem: NtfsDisableLastAccessUpdate, NtfsDisable8dot3NameCreation, LongPathsEnabled.'
    '#   Windows Error Reporting\LocalDumps: where crash dumps of a process are written, if configured.'
    '#   Nls\CodePage ACP: the ANSI code page, which affects PostgreSQL lc_messages and client encoding.'
    ''
    foreach ($k in $script:RegKeys) {
        $depth = if ($k.Depth) { [int]$k.Depth } else { 0 }
        try { Dump-Key $k.Path $k.Only $depth }
        catch { "# $($k.Path): $(($_.Exception.Message -split "`r?`n")[0])" }
    }
}

# ###########################################################################
# Storage: df, mount, lsblk, swapon
# ###########################################################################

$script:DriveType = @{ 0 = 'unknown'; 1 = 'noroot'; 2 = 'removable'; 3 = 'local'; 4 = 'network'; 5 = 'cdrom'; 6 = 'ramdisk' }

function Get-Volumes {
    $script:VolCache = if ($script:VolCache) { $script:VolCache } else { Cim Win32_Volume }
    $script:VolCache
}

function Get-Df {
    $f = '{0,-12} {1,-6} {2,6} {3,6} {4,6} {5,5} {6,-24} {7}'
    Fmt $f 'Filesystem' 'Type' 'Size' 'Used' 'Avail' 'Use%' 'Mounted on' 'Label'
    $vols = @(Get-Volumes | Where-Object { $_.Capacity } | Sort-Object Name)
    foreach ($v in $vols) {
        $size = [double]$v.Capacity; $free = [double]$v.FreeSpace
        $pct = if ($size -gt 0) { Fmt '{0:0}%' (100 * ($size - $free) / $size) } else { '-' }
        $dev = if ($v.DriveLetter) { $v.DriveLetter } else { ($v.DeviceID -replace '^\\\\\?\\Volume\{([0-9a-f]{8}).*$', 'vol{$1}') }
        Fmt $f $dev $v.FileSystem (Human $size) (Human ($size - $free)) (Human $free) $pct $v.Name $v.Label
    }
    foreach ($d in @(Cim Win32_LogicalDisk | Where-Object { $_.DriveType -eq 4 })) {
        $size = [double]$d.Size; $free = [double]$d.FreeSpace
        $pct = if ($size -gt 0) { Fmt '{0:0}%' (100 * ($size - $free) / $size) } else { '-' }
        Fmt $f $d.DeviceID $d.FileSystem (Human $size) (Human ($size - $free)) (Human $free) $pct "$($d.DeviceID)\" $d.ProviderName
    }
}

function Get-Mount {
    $vols = @{}
    foreach ($v in (Get-Volumes)) { $vols[[string]$v.DeviceID] = $v }
    '# mount point -> volume (type, cluster size, flags). Flags: compressed, dirty (chkdsk pending),'
    '# indexed (Windows Search indexing), pagefile, boot, system.'
    foreach ($mp in @(Cim Win32_MountPoint)) {
        $dir = [string]$mp.Directory -replace '^Win32_Directory.Name="(.*)"$', '$1' -replace '\\\\', '\'
        $volId = [string]$mp.Volume -replace '^Win32_Volume.DeviceID="(.*)"$', '$1' -replace '\\\\', '\'
        $v = $vols[$volId]
        if (-not $v) { "$volId on $dir"; continue }
        $flags = @()
        if ($v.Compressed) { $flags += 'compressed' }
        if ($v.DirtyBitSet) { $flags += 'dirty' }
        if ($v.IndexingEnabled) { $flags += 'indexed' }
        if ($v.PageFilePresent) { $flags += 'pagefile' }
        if ($v.BootVolume) { $flags += 'boot' }
        if ($v.SystemVolume) { $flags += 'system' }
        $type = $script:DriveType[[int]$v.DriveType]
        Fmt '{0} on {1} type {2} ({3}, bs={4}{5})' $volId $dir $v.FileSystem $type $v.BlockSize $(if ($flags) { ', ' + ($flags -join ',') } else { '' })
    }
    foreach ($d in @(Cim Win32_LogicalDisk | Where-Object { $_.DriveType -eq 4 })) {
        Fmt '{0} on {1}\ type {2} (network)' $d.ProviderName $d.DeviceID $d.FileSystem
    }
}

function Get-Lsblk {
    $ns = 'root/Microsoft/Windows/Storage'
    $disks = @(Cim MSFT_Disk $ns | Sort-Object { [int]$_.Number })
    $parts = @(Cim MSFT_Partition $ns)
    $phys = @{}
    try { foreach ($p in (Cim MSFT_PhysicalDisk $ns)) { $phys[[string]$p.DeviceId] = $p } } catch { }
    $vols = @{}
    foreach ($v in (Get-Volumes)) { $vols[([string]$v.DeviceID).ToLowerInvariant()] = $v }
    $bus = @{ 1 = 'SCSI'; 2 = 'ATAPI'; 3 = 'ATA'; 4 = '1394'; 5 = 'SSA'; 6 = 'FC'; 7 = 'USB'; 8 = 'RAID'; 9 = 'iSCSI'; 10 = 'SAS'; 11 = 'SATA'; 12 = 'SD'; 13 = 'MMC'; 15 = 'FileBacked'; 16 = 'Spaces'; 17 = 'NVMe' }
    $media = @{ 3 = 'HDD'; 4 = 'SSD'; 5 = 'SCM' }
    $f = '{0,-14} {1,7} {2,-5} {3,-6} {4,-5} {5,-6} {6,-16} {7}'
    Fmt $f 'NAME' 'SIZE' 'TYPE' 'BUS' 'MEDIA' 'FSTYPE' 'LABEL' 'MOUNTPOINTS'
    foreach ($d in $disks) {
        $pd = $phys[[string]$d.Number]
        $m = if ($pd) { $media[[int]$pd.MediaType] } else { $null }
        $b = $bus[[int]$d.BusType]
        Fmt $f "disk$($d.Number)" (Human $d.Size) 'disk' $(if ($b) { $b } else { $d.BusType }) $(if ($m) { $m } else { '-' }) '' "$($d.FriendlyName)" ''
        $dp = @($parts | Where-Object { [int]$_.DiskNumber -eq [int]$d.Number } | Sort-Object { [uint64]$_.Offset })
        for ($i = 0; $i -lt $dp.Count; $i++) {
            $p = $dp[$i]
            $branch = if ($i -eq $dp.Count - 1) { '`-' } else { '|-' }
            $vol = $null; $mounts = @()
            foreach ($ap in @($p.AccessPaths)) {
                if ($ap -match '^\\\\\?\\Volume') { $vol = $vols[$ap.ToLowerInvariant()] } else { $mounts += $ap }
            }
            $fs = if ($vol) { $vol.FileSystem } else { '' }
            $label = if ($vol) { $vol.Label } else { '' }
            Fmt $f "$branch disk$($d.Number)p$($p.PartitionNumber)" (Human $p.Size) 'part' '' '' $fs $label ($mounts -join ',')
        }
    }
}

function Get-Swapon {
    $use = @{}
    foreach ($u in @(Cim Win32_PageFileUsage)) { $use[[string]$u.Name] = $u }
    $cs = @(Cim Win32_ComputerSystem)[0]
    Fmt '# Automatic page file management: {0}' $cs.AutomaticManagedPagefile
    $f = '{0,-28} {1,8} {2,8} {3,8} {4,8} {5,8}'
    Fmt $f 'NAME' 'SIZE' 'USED' 'PEAK' 'INITIAL' 'MAXIMUM'
    $settings = @{}
    foreach ($s in @(Cim Win32_PageFileSetting)) { $settings[[string]$s.Name] = $s }
    foreach ($n in (@($use.Keys) + @($settings.Keys) | Sort-Object -Unique)) {
        $u = $use[$n]; $s = $settings[$n]
        $init = if ($s -and $s.InitialSize) { Human ([double]$s.InitialSize * 1MB) } else { 'system' }
        $max  = if ($s -and $s.MaximumSize) { Human ([double]$s.MaximumSize * 1MB) } else { 'system' }
        Fmt $f $n $(if ($u) { Human ([double]$u.AllocatedBaseSize * 1MB) } else { '-' }) $(if ($u) { Human ([double]$u.CurrentUsage * 1MB) } else { '-' }) $(if ($u) { Human ([double]$u.PeakUsage * 1MB) } else { '-' }) $init $max
    }
}

# ###########################################################################
# Services and hotfixes
# ###########################################################################

function Get-Services {
    $f = '{0,-40} {1,-8} {2,-9} {3,-28} {4}'
    Fmt $f 'NAME' 'STATE' 'START' 'ACCOUNT' 'DISPLAY NAME'
    $svc = @(Cim Win32_Service | Sort-Object Name)
    foreach ($s in $svc) { Fmt $f $s.Name $s.State $s.StartMode $s.StartName $s.DisplayName }
    $db = @($svc | Where-Object { $_.Name -match $ServicePattern -or $_.DisplayName -match $ServicePattern -or $_.PathName -match $ServicePattern })
    if ($db.Count -gt 0) {
        ''
        '# Command lines of database-related services (-ServicePattern):'
        foreach ($s in $db) { Fmt '{0}: {1}' $s.Name $s.PathName }
    }
}

function Get-Hotfixes {
    $f = '{0,-12} {1,-12} {2,-20} {3}'
    Fmt $f 'HOTFIX' 'INSTALLED' 'DESCRIPTION' 'INSTALLED BY'
    $hf = @(Cim Win32_QuickFixEngineering)
    $parsed = foreach ($h in $hf) {
        $d = $null
        # InstalledOn is a locale-formatted string; parse it with the current culture first.
        if ($h.InstalledOn) {
            $tmp = [datetime]::MinValue
            if ([datetime]::TryParse([string]$h.InstalledOn, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $d = $tmp }
            elseif ([datetime]::TryParse([string]$h.InstalledOn, $script:Inv, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $d = $tmp }
        }
        [pscustomobject]@{ Id = $h.HotFixID; Date = $d; Raw = $h.InstalledOn; Desc = $h.Description; By = $h.InstalledBy }
    }
    foreach ($h in ($parsed | Sort-Object @{e={ if ($_.Date) { $_.Date } else { [datetime]::MinValue } }})) {
        $when = if ($h.Date) { Fmt '{0:yyyy-MM-dd}' $h.Date } else { [string]$h.Raw }
        Fmt $f $h.Id $when $h.Desc $h.By
    }
}

# ###########################################################################
# Main
# ###########################################################################

$start = Get-Date
if (-not $Dest) { $Dest = Join-Path (Get-Location) (Fmt 'pt-winconfig-{0}-{1:yyyyMMdd-HHmmss}' $env:COMPUTERNAME $start) }
$Dest = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
New-Item -ItemType Directory -Path $Dest -Force | Out-Null
$script:DestPath = $Dest
$script:IsAdmin = Test-Admin

Collect 'sysctl' { Get-Sysctl }
Collect 'df' { Get-Df }
Collect 'mount' { Get-Mount }
Collect 'lsblk' { Get-Lsblk }
Collect 'swapon' { Get-Swapon }
Collect 'power' {
    Run 'powercfg.exe' @('/getactivescheme')
    Run 'powercfg.exe' @('/q')
}
Collect 'boot' {
    Run 'bcdedit.exe' @('/enum', '{current}')
}
Collect 'net' {
    Run 'netsh.exe' @('interface', 'tcp', 'show', 'global')
    Run 'netsh.exe' @('interface', 'ipv4', 'show', 'dynamicport', 'tcp')
    Run 'netsh.exe' @('interface', 'ipv6', 'show', 'dynamicport', 'tcp')
    '# Excluded port ranges are reserved (often by Hyper-V or WinNAT). A service cannot bind a port inside them, including 5432.'
    Run 'netsh.exe' @('interface', 'ipv4', 'show', 'excludedportrange', 'protocol=tcp')
}
Collect 'time' {
    Run 'w32tm.exe' @('/query', '/status')
    Run 'w32tm.exe' @('/query', '/source')
    Run 'w32tm.exe' @('/query', '/configuration')
}
Collect 'fsutil' {
    Run 'fsutil.exe' @('behavior', 'query', 'disablelastaccess')
    Run 'fsutil.exe' @('behavior', 'query', 'disable8dot3')
    Run 'fsutil.exe' @('behavior', 'query', 'disabledeletenotify')
}
Collect 'services' { Get-Services }
Collect 'hotfixes' { Get-Hotfixes }

$log = @(
    "pt-winconfig.ps1 $ToolVersion"
    (Fmt 'host {0}, elevated: {1}, {2:yyyy-MM-dd HH:mm:ss zzz}' $env:COMPUTERNAME $script:IsAdmin $start)
) + @($script:Warnings)
Write-Utf8 'pt-winconfig.log' $log
Write-Progress -Activity 'pt-winconfig' -Completed

"pt-winconfig.ps1 wrote sysctl, df, mount, lsblk, swapon, power, boot, net, time, fsutil, services, hotfixes to $Dest"
if ($script:Warnings.Count -gt 0) { "$($script:Warnings.Count) warnings, see pt-winconfig.log" }
