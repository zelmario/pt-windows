@echo off
rem SPDX-License-Identifier: Apache-2.0
rem Part of pt-windows: https://github.com/zelmario/pt-windows
rem
rem Runs pt-pg-collect.ps1, which collects the PostgreSQL support data set on
rem this host and packs it into one zip file. Run pt-collect.bat --help for
rem the options. No parenthesized blocks below on purpose: a path with ")" in
rem it, such as C:\Program Files (x86), would end a block early.

setlocal EnableExtensions
set "HERE=%~dp0"
set "OUT=C:\temp\for_percona"
set "ARGS="
set "RC=0"

:parse
if "%~1"=="" goto run
if /i "%~1"=="--out"          goto o_out
if /i "%~1"=="--host"         goto o_host
if /i "%~1"=="--port"         goto o_port
if /i "%~1"=="--user"         goto o_user
if /i "%~1"=="--databases"    goto o_dbs
if /i "%~1"=="--psql"         goto o_psql
if /i "%~1"=="--gather-sql"   goto o_gather
if /i "%~1"=="--seconds"      goto o_seconds
if /i "%~1"=="--days"         goto o_days
if /i "%~1"=="--ask-password" goto o_askpw
if /i "%~1"=="--perf"         goto o_perf
if /i "%~1"=="--tcpdump"      goto o_tcpdump
if /i "%~1"=="--no-pg"        goto o_nopg
if /i "%~1"=="--no-zip"       goto o_nozip
if /i "%~1"=="--help"         goto help
if /i "%~1"=="-h"             goto help
if    "%~1"=="/?"             goto help
rem Anything else goes to pt-pg-collect.ps1 unchanged, for example -PgPort 5433.
set ARGS=%ARGS% %1
shift
goto parse

:o_out
set "OUT=%~2"
shift & shift & goto parse
:o_host
set ARGS=%ARGS% -PgHost "%~2"
shift & shift & goto parse
:o_port
set ARGS=%ARGS% -PgPort %~2
shift & shift & goto parse
:o_user
set ARGS=%ARGS% -PgUser "%~2"
shift & shift & goto parse
:o_dbs
set ARGS=%ARGS% -Databases "%~2"
shift & shift & goto parse
:o_psql
set ARGS=%ARGS% -Psql "%~2"
shift & shift & goto parse
:o_gather
set ARGS=%ARGS% -GatherSql "%~2"
shift & shift & goto parse
:o_seconds
set ARGS=%ARGS% -Count %~2
shift & shift & goto parse
:o_days
set ARGS=%ARGS% -Days %~2
shift & shift & goto parse
:o_askpw
set ARGS=%ARGS% -AskPassword
shift & goto parse
:o_perf
set ARGS=%ARGS% -CollectPerf
shift & goto parse
:o_tcpdump
set ARGS=%ARGS% -CollectTcpdump
shift & goto parse
:o_nopg
set ARGS=%ARGS% -NoPg
shift & goto parse
:o_nozip
set ARGS=%ARGS% -NoZip
shift & goto parse

:help
echo Usage: pt-collect.bat [options]
echo.
echo Collects the PostgreSQL support data set on this host into one zip file.
echo Run it as Administrator for the complete set.
echo.
echo   --out DIR          where to write the files and the zip (default C:\temp\for_percona)
echo   --host HOST        PostgreSQL host (default localhost)
echo   --port PORT        PostgreSQL port (default 5432)
echo   --user USER        PostgreSQL user (default postgres)
echo   --databases LIST   databases for pg_gather, comma separated (default postgres)
echo   --ask-password     prompt once for the PostgreSQL password
echo   --psql PATH        full path to psql.exe
echo   --gather-sql PATH  local gather.sql, for servers without internet access
echo   --seconds N        seconds of vmstat/iostat/top samples (default 60)
echo   --days N           days of Event Log (default 7)
echo   --perf             also record a CPU trace (wpr)
echo   --tcpdump          also capture packets on the PostgreSQL port (pktmon)
echo   --no-pg            operating system data only
echo   --no-zip           leave the files without creating the zip
echo.
echo Example:
echo   pt-collect.bat --out C:\temp\for_percona --port 5433 --databases appdb,sales --ask-password
goto end

:run
if exist "%HERE%pt-pg-collect.ps1" goto have_script
echo pt-pg-collect.ps1 is not next to %~nx0. Copy all the pt-*.ps1 files to "%HERE%".
set "RC=2"
goto end

:have_script
net session >nul 2>&1
if not errorlevel 1 goto admin_ok
echo WARNING: not running as Administrator. Some data will be missing, such as
echo other accounts' processes and crash reports. For the complete set, right-click
echo pt-collect.bat and choose "Run as administrator".
echo.

:admin_ok
echo Collecting into "%OUT%"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%HERE%pt-pg-collect.ps1" -Dest "%OUT%" %ARGS%
set "RC=%ERRORLEVEL%"
echo.
if not "%RC%"=="0" goto failed
echo Done. Send the pt-collected-*.zip file in "%OUT%" to Percona Support.
goto end

:failed
echo pt-pg-collect.ps1 ended with exit code %RC%. See "%OUT%\%COMPUTERNAME%\pt-pg-collect.log".

:end
rem Keep the window open when the file was double-clicked from Explorer,
rem but not in CI, where cmd also runs with /c.
if defined CI goto done
echo %CMDCMDLINE% | findstr /i /c:" /c " >nul && pause
:done
endlocal & exit /b %RC%
