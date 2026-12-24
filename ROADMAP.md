# Roadmap

Percona Support is preparing for PostgreSQL on Windows. Percona plans its own Windows builds, but the first Windows ticket can arrive before Support has tools for it. The goal is a Windows equivalent for every Linux tool Support uses, so a Windows case starts with the same data as a Linux case, and nobody has to answer "we have no tools for that".

## Linux tools and their Windows equivalents

Built-in Windows components come first, because many customers cannot install software on a database server. Sysinternals tools (Process Monitor, handle, procdump) are used only when they are already in `PATH`.

| Linux | Windows | Approach | Status |
|---|---|---|---|
| pt-summary | `pt-summary.ps1` | CIM and raw counters | Tested on Windows 11, and in CI on Windows Server 2022 and 2025 |
| vmstat, mpstat, iostat, pidstat, top | `pt-winstat.ps1` | Raw performance counters | Tested in CI on Windows Server 2022 and 2025 |
| dmesg, journalctl | `pt-winevents.ps1` | Event Log as text, summary by provider and event ID | Tested in CI on Windows Server 2022 and 2025 |
| sysctl -a, df, mount, lsblk, swapon | `pt-winconfig.ps1` | Registry, CIM, powercfg, bcdedit, netsh, w32tm | Tested in CI on Windows Server 2022 and 2025 |
| pt-pg-summary | `pt-pg-summary.ps1` | Services, PGDATA, psql, Windows checks | Tested in CI on Windows Server 2022 and 2025 |
| netstat, ss | `pt-winnet.ps1` | `netstat.exe`, `Get-NetTCPConnection`, TCP counters | Tested in CI on Windows Server 2022 and 2025 |
| lsof | `pt-winlsof.ps1` | Restart Manager API (who holds a file open), sockets per process | Tested in CI on Windows Server 2022 and 2025 |
| tcpdump | `pt-wintcpdump.ps1` | `pktmon` (Windows 10 1809+, Server 2019+), exported to pcapng for tcpdump or Wireshark | Tested in CI on Windows Server 2022 and 2025 |
| perf | `pt-winperf.ps1` | `wpr.exe` CPU sampling to `.etl`, analyzed with WPA on Windows | Tested in CI on Windows Server 2022 and 2025 |
| strace | `pt-winperf.ps1` | No syscall tracer on Windows. ETW file I/O and registry profiles in `wpr`, or Process Monitor when installed | Tested in CI on Windows Server 2022 and 2025 |
| gdb, core dumps, pt-pmp | `pt-wincrash.ps1` | WER LocalDumps for `postgres.exe` (check, and configure only with an explicit switch), WER reports, `procdump` when installed | Tested in CI on Windows Server 2022 and 2025 |
| pt-stalk | `pt-winstalk.ps1` | Trigger loop that runs the tools above | Tested in CI on Windows Server 2022 and 2025 |
| pg_gather | `psql.exe` with stdout redirected by `Start-Process` | Unchanged SQL script, see item 7 | In `pt-pg-collect.ps1`, import tested, and in CI on Windows Server 2022 and 2025 |
| The full PostgreSQL recipe | `pt-pg-collect.ps1` | Runs everything and packs a zip | Tested in CI on Windows Server 2022 and 2025 |

## What PostgreSQL cases ask for

A text search over 2,901 PostgreSQL Support cases opened in 2025 and 2026 counts how many cases mention each tool. Text search matches words, so the numbers are approximate.

| Requested data | Cases | Windows equivalent |
|---|---|---|
| pg_gather | 858 | Runs as is with `psql.exe`, see item 7 |
| pt-summary | 444 | `pt-summary.ps1` |
| dmesg / journalctl | 370 / 205 | Event Log, item 3 |
| postgresql.conf / pg_hba.conf | 287 / 222 | Copied from PGDATA, item 6 |
| sysctl | 256 | Registry, `bcdedit`, `powercfg`, item 4 |
| pt-stalk | 241 | Item 9 |
| iostat / vmstat / pidstat | 239 / 237 / 227 | `pt-winstat.ps1` |
| oom / core dump / pg_controldata | 94 / 88 / 73 | Resource Exhaustion events, WER, `pg_controldata.exe`, items 3, 5 and 6 |

