# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows

<#
.SYNOPSIS
    Run every pt-windows tool on a Windows host and check its output.

.DESCRIPTION
    The GitHub Actions workflow runs this script on Windows runners, with the
    PostgreSQL service that the runner image ships. You can also run it on any
    test machine with PostgreSQL installed.

    For each tool it checks that:

      - the script parses in the PowerShell that runs it
      - -Help prints the synopsis (a broken help block prints only the syntax)
      - -Version prints the version
      - a short run exits with code 0, within a time limit
      - the expected files exist and are not empty
      - output files are UTF-8 without BOM, with LF line endings

    pg_gather output is checked for the COPY headers that the import needs.

    The results go to the console, to <Dest>\ci-results.md and, on GitHub
    Actions, to the job summary. The script exits 1 when a required check
    fails.

.PARAMETER Dest
    Directory for all tool output. Default .\ci-out

.PARAMETER Psql
    Full path to psql.exe. Default: $env:PGBIN\psql.exe, then PATH.

.PARAMETER PgPort
    PostgreSQL port. Default 5432.

.PARAMETER Skip
    Tool names to skip, for example pt-wintcpdump.ps1.

.EXAMPLE
    $env:PGPASSWORD = 'secret'; .\tests\Invoke-CITest.ps1 -Dest C:\ci-out
#>
[CmdletBinding()]
param(
    [string]$Dest = '.\ci-out',
    [string]$Psql,
    [int]$PgPort = 5432,
    [string[]]$Skip = @()
)

$ErrorActionPreference = 'Stop'
$Root  = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Dest  = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dest)
$Shell = (Get-Process -Id $PID).Path
$Skip  = @($Skip | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
New-Item -ItemType Directory -Path $Dest -Force | Out-Null

if (-not $Psql) {
    if ($env:PGBIN -and (Test-Path (Join-Path $env:PGBIN 'psql.exe'))) { $Psql = Join-Path $env:PGBIN 'psql.exe' }
    else { $c = Get-Command psql.exe -ErrorAction SilentlyContinue; if ($c) { $Psql = $c.Source } }
}

$Results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$tool, [string]$check, [bool]$ok, [string]$detail, [bool]$required = $true) {
    $status = if ($ok) { 'PASS' } elseif ($required) { 'FAIL' } else { 'WARN' }
    $Results.Add([pscustomobject]@{ Tool = $tool; Check = $check; Status = $status; Detail = $detail })
    $color = @{ PASS = 'Green'; FAIL = 'Red'; WARN = 'Yellow' }[$status]
    Write-Host ("[{0}] {1}: {2} {3}" -f $status, $tool, $check, $detail) -ForegroundColor $color
}

function Quote-Arg([string]$a) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }

# Runs a tool in a child process, as a user would with powershell -File.
function Invoke-Tool([string]$script, [string[]]$argv, [int]$timeoutSec, [string]$logName) {
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote-Arg (Join-Path $Root $script))) + @($argv | ForEach-Object { Quote-Arg $_ })
    $out = Join-Path $Dest "$logName.stdout.txt"
    $err = Join-Path $Dest "$logName.stderr.txt"
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $Shell -ArgumentList ($all -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    # Windows PowerShell 5.1 reports no ExitCode unless the handle is opened while the process runs.
    $null = $p.Handle
    $done = $p.WaitForExit($timeoutSec * 1000)
    if (-not $done) { try { $p.Kill() } catch { } }
    [pscustomobject]@{
        Done    = $done
        Code    = if ($done) { $p.ExitCode } else { -1 }
        Seconds = [math]::Round($clock.Elapsed.TotalSeconds)
        Stdout  = if (Test-Path $out) { [IO.File]::ReadAllText($out) } else { '' }
        Stderr  = if (Test-Path $err) { [IO.File]::ReadAllText($err) } else { '' }
    }
}

# UTF-8 without BOM and LF only: what the tools promise, so files read well on Linux.
function Test-TextFile([string]$tool, [string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    $name = $path.Substring($Dest.Length).TrimStart('\')
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        Add-Result $tool "encoding $name" $false 'starts with a UTF-8 BOM'; return
    }
    if ($bytes.Length -ge 2 -and (($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) -or ($bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF))) {
        Add-Result $tool "encoding $name" $false 'is UTF-16'; return
    }
    $cr = 0; foreach ($b in $bytes) { if ($b -eq 13) { $cr++ } }
    if ($cr -gt 0) { Add-Result $tool "line endings $name" $false "$cr CR bytes (CRLF)"; return }
    try { $null = (New-Object Text.UTF8Encoding($false, $true)).GetString($bytes) }
    catch { Add-Result $tool "encoding $name" $false 'is not valid UTF-8'; return }
}

function Test-Files([string]$tool, [string]$dir, [string[]]$files, [bool]$required = $true) {
    foreach ($f in $files) {
        $p = Join-Path $dir $f
        $hit = @(Get-ChildItem -Path $p -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 })
        Add-Result $tool "file $f" ($hit.Count -gt 0) $(if ($hit.Count -gt 0) { '{0:N0} bytes' -f $hit[0].Length } else { "missing or empty in $dir" }) $required
    }
}

