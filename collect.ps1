# SPDX-License-Identifier: Apache-2.0
# Part of pt-windows: https://github.com/zelmario/pt-windows
#
# One-line entry point. Paste this into PowerShell as Administrator:
#
#   irm https://raw.githubusercontent.com/zelmario/pt-windows/main/collect.ps1 | iex
#
# It downloads the latest pt-windows to %TEMP%\pt-windows, runs
# pt-pg-collect.ps1, and leaves one zip in C:\temp\for_percona.
# PostgreSQL is detected: with an instance it asks once for the password,
# without one it collects operating system data only.
#
# To pass options, for example a different port:
#
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/zelmario/pt-windows/main/collect.ps1))) -PgPort 5433
#
# Options are those of pt-pg-collect.ps1 (-Dest, -PgPort, -PgUser, -Databases,
# -Count, -Days, -NoPg, -CollectPerf, -CollectTcpdump, ...).
# Set PT_WINDOWS_SRC to a folder with the scripts to skip the download.
# No exit statements on purpose: under iex, exit would close the window.

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $zipUrl = 'https://github.com/zelmario/pt-windows/archive/refs/heads/main.zip'

    # Options for pt-pg-collect.ps1. Arrays (-Databases a,b) become one string.
    $fwd = @()
    foreach ($a in $args) {
        if ($a -is [array]) { $fwd += ($a -join ',') } else { $fwd += [string]$a }
    }
    function Test-Opt([string[]]$Names) { [bool]($fwd | Where-Object { $Names -contains $_ }) }

    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) {
        Write-Host 'WARNING: not running as Administrator. Some data will be missing.' -ForegroundColor Yellow
        Write-Host 'For the complete set, open PowerShell with "Run as administrator" and paste the line again.' -ForegroundColor Yellow
        Write-Host ''
    }

    # 1. Get the scripts.
    if ($env:PT_WINDOWS_SRC) {
        $src = $env:PT_WINDOWS_SRC
        Write-Host "Using the scripts in $src"
    } else {
        $tmp = Join-Path $env:TEMP 'pt-windows'
        $zip = "$tmp.zip"
        Write-Host "Downloading pt-windows to $tmp"
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
            Invoke-WebRequest $zipUrl -OutFile $zip -UseBasicParsing
            Expand-Archive $zip $tmp -Force
        } catch {
            Write-Host "Download failed: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "Download $zipUrl on another machine, copy it here, extract it, and run pt-collect.bat."
            return
        }
        $src = Join-Path $tmp 'pt-windows-main'
    }
    $collect = Join-Path $src 'pt-pg-collect.ps1'
    if (-not (Test-Path $collect)) {
        Write-Host "pt-pg-collect.ps1 not found in $src" -ForegroundColor Red
        return
    }

    # 2. Defaults: output folder, and PostgreSQL detection.
    if (-not (Test-Opt '-Dest', '-Out')) { $fwd = @('-Dest', 'C:\temp\for_percona') + $fwd }
    if (-not (Test-Opt '-NoPg')) {
        $pg = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
                Where-Object { $_.PathName -match 'pg_ctl|postgres' }) +
              @(Get-Process postgres -ErrorAction SilentlyContinue)
        if ($pg.Count -eq 0) {
            Write-Host 'No PostgreSQL service or process found: collecting operating system data only.'
            $fwd += '-NoPg'
        } elseif (-not $env:PGPASSWORD -and -not (Test-Opt '-AskPassword')) {
            $fwd += '-AskPassword'
        }
    }

    # 3. Run. A child process, so the scripts run under -ExecutionPolicy Bypass.
    Write-Host 'Collecting. This takes a few minutes.'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $collect @fwd
    $rc = $LASTEXITCODE
    Write-Host ''
    $lower = @($fwd | ForEach-Object { $_.ToLower() })
    $i = [array]::IndexOf($lower, '-dest')
    if ($i -lt 0) { $i = [array]::IndexOf($lower, '-out') }
    $dest = $fwd[$i + 1]
    if ($rc -eq 0) {
        Write-Host "Done. Send the pt-collected-*.zip file in $dest to Percona Support." -ForegroundColor Green
        $z = Get-ChildItem $dest -Filter 'pt-collected-*.zip' -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($z) { Write-Host $z.FullName }
    } else {
        Write-Host "pt-pg-collect.ps1 ended with exit code $rc. See $dest\$env:COMPUTERNAME\pt-pg-collect.log." -ForegroundColor Red
    }
} @args