The few PostgreSQL on Windows cases in the history show the gaps. Customers sent `.evtx` files that nobody could open on Linux, the Windows Error Reporting folders had nothing about the incident, orphaned `postgres.exe` processes blocked the restart (`pre-existing shared memory block is still in use`), and the customer did not know what to collect beyond Task Manager.

## Items

1. **Validate `pt-summary.ps1` as Administrator and on Windows Server.** Done: Windows 11 as a standard user, and Administrator on Windows Server 2022 and 2025 in CI.
2. **`pt-winstat.ps1`: vmstat, mpstat, iostat, pidstat, pidstat -d and top.** Tested in CI on Windows Server 2022 and 2025.
3. **`pt-winevents.ps1`: Event Log export as text, replacing dmesg and journalctl.** Tested in CI on Windows Server 2022 and 2025. System and Application for the last N days, as text or CSV, never only `.evtx`. Highlight the PostgreSQL source, disk, NTFS and storport, Service Control Manager 7031 and 7034, Application Error and WER 1000 and 1001, Kernel-Power, and Resource-Exhaustion-Detector 2004 (the closest thing to the OOM killer).
4. **`pt-winconfig.ps1`: system configuration dump, replacing `sysctl -a`, df, mount and lsblk.** Tested in CI on Windows Server 2022 and 2025. Registry keys for Tcpip, Memory Management and PriorityControl, plus `bcdedit`, `powercfg /q` and page file settings.
5. **Crash data, replacing core dumps and gdb.** List WER reports for `postgres.exe`, check the `LocalDumps` configuration, and find orphaned `postgres.exe` processes. Open question: dump analysis needs WinDbg and the PDB symbols of the build the customer runs.
6. **`pt-pg-summary.ps1`: PostgreSQL instances on Windows.**
   - Detect instances from services (`pg_ctl.exe runservice -D ...`), not from hard-coded names, so it works with the EDB installer today and Percona builds later. Report version, service account and PGDATA.
   - Copy `postgresql.conf`, `postgresql.auto.conf`, `pg_hba.conf` and `pg_ident.conf`, the `pg_controldata` output and the latest logs, or the PostgreSQL Event Log entries when `log_destination = eventlog`.
   - Windows checks: antivirus exclusions for PGDATA and bin, Lock Pages in Memory for the service account (needed for `huge_pages`), NTFS cluster size, compression and encryption on PGDATA, and `postmaster.pid`.
   - pgbouncer configuration when a pgbouncer service exists.
7. **pg_gather on Windows.** Download with `Invoke-WebRequest`, find `psql.exe` under `C:\Program Files\PostgreSQL\<version>\bin`, and redirect stdout with `Start-Process -RedirectStandardOutput`. Not `psql -o`, because `gather.sql` writes its `COPY` headers with `\echo`, which goes to stdout, and the TSV without them fails to import. Not `>`, because Windows PowerShell 5.1 writes UTF-16. psql.exe writes CRLF, so the file is converted to LF; tested: the converted file is byte-identical to the Linux output and imports with 0 errors.
8. **`pt-pg-collect.ps1`: the full recipe in one command.** Runs everything above and packs the result with `Compress-Archive`, instead of `tar`.
9. **`pt-winstalk.ps1`, a pt-stalk equivalent.** Trigger-based collection. Depends on item 2.
10. **`pt-winnet.ps1`, `pt-winlsof.ps1`, `pt-wintcpdump.ps1`, `pt-winperf.ps1`.** The netstat, lsof, tcpdump, perf and strace equivalents from the table above.

## Out of scope for now

Patroni, etcd, pgBackRest and Barman have no native Windows support, and repmgr is rare on Windows. Kubernetes collection stays with `pt-k8s-debug-collector`.

## Outside the code

- **Test lab.** anydbver runs Linux containers, so the CI uses GitHub's Windows Server runners. Busy servers, several instances, pgbouncer and non-English Windows still need real hosts.
- **Distribution layout.** Paths and service names differ between the EDB installer and future Percona builds. Detection must rely on services and binaries, not names.