# ###########################################################################
# Static checks, for every script
# ###########################################################################

$scripts = @(Get-ChildItem -Path $Root -Filter 'pt-*.ps1' | Sort-Object Name)
Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)), $([Environment]::OSVersion.VersionString), $($scripts.Count) scripts"
foreach ($s in $scripts) {
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$tokens, [ref]$errors)
    Add-Result $s.Name 'parse' ($errors.Count -eq 0) (($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')

    $help = Get-Help $s.FullName
    $syn = ([string]$help.Synopsis).Trim()
    Add-Result $s.Name 'help synopsis' ($syn -and -not $syn.StartsWith($s.Name)) $(if ($syn.StartsWith($s.Name)) { 'help block not recognized, Get-Help shows the syntax only' } else { '' })

    $first = (Get-Content -LiteralPath $s.FullName -TotalCount 1)
    Add-Result $s.Name 'license header' ($first -match 'SPDX-License-Identifier: Apache-2.0') ''

    $v = Invoke-Tool $s.Name @('-Version') 60 "$($s.BaseName)-version"
    Add-Result $s.Name '-Version' ($v.Code -eq 0 -and $v.Stdout -match '\d+\.\d+\.\d+') ($v.Stdout.Trim() + ' ' + $v.Stderr.Trim())
}

# ###########################################################################
# Functional runs
# ###########################################################################

$pgArgs = @()
if ($Psql) { $pgArgs = @('-Psql', $Psql) }
Write-Host "psql: $(if ($Psql) { $Psql } else { 'not found' }), PGPASSWORD set: $([bool]$env:PGPASSWORD)"

# Each case: script, arguments, time limit, files to expect, and whether a
# failure fails the build.
$cases = @(
    @{ S = 'pt-summary.ps1';    A = @('-Sleep', '2', '-SaveSamples', "$Dest\pt-summary\samples", '-OutFile', "$Dest\pt-summary\pt-summary.out"); T = 300
       D = "$Dest\pt-summary"; F = @('pt-summary.out'); R = $true }
    @{ S = 'pt-winstat.ps1';    A = @('-Dest', "$Dest\pt-winstat", '-Count', '10', '-TopDelay', '2'); T = 180
       D = "$Dest\pt-winstat"; F = @('vmstat', 'mpstat', 'iostat', 'pidstat', 'pidstat_d', 'top'); R = $true }
    @{ S = 'pt-winevents.ps1';  A = @('-Dest', "$Dest\pt-winevents", '-Days', '2'); T = 600
       D = "$Dest\pt-winevents"; F = @('eventlog-System.txt', 'eventlog-Application.txt', 'eventlog-summary.txt', 'eventlog.csv'); R = $true }
    @{ S = 'pt-winconfig.ps1';  A = @('-Dest', "$Dest\pt-winconfig"); T = 300
       D = "$Dest\pt-winconfig"; F = @('sysctl', 'df', 'mount', 'lsblk', 'swapon', 'services', 'hotfixes'); R = $true }
    @{ S = 'pt-winnet.ps1';     A = @('-Dest', "$Dest\pt-winnet", '-Port', "$PgPort"); T = 180
       D = "$Dest\pt-winnet"; F = @('netstat', 'netstat_s', 'ss', 'net-summary.txt'); R = $true }
    @{ S = 'pt-winlsof.ps1';    A = @('-Dest', "$Dest\pt-winlsof", '-Path', $(if ($env:PGDATA) { $env:PGDATA } else { $env:TEMP }), '-MaxFiles', '5000'); T = 600
       D = "$Dest\pt-winlsof"; F = @('lsof', 'lsof-summary.txt'); R = $true }
    @{ S = 'pt-wincrash.ps1';   A = @('-Dest', "$Dest\pt-wincrash", '-Days', '7'); T = 180
       D = "$Dest\pt-wincrash"; F = @('crash-summary.txt'); R = $true }
    @{ S = 'pt-pg-summary.ps1'; A = @('-Dest', "$Dest\pt-pg-summary", '-PgPort', "$PgPort", '-Sleep', '2') + $pgArgs; T = 300
       D = "$Dest\pt-pg-summary"; F = @('pt-pg-summary.txt', '*\pg_settings.txt', '*\pg_controldata.txt'); R = $true }
    @{ S = 'pt-pg-collect.ps1'; A = @('-Dest', "$Dest\pt-pg-collect", '-Count', '10', '-Days', '1', '-PgPort', "$PgPort") + $pgArgs; T = 1200
       D = "$Dest\pt-pg-collect"; F = @('pt-collected-*.zip', "$env:COMPUTERNAME\out-postgres.tsv", "$env:COMPUTERNAME\vmstat", "$env:COMPUTERNAME\pt-summary.out", "$env:COMPUTERNAME\pg-summary\pt-pg-summary.txt"); R = $true }
    @{ S = 'pt-winstalk.ps1';   A = @('-Dest', "$Dest\pt-winstalk", '-CollectNow', '-RunTime', '10', '-PgPort', "$PgPort") + $pgArgs; T = 900
       D = "$Dest\pt-winstalk"; F = @('pt-winstalk.log', '*\vmstat', '*\pg_stat_activity', '*\net\net-summary.txt'); R = $true }
    @{ S = 'pt-winperf.ps1';    A = @('-Dest', "$Dest\pt-winperf", '-Mode', 'cpu', '-Duration', '10'); T = 600
       D = "$Dest\pt-winperf"; F = @('wpr-cpu.etl'); R = $true }
    # pktmon does not see loopback traffic, so the capture uses HTTPS to the
    # internet: port 443, with requests made while it runs.
    @{ S = 'pt-wintcpdump.ps1'; A = @('-Dest', "$Dest\pt-wintcpdump", '-Duration', '15', '-Port', '443'); T = 300
       D = "$Dest\pt-wintcpdump"; F = @('capture.pcapng'); R = $true }
)

foreach ($c in $cases) {
    if ($Skip -contains $c.S) { Add-Result $c.S 'run' $true 'skipped (-Skip)' $false; continue }
    Write-Host ''
    Write-Host "=== $($c.S) $($c.A -join ' ')"
    # Some traffic on the PostgreSQL port while the samplers run.
    $load = $null
    if ($c.S -eq 'pt-wintcpdump.ps1') {
        $web = 'Start-Sleep 4; 1..6 | ForEach-Object { try { $null = Invoke-WebRequest https://github.com -UseBasicParsing -TimeoutSec 5 } catch { }; Start-Sleep 1 }'
        $load = Start-Process -FilePath $Shell -ArgumentList "-NoProfile -Command `"$web`"" -NoNewWindow -PassThru
    } elseif ($Psql -and $c.S -eq 'pt-winstalk.ps1') {
        $load = Start-Process -FilePath $Psql -ArgumentList "-X -w -h localhost -p $PgPort -U postgres -d postgres -c `"select pg_sleep(1), count(*) from pg_class`" -c `"select pg_sleep(5)`"" -NoNewWindow -PassThru
    }
    $r = Invoke-Tool $c.S $c.A $c.T $c.S.Replace('.ps1', '')
    if ($load) { $null = $load.WaitForExit(30000) }
    $detail = "exit code $($r.Code), $($r.Seconds) s"
    if (-not $r.Done) { $detail = "timed out after $($c.T) s" }
    $ok = $r.Done -and $r.Code -eq 0
    if (-not $ok) { $detail += '. ' + (($r.Stderr + ' ' + $r.Stdout).Trim() -replace '\s+', ' ').Substring(0, [math]::Min(400, (($r.Stderr + ' ' + $r.Stdout).Trim() -replace '\s+', ' ').Length)) }
    Add-Result $c.S 'run' $ok $detail $c.R
    if (Test-Path $c.D) { Test-Files $c.S $c.D $c.F $c.R }
    elseif ($ok) { Add-Result $c.S 'output dir' $false "missing: $($c.D)" $c.R }
}

# ###########################################################################
# Content checks
# ###########################################################################

# Encoding and line endings of every text file the tools wrote. Binary and
# third-party formats are excluded: etl, pcapng, zip, evtx, dumps, and the
# stdout/stderr captures of this script.
#
# Copies of the customer's own files keep their bytes: PostgreSQL logs and
# configuration files, pgbouncer.ini, and the stdout/stderr captures of child
# processes. wpr writes symbol files into <trace>.etl.NGENPDB.
$binary = '\.(etl|pcapng|zip|evtx|dmp|wer|pdb|stdout|stderr|stdout\.txt|stderr\.txt|conf|ini)$'
$copies = '\.NGENPDB\\|\\log\\|\\pg_log\\|\\pgbouncer\\'
foreach ($f in @(Get-ChildItem -Path $Dest -Recurse -File | Where-Object { $_.Name -notmatch $binary -and $_.FullName -notmatch $copies -and $_.Length -gt 0 })) {
    $tool = ($f.FullName.Substring($Dest.Length).TrimStart('\') -split '\\')[0]
    # gather.sql is downloaded as is; pt-summary.ps1's samples are its own format.
    if ($f.Name -eq 'gather.sql') { continue }
    Test-TextFile $tool $f.FullName
}

# pg_gather: the import needs the COPY headers written by \echo.
$tsv = Join-Path $Dest "pt-pg-collect\$env:COMPUTERNAME\out-postgres.tsv"
if (Test-Path $tsv) {
    $t = [IO.File]::ReadAllText($tsv)
    Add-Result 'pt-pg-collect.ps1' 'pg_gather COPY headers' ($t -match '(?m)^COPY pg_srvr' -and $t -match '(?m)^COPY pg_get_activity') 'needed by the pg_gather import'
    Add-Result 'pt-pg-collect.ps1' 'pg_gather end marker' ($t -match 'pg_gather_end') ''
}

# pt-wintcpdump: the capture has packets, not only the pcapng header.
$tl = Join-Path $Dest 'pt-wintcpdump\pt-wintcpdump.log'
if (Test-Path $tl) {
    $m = [regex]::Match([IO.File]::ReadAllText($tl), 'Packets total:\s*(\d+)')
    $n = if ($m.Success) { [int]$m.Groups[1].Value } else { 0 }
    Add-Result 'pt-wintcpdump.ps1' 'packets captured' ($n -gt 0) "$n packets on port 443"
}

# pt-pg-summary: the SQL sections ran, so the connection worked.
$pgs = Join-Path $Dest 'pt-pg-summary\pt-pg-summary.txt'
if (Test-Path $pgs) {
    $t = [IO.File]::ReadAllText($pgs)
    foreach ($sec in @('Cluster Information', 'Databases', 'Settings changed')) {
        Add-Result 'pt-pg-summary.ps1' "section $sec" ($t -match [regex]::Escape($sec)) ''
    }
    Add-Result 'pt-pg-summary.ps1' 'no psql errors' ($t -notmatch 'psql: error|FATAL:') ''
}

# pt-winstat: the samplers produced the requested number of lines.
$vm = Join-Path $Dest 'pt-winstat\vmstat'
if (Test-Path $vm) {
    $rows = @(Get-Content $vm | Where-Object { $_ -match '^\s*\d' }).Count
    Add-Result 'pt-winstat.ps1' 'vmstat samples' ($rows -ge 9) "$rows data rows for -Count 10"
}

# ###########################################################################
# Report
# ###########################################################################

$fail = @($Results | Where-Object Status -eq 'FAIL')
$warn = @($Results | Where-Object Status -eq 'WARN')
$md = New-Object System.Collections.Generic.List[string]
$md.Add("## pt-windows test on $([Environment]::OSVersion.VersionString), PowerShell $($PSVersionTable.PSVersion)")
$md.Add('')
$md.Add("$(@($Results | Where-Object Status -eq 'PASS').Count) passed, $($fail.Count) failed, $($warn.Count) warnings.")
$md.Add('')
$md.Add('| Status | Tool | Check | Detail |')
$md.Add('|---|---|---|---|')
foreach ($r in ($Results | Sort-Object @{ e = { @{ FAIL = 0; WARN = 1; PASS = 2 }[$_.Status] } }, Tool)) {
    $md.Add("| $($r.Status) | $($r.Tool) | $($r.Check) | $(($r.Detail -replace '\|', '/') -replace '\r?\n', ' ') |")
}
[IO.File]::WriteAllText((Join-Path $Dest 'ci-results.md'), (([string[]]$md) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
if ($env:GITHUB_STEP_SUMMARY) { [IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, ($md -join "`n") + "`n", (New-Object Text.UTF8Encoding $false)) }

Write-Host ''
Write-Host "$($Results.Count) checks: $($fail.Count) failed, $($warn.Count) warnings. Details in $(Join-Path $Dest 'ci-results.md')"
if ($fail.Count -gt 0) { exit 1 }
exit 0
