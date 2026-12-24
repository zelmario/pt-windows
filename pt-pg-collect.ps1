# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Collect the standard PostgreSQL support data set on a Windows host with one
    command, and pack it into a zip file for the support case.

.DESCRIPTION
    On Linux, Support asks for pt-summary, vmstat, mpstat, iostat, pidstat,
    top, dmesg, sysctl, df, mount, lsblk and pg_gather. pt-pg-collect.ps1 runs
    the Windows equivalents, which must be in the same directory:

      pt-winstat.ps1     vmstat, mpstat, iostat, pidstat, pidstat_d, top,
                         for -Count seconds, in the background
      pt-summary.ps1     pt-summary.out and saved samples
      pt-winevents.ps1   dmesg / journalctl: Event Log for the last -Days days
      pt-winconfig.ps1   sysctl, df, mount, lsblk, swapon and more
      pt-pg-summary.ps1  instances, configuration, logs, Windows checks, SQL
      pt-winnet.ps1      netstat and ss
      pt-wincrash.ps1    crash reports and dump settings (read-only)
      pg_gather          gather.sql through psql.exe, one out-<db>.tsv per database

    With -CollectPerf and -CollectTcpdump, pt-winperf.ps1 and pt-wintcpdump.ps1
    run next to pt-winstat.ps1, for the same -Count seconds. They are off by
    default because they need Administrator and add large files.

    Everything goes to <Dest>\<hostname>, and then into
    <Dest>\pt-collected-<hostname>-<timestamp>.zip.

    The tool never prompts for a password unless you pass -AskPassword. You
    can also set PGPASSWORD or use pgpass.conf. pg_gather works best as a
    superuser or a user with pg_monitor.

    Run it as Administrator for the complete data set.

.PARAMETER Dest
    Base directory. Default C:\pt\collected. -Out is an alias.

.PARAMETER Count
    Seconds of vmstat/iostat/top style samples. Default 60.

.PARAMETER Days
    Days of Event Log to export. Default 7.

.PARAMETER PgHost
    PostgreSQL host. Default localhost.

.PARAMETER PgPort
    PostgreSQL port. Default 5432.

.PARAMETER PgUser
    PostgreSQL user. Default postgres.

.PARAMETER Databases
    Databases to run pg_gather against. Default postgres.

.PARAMETER AskPassword
    Prompt once for the password and pass it to every psql call of this run.

.PARAMETER Psql
    Full path to psql.exe. Default: from PATH, then the newest under
    C:\Program Files\PostgreSQL.

.PARAMETER GatherSql
    Path to a local gather.sql, for servers without internet access. By
    default the latest version is downloaded from the Percona support-snippets
    repository.

.PARAMETER NoPg
    Collect only operating system data.

.PARAMETER NoZip
    Leave the files in the directory, without creating the zip.

.PARAMETER CollectPerf
    Also record a CPU trace with pt-winperf.ps1 while the samplers run
    (Administrator, wpr.exe). Adds a large .etl file.

.PARAMETER CollectTcpdump
    Also capture packets on -PgPort with pt-wintcpdump.ps1 while the samplers
    run (Administrator, pktmon). Keeps 128 bytes per packet.

.PARAMETER Version
    Print the tool's version and exit.

.PARAMETER Help
    Print help and exit.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\pt-pg-collect.ps1 -AskPassword -Databases appdb

.EXAMPLE
    .\pt-pg-collect.ps1 -Dest D:\support -PgPort 5433 -GatherSql C:\tools\gather.sql
#>
[CmdletBinding()]
param(
    [Alias('Out')][string]$Dest = 'C:\pt\collected',
    [ValidateRange(5, 3600)][int]$Count = 60,
    [ValidateRange(1, 3650)][int]$Days = 7,
    [string]$PgHost = 'localhost',
    [int]$PgPort = 5432,
    [string]$PgUser = 'postgres',
    [string[]]$Databases = @('postgres'),
    [switch]$AskPassword,
    [string]$Psql,
    [string]$GatherSql,
    [switch]$NoPg,
    [switch]$NoZip,
    [switch]$CollectPerf,
    [switch]$CollectTcpdump,
    [switch]$Version,
    [switch]$Help
)

$ToolVersion = '0.1.0'
if ([Console]::IsOutputRedirected) { $ProgressPreference = 'SilentlyContinue' }
$script:Inv  = [Globalization.CultureInfo]::InvariantCulture
$GatherUrl   = 'https://raw.githubusercontent.com/percona/support-snippets/master/postgresql/pg_gather/gather.sql'

if ($Help)    { Get-Help $MyInvocation.MyCommand.Path -Detailed; exit 0 }
if ($Version) { "pt-pg-collect.ps1 $ToolVersion"; exit 0 }
if ($PSVersionTable.PSEdition -eq 'Core' -and -not $IsWindows) {
    Write-Error 'pt-pg-collect.ps1 requires Windows.'; exit 1
}

$Databases = @($Databases | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

function Fmt {
    $f = [string]$args[0]
    $rest = New-Object 'object[]' ($args.Count - 1)
    for ($i = 1; $i -lt $args.Count; $i++) { $rest[$i - 1] = $args[$i] }
    [string]::Format($script:Inv, $f, $rest)
}

$start = Get-Date
$Base = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
$Out  = Join-Path $Base $env:COMPUTERNAME
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$script:LogFile = Join-Path $Out 'pt-pg-collect.log'
$script:Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Shell = (Get-Process -Id $PID).Path

function Log([string]$msg) {
    $line = Fmt '{0:yyyy-MM-dd HH:mm:ss} {1}' (Get-Date) $msg
    Write-Host $line
    [IO.File]::AppendAllText($script:LogFile, $line + "`n", (New-Object Text.UTF8Encoding $false))
}

function Quote-Arg([string]$a) { '"' + ($a -replace '"', '\"') + '"' }

function Get-ToolPath([string]$script) {
    $p = Join-Path $script:Here $script
    if (Test-Path -LiteralPath $p) { return $p }
    Log "  $script not found next to pt-pg-collect.ps1, skipped"
    $null
}

# Runs a sibling script in its own process and waits, or returns the process
# when -NoWait is given. Output goes to <name>.stdout / .stderr in $Out.
function Run-Tool([string]$script, [string[]]$argv, [switch]$NoWait) {
    $path = Get-ToolPath $script
    if (-not $path) { return $null }
    $name = [IO.Path]::GetFileNameWithoutExtension($script)
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote-Arg $path)) + @($argv | ForEach-Object { if ($_ -match '\s') { Quote-Arg $_ } else { $_ } })
    $p = Start-Process -FilePath $script:Shell -ArgumentList ($all -join ' ') -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $Out "$name.stdout") -RedirectStandardError (Join-Path $Out "$name.stderr")
    # Windows PowerShell 5.1 reports no ExitCode unless the handle is opened while the process runs.
    $null = $p.Handle
    if ($NoWait) { return $p }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $p.WaitForExit()
    Log (Fmt '  {0} finished in {1:0}s, exit code {2}' $script $clock.Elapsed.TotalSeconds $p.ExitCode)
    $null
}

function Find-Psql {
    if ($Psql) { return $Psql }
    $c = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $cand = @(Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\psql.exe' -ErrorAction SilentlyContinue |
        Sort-Object { [double](($_.FullName -split '\\')[-3] -replace '[^\d.]', '') } -Descending)
    if ($cand.Count -gt 0) { return $cand[0].FullName }
    $null
}

# psql on Windows writes text files with CRLF line endings. COPY output escapes
# carriage returns inside data as \r, so every CRLF is a line ending and can be
# turned into LF, the format pg_gather's report expects. Streams, so large
# files do not need to fit in memory.
function Convert-ToLf([string]$path) {
    $tmp = "$path.lf"
    $in = [IO.File]::OpenRead($path)
    $outS = [IO.File]::Create($tmp)
    try {
        $buf = New-Object byte[] 1048576
        $pendingCr = $false
        while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
            $ms = New-Object IO.MemoryStream
            for ($i = 0; $i -lt $n; $i++) {
                $b = $buf[$i]
                if ($pendingCr) {
                    if ($b -ne 10) { $ms.WriteByte(13) }
                    $pendingCr = $false
                }
                if ($b -eq 13) { $pendingCr = $true; continue }
                $ms.WriteByte($b)
            }
            $ms.WriteTo($outS)
        }
        if ($pendingCr) { $outS.WriteByte(13) }
    } finally { $in.Dispose(); $outS.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# ###########################################################################
# Main
# ###########################################################################

$savedPw = $env:PGPASSWORD
try {
    Log "pt-pg-collect.ps1 $ToolVersion on $env:COMPUTERNAME, output $Out"
    if ($AskPassword -and -not $NoPg) {
        $sec = Read-Host -AsSecureString "Password for $PgUser"
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }

    # 1. Samplers in the background, as the Linux recipe runs vmstat & etc.
    Log "Starting pt-winstat.ps1 for $Count seconds in the background"
    $stat = Run-Tool 'pt-winstat.ps1' @('-Dest', $Out, '-Interval', '1', '-Count', [string]$Count) -NoWait
    $extra = @()
    if ($CollectPerf) {
        Log "Starting pt-winperf.ps1 (CPU trace) for $Count seconds in the background"
        $extra += Run-Tool 'pt-winperf.ps1' @('-Dest', (Join-Path $Out 'perf'), '-Mode', 'cpu', '-Duration', [string]$Count) -NoWait
    }
    if ($CollectTcpdump) {
        Log "Starting pt-wintcpdump.ps1 on port $PgPort for $Count seconds in the background"
        $extra += Run-Tool 'pt-wintcpdump.ps1' @('-Dest', (Join-Path $Out 'tcpdump'), '-Duration', [string]$Count, '-Port', [string]$PgPort) -NoWait
    }

    # 2. Host configuration and history.
    Log 'Running pt-summary.ps1'
    Run-Tool 'pt-summary.ps1' @('-SaveSamples', (Join-Path $Out 'samples'), '-OutFile', (Join-Path $Out 'pt-summary.out'))
    Log 'Running pt-winconfig.ps1 (sysctl, df, mount, lsblk)'
    Run-Tool 'pt-winconfig.ps1' @('-Dest', $Out)
    Log "Running pt-winevents.ps1 (dmesg) for the last $Days days"
    Run-Tool 'pt-winevents.ps1' @('-Dest', (Join-Path $Out 'events'), '-Days', [string]$Days)
    Log 'Running pt-winnet.ps1 (netstat)'
    Run-Tool 'pt-winnet.ps1' @('-Dest', (Join-Path $Out 'net'), '-Port', [string]$PgPort)
    Log 'Running pt-wincrash.ps1 (crash reports, read-only)'
    Run-Tool 'pt-wincrash.ps1' @('-Dest', (Join-Path $Out 'crash'))

    # 3. PostgreSQL.
    if (-not $NoPg) {
        Log 'Running pt-pg-summary.ps1'
        $pgArgs = @('-Dest', (Join-Path $Out 'pg-summary'), '-PgHost', $PgHost, '-PgPort', [string]$PgPort, '-PgUser', $PgUser, '-PgDatabase', $Databases[0])
        if ($Psql) { $pgArgs += @('-Psql', $Psql) }
        Run-Tool 'pt-pg-summary.ps1' $pgArgs

        $psqlExe = Find-Psql
        if (-not $psqlExe) {
            Log 'psql.exe not found: pg_gather skipped. Use -Psql.'
        } else {
            $sql = $GatherSql
            if (-not $sql) {
                $sql = Join-Path $Out 'gather.sql'
                try {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $GatherUrl -OutFile $sql -UseBasicParsing -ErrorAction Stop
                    Log "Downloaded gather.sql from $GatherUrl"
                } catch {
                    Log "Cannot download gather.sql ($($_.Exception.Message)). Download it on another machine and pass -GatherSql."
                    $sql = $null
                }
            }
            if ($sql) {
                $env:PGCONNECT_TIMEOUT = '10'
                foreach ($db in $Databases) {
                    $tsv = Join-Path $Out "out-$($db -replace '[\\/:*?"<>|\s]', '_').tsv"
                    Log "Running pg_gather against $db (takes 20 seconds or more)"
                    # gather.sql writes the COPY headers with \echo, which goes to
                    # stdout and not to psql -o, so stdout must be the file. The >
                    # operator of PowerShell 5.1 would re-encode it as UTF-16;
                    # Start-Process hands psql the file itself, byte for byte.
                    $argv = @('-X', '-w', '-h', $PgHost, '-p', [string]$PgPort, '-U', $PgUser, '-d', $db, '-f', $sql) |
                        ForEach-Object { if ($_ -match '[\s"]') { Quote-Arg $_ } else { $_ } }
                    $p = Start-Process -FilePath $psqlExe -ArgumentList ($argv -join ' ') -NoNewWindow -Wait -PassThru `
                        -RedirectStandardOutput $tsv -RedirectStandardError "$tsv.stderr"
                    $rc = $p.ExitCode
                    $err = @()
                    if (Test-Path -LiteralPath "$tsv.stderr") {
                        $err = @(Get-Content -LiteralPath "$tsv.stderr" -ErrorAction SilentlyContinue)
                        if ($err.Count -eq 0) { Remove-Item -LiteralPath "$tsv.stderr" -ErrorAction SilentlyContinue }
                    }
                    if ((Test-Path -LiteralPath $tsv) -and (Get-Item -LiteralPath $tsv).Length -gt 0) {
                        Convert-ToLf $tsv
                        Log (Fmt '  {0}: {1:0.0} MB, psql exit code {2}{3}' (Split-Path -Leaf $tsv) ((Get-Item -LiteralPath $tsv).Length / 1MB) $rc $(if ($err.Count) { ", messages in $(Split-Path -Leaf $tsv).stderr" } else { '' }))
                    } else {
                        Log "  pg_gather produced no output for ${db}: $($err -join ' ')"
                    }
                }
            }
        }
    }

    # 4. Wait for the samplers.
    if ($stat) {
        Log 'Waiting for pt-winstat.ps1 to finish'
        $null = $stat.WaitForExit(([int]$Count + 120) * 1000)
        Log "  pt-winstat.ps1 exit code $(if ($stat.HasExited) { $stat.ExitCode } else { 'still running' })"
    }
    foreach ($p in ($extra | Where-Object { $_ })) {
        # wpr needs time after the recording to merge the trace.
        $null = $p.WaitForExit(([int]$Count + 600) * 1000)
        Log "  background tool $($p.Id) exit code $(if ($p.HasExited) { $p.ExitCode } else { 'still running' })"
    }
}
finally {
    $env:PGPASSWORD = $savedPw
}

if (-not $NoZip) {
    $zip = Join-Path $Base (Fmt 'pt-collected-{0}-{1:yyyyMMdd-HHmmss}.zip' $env:COMPUTERNAME $start)
    Log "Creating $zip"
    try {
        Compress-Archive -Path $Out -DestinationPath $zip -CompressionLevel Optimal -ErrorAction Stop
        Log (Fmt 'Done in {0:0}s. Attach {1} ({2:0.0} MB) to the support case.' ((Get-Date) - $start).TotalSeconds $zip ((Get-Item -LiteralPath $zip).Length / 1MB))
    } catch {
        Log "Compress-Archive failed: $($_.Exception.Message). Zip $Out manually."
    }
} else {
    Log (Fmt 'Done in {0:0}s. Files are in {1}.' ((Get-Date) - $start).TotalSeconds $Out)
}
