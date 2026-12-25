# Windows data collection for Percona Support

[![windows](https://github.com/zelmario/pt-windows/actions/workflows/windows.yml/badge.svg)](https://github.com/zelmario/pt-windows/actions/workflows/windows.yml)

When a customer runs MySQL, PostgreSQL or MongoDB on Windows, the first questions are the usual ones: how much memory, what disks, is the write cache on, what is the power plan, is antivirus scanning the data directory, and what did the host do during the slow minute. On Linux, Support gets all of that from `pt-summary`, `vmstat`, `iostat`, `mpstat`, `pidstat` and `top`. On Windows, none of those exist, and the customer collects screenshots of Task Manager.

This repository ports that data collection to Windows. Each tool writes the same format as its Linux counterpart, so you read the output the way you read a Linux case.

| Tool | Linux equivalent | Status |
|---|---|---|
| [`pt-summary.ps1`](#pt-summaryps1) | [pt-summary](https://docs.percona.com/percona-toolkit/pt-summary.html) | Windows 11 as a standard user; [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winstat.ps1`](#pt-winstatps1) | `vmstat`, `mpstat -P ALL`, `iostat -dx`, `pidstat`, `pidstat -d`, `top -b` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winevents.ps1`](#other-tools) | `dmesg`, `journalctl` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winconfig.ps1`](#other-tools) | `sysctl -a`, `df`, `mount`, `lsblk`, `swapon` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-pg-summary.ps1`](#other-tools) | [pt-pg-summary](https://docs.percona.com/percona-toolkit/pt-pg-summary.html) | [CI](#tests): Windows Server 2022 (PostgreSQL 14) and 2025 (PostgreSQL 17) |
| [`pt-winnet.ps1`](#other-tools) | `netstat`, `ss` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winlsof.ps1`](#other-tools) | `lsof` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-wintcpdump.ps1`](#other-tools) | `tcpdump` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winperf.ps1`](#other-tools) | `perf record`, `strace` | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-wincrash.ps1`](#other-tools) | core dumps, `gdb`, pt-pmp | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-winstalk.ps1`](#other-tools) | [pt-stalk](https://docs.percona.com/percona-toolkit/pt-stalk.html) | [CI](#tests): Windows Server 2022 and 2025 |
| [`pt-pg-collect.ps1`](#the-full-postgresql-recipe) | The PostgreSQL data collection recipe, including pg_gather | [CI](#tests): Windows Server 2022 and 2025 |

Every tool is a single PowerShell script with the same rules as `pt-summary.ps1`: it runs on Windows PowerShell 5.1 with no modules to install, writes UTF-8 text that you can read on Linux, uses names that are the same in every Windows language, and is read-only unless a switch says otherwise. Copy the `.ps1` file to the server and run it.

Planned tools are listed in [ROADMAP.md](ROADMAP.md).

# Quick start: collect everything

Open **PowerShell as Administrator** on the database server, paste this line, and press Enter:

```powershell
irm https://raw.githubusercontent.com/zelmario/pt-windows/main/collect.ps1 | iex
```

[`collect.ps1`](collect.ps1) downloads the tools to `%TEMP%\pt-windows`, runs all of them, and leaves one zip file in `C:\temp\for_percona`. When it finds a PostgreSQL instance, it asks once for the `postgres` password. Without one, it collects operating system data only. Send `C:\temp\for_percona\pt-collected-<host>-<timestamp>.zip` to Percona Support.

It is one line on purpose. Some consoles paste several lines in the wrong order, and then nothing works.

To change an option, such as the port or the databases for pg_gather, use this form. The options are those of [`pt-pg-collect.ps1`](#the-full-postgresql-recipe):

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/zelmario/pt-windows/main/collect.ps1))) -PgPort 5433 -Databases appdb,sales
```

On Windows Server 2016 and older Windows 10 builds, GitHub may refuse the download until TLS 1.2 is enabled. Paste this line first:

```powershell
[Net.ServicePointManager]::SecurityProtocol = 'Tls12'
```

Without internet access on the server, download the [zip of the repository](https://github.com/zelmario/pt-windows/archive/refs/heads/main.zip) on another machine, copy it to the server, extract it, and double-click `pt-collect.bat` (or right-click it and choose **Run as administrator**).

# pt-summary.ps1

`pt-summary.ps1` is a port of [pt-summary](https://docs.percona.com/percona-toolkit/pt-summary.html) from Percona Toolkit to Windows. It prints the same sections in the same layout.

## Requirements

- Windows Server 2016 or later, or Windows 10 or later.
- Windows PowerShell 5.1 (built in). PowerShell 7 also works.
- No modules to install. The script is read-only.

Run it as **Administrator** for the complete report. As a standard user, it still runs, and it marks the values it cannot read (write cache, Defender exclusions, memory compression, Lock Pages in Memory) as unknown.

## Usage

Run it from an elevated PowerShell prompt:

```
PS C:\> powershell -ExecutionPolicy Bypass -File .\pt-summary.ps1
```

To send the data to Support, save the samples and the report in one directory:

```
PS C:\> .\pt-summary.ps1 -SaveSamples C:\temp\pts -OutFile C:\temp\pts\pt-summary.txt
```

Use `-OutFile` instead of `>`. In Windows PowerShell 5.1, `>` writes UTF-16, and `grep` and `less` do not handle it well. `-OutFile` writes UTF-8.

To rebuild the report later from the saved samples, without touching the server:

```
PS C:\> .\pt-summary.ps1 -ReadSamples C:\temp\pts
```

`-ReadSamples` does not collect anything, so it also runs with `pwsh` on Linux or macOS.

### Options

| Option | pt-summary equivalent | Description |
|---|---|---|
| `-Sleep <n>` | `--sleep` | Seconds of performance counter samples for the vmstat section. Default 5. `0` skips it. |
| `-SaveSamples <dir>` | `--save-samples` | Save the collected data as `pt-summary-samples.json`. |
| `-ReadSamples <dir>` | `--read-samples` | Create the report from saved samples. |
| `-OutFile <file>` | | Also write the report to a UTF-8 file. |
| `-NoSummarizeMounts` | `--no-summarize-mounts` | Skip mounted filesystems. |
| `-NoSummarizeNetwork` | `--no-summarize-network` | Skip network configuration, statistics and connections. |
| `-NoSummarizeProcesses` | `--no-summarize-processes` | Skip top processes and the vmstat samples. |
| `-Verbose` | | Print how long each collection step takes, on stderr. |
| `-Version`, `-Help` | `--version`, `--help` | |

A run takes about 25 seconds with the default `-Sleep 5`, and about 13 seconds with `-Sleep 0 -NoSummarizeProcesses`.

## What the report contains

Sections that exist on both platforms keep their pt-summary name and format. Sections that only make sense on Linux are replaced by the Windows setting that answers the same question.

| pt-summary (Linux) | pt-summary.ps1 (Windows) | Source |
|---|---|---|
| Header: Date, Hostname, Uptime, System, Release, Kernel | Same, plus BIOS, domain role and power plan | `Win32_OperatingSystem`, `Win32_ComputerSystem`, `Win32_BIOS`, `powercfg` |
| SELinux | Defender real-time protection, exclusions, installed antivirus | `Get-MpComputerStatus`, `Get-MpPreference`, `SecurityCenter2` |
| Virtualized | VMware, Hyper-V, Azure, KVM, Xen, EC2, GCE, VirtualBox, or the Hyper-V root partition | SMBIOS strings, Azure asset tag, `HypervisorPresent` |
| Processor (`/proc/cpuinfo`, dmidecode caches) | Same fields and cache table | `Win32_Processor`, `Win32_CacheMemory` |
| Memory (`free`, NUMA, dmidecode DIMMs) | Free, standby (file cache), modified (dirty), commit charge, kernel pools, page files, NUMA nodes, DIMMs | Raw `PerfOS_Memory` counters, `Win32_PageFileUsage`, `Win32_PhysicalMemory` |
| Mounted Filesystems | Volumes, including mount folders and network drives, with cluster size (`bs=`) | `Win32_Volume`, `Win32_LogicalDisk` |
| Disk Schedulers And Queue Size | Disks And Write Cache: bus, media type, sector sizes, write cache, power protection, health | `MSFT_PhysicalDisk`, `Get-StorageAdvancedProperty` |
| Disk Partitioning (`fdisk`) | Partitions with offset alignment (1M, 64K, 4K or NO) | `MSFT_Disk`, `MSFT_Partition` |
| LVM Volumes / Volume Groups | Storage Spaces Virtual Disks / Pools | `MSFT_VirtualDisk`, `MSFT_StoragePool` |
| RAID Controller | Storage controllers, plus raw output of `storcli`, `perccli`, `ssacli` or `arcconf` when found in `PATH` | `Win32_SCSIController`, `Win32_IDEController` |
| Network Config (FIN timeout, port range) | TIME_WAIT, dynamic port range, auto-tuning, congestion provider | `Tcpip\Parameters` registry, `Get-NetTCPSetting` |
| Interface Statistics, Network Devices | Same, fuzzy rounded, plus MTU and link status | `Get-NetAdapterStatistics`, `Get-NetAdapter` |
| Network Connections (`netstat`) | Same four tables, and the owning process for listening ports | `Get-NetTCPConnection` |
| Top Processes (`top`) | %CPU over the sampling window, working set, private bytes, handles, threads | Raw `PerfProc_Process` counters |
| Notable Processes (sshd, OOM -17) | Database and exporter processes (mysqld, mariadbd, mongod, postgres, sqlservr, pmm-agent and others), and their services with start mode and account | `Win32_Process`, `Win32_Service` |
| vmstat | Processor queue, disk queue, available memory, paging, disk kB/s, interrupts, context switches, CPU | Raw `PerfOS_*` and `PerfDisk_PhysicalDisk` counters |
| Memory management (THP) | Memory compression, page combining, `LargeSystemCache`, Lock Pages in Memory holders | `Get-MMAgent`, registry, `secedit` |

Anything that fails to collect is listed under **Collection Warnings** at the end of the report, instead of stopping the run.

### Why raw performance counters

`Get-Counter` takes counter paths such as `\Processor(_Total)\% Idle Time`, and those paths are translated on non-English Windows. A script that uses them fails on a Spanish or German server. The `Win32_PerfRawData_*` CIM classes have the same names in every language, so the script reads two raw samples and computes rates itself. Numbers are also formatted with the invariant culture, so a `es-ES` server prints `31.5G`, not `31,5G`.

# pt-winstat.ps1

The Linux data collection for a performance case runs six samplers for a minute:

```
vmstat 1 60;  mpstat -u -P ALL 1 60;  iostat -dx 1 60
pidstat 1 60; pidstat -d 1 60;        top -b -c -n 24 -d 5
```

`pt-winstat.ps1` reads the raw performance counters once per interval and writes the same six files, `vmstat`, `mpstat`, `iostat`, `pidstat`, `pidstat_d` and `top`, with the Linux column names wherever Windows has an equivalent counter. Each file starts with a sysstat-style banner with the host name and CPU count, and a comment line that explains the Windows-specific columns.

It has the same requirements as `pt-summary.ps1`: PowerShell 5.1, no modules, read-only, and raw `Win32_PerfRawData_*` classes so it works on non-English Windows.

## Usage

Run it from an elevated PowerShell prompt, so the USER column is complete:

```
PS C:\> powershell -ExecutionPolicy Bypass -File .\pt-winstat.ps1 -Dest C:\temp\pt
pt-winstat.ps1 wrote vmstat, mpstat, iostat, pidstat, pidstat_d, top to C:\temp\pt
```

The default run takes 60 seconds. To watch a longer window with fewer files, for example one hour every 5 seconds:

```
PS C:\> .\pt-winstat.ps1 -Dest C:\temp\pt -Interval 5 -Count 720 -Tools vmstat,iostat
```

| Option | Description |
|---|---|
| `-Dest <dir>` | Output directory. Default `.\pt-winstat-<host>-<timestamp>`. |
| `-Interval <n>` | Seconds between samples. Default 1. |
| `-Count <n>` | Rows per tool. Default 60. |
| `-TopDelay <n>` | Seconds between `top` snapshots. Default 5. CPU usage is averaged over the delay, like `top -d`. |
| `-Tools <list>` | Any of `vmstat`, `mpstat`, `iostat`, `pidstat`, `pidstat_d`, `top`. Default all. |
| `-CommandLine` | Show full command lines in `top`, like `top -c`. Off by default, because command lines can contain passwords. |

`pt-winstat.log` in the same directory records the host, the parameters and any collection warnings.

## How the columns map

| File | Columns | Windows source |
|---|---|---|
| `vmstat` | `r` processor queue, `dq` disk queue, `avail`, `free`, `standby`, `modif`, `commit` (MB), `%pf` page file used, `pi`/`po`/`pf` pages in, out and faults per second, `bi`/`bo` disk kB/s, `in`, `cs`, `us sy hi si id` | `PerfOS_System`, `PerfOS_Memory`, `PerfOS_PagingFile`, `PerfDisk_PhysicalDisk`, `Counters_ProcessorInformation` |
| `mpstat` | `%usr %sys %irq %soft %idle intr/s %maxfreq` per logical CPU, and an `Average:` block | `Counters_ProcessorInformation` |
| `iostat` | `r/s rkB/s r_await rareq-sz w/s wkB/s w_await wareq-sz aqu-sz qlen %util` per physical disk | `PerfDisk_PhysicalDisk` |
| `pidstat` | `%usr %system %CPU` for processes with CPU activity, and an `Average:` block | `PerfProc_Process` |
| `pidstat_d` | `kB_rd/s kB_wr/s rd_op/s wr_op/s kB_oth/s` for processes with I/O activity | `PerfProc_Process` |
| `top` | Header with uptime, CPU, memory lists and commit, then every process with `%CPU %MEM WS PRIV HANDLES THR TIME+` | All of the above, plus `Win32_Process` for the path |

A few Linux concepts have no Windows counter, and the tool says so instead of printing zeros:

- **No iowait or steal.** Windows does not account time waiting for I/O as a CPU state. Use `aqu-sz` and `r_await`/`w_await` in `iostat` instead.
- **`%irq` and `%soft` are interrupt and DPC time.** Windows counts both inside privileged time, so `%sys` here is privileged time minus both, as on Linux.
- **No request merging.** There is no `rrqm/s` or `wrqm/s`.
- **Process I/O is not only disk I/O.** `pidstat_d` uses the process I/O counters, which include file reads served from cache, network and device I/O.

Rates come from each counter's own timestamps, so a sample that starts late does not inflate or deflate the numbers. Late samples are counted in `pt-winstat.log`.

# The full PostgreSQL recipe

Support usually asks for the same set on every PostgreSQL case. On Windows, one command collects it. Copy `pt-collect.bat` and all the `.ps1` files to one directory on the server, open a command prompt as Administrator, and run:

```
C:\pt> pt-collect.bat --out C:\temp\for_percona --ask-password --databases appdb
```

You can also right-click `pt-collect.bat` and choose **Run as administrator**: it writes to `C:\temp\for_percona` by default and keeps the window open at the end. `pt-collect.bat --help` lists the options (`--port`, `--user`, `--seconds`, `--days`, `--perf`, `--tcpdump`, `--no-pg`). The batch file only translates the options and runs `pt-pg-collect.ps1`, which you can also call directly:

```
PS C:\pt> powershell -ExecutionPolicy Bypass -File .\pt-pg-collect.ps1 -Out C:\temp\for_percona -AskPassword -Databases appdb
```

It runs `pt-winstat.ps1` for 60 seconds in the background, then `pt-summary.ps1`, `pt-winconfig.ps1`, `pt-winevents.ps1` (7 days), `pt-winnet.ps1`, `pt-wincrash.ps1`, `pt-pg-summary.ps1` and [pg_gather](https://github.com/percona/support-snippets/tree/master/postgresql/pg_gather). The result is one zip file, `<out>\pt-collected-<host>-<timestamp>.zip`, ready to attach to the case. `--perf` and `--tcpdump` add a CPU trace and a packet capture taken during the same 60 seconds; they are off by default because they add large files.

pg_gather downloads `gather.sql` from GitHub. On a server without internet access, copy the file and pass `-GatherSql C:\path\gather.sql`. The `out-<db>.tsv` files have LF line endings, so the usual pg_gather import works on Linux unchanged.

# Other tools

Each script documents itself: run it with `-Help`. A short guide:

| Script | Typical run | Output |
|---|---|---|
| `pt-winevents.ps1` | `.\pt-winevents.ps1 -Dest C:\temp\pt -Days 7` | System and Application logs as text and CSV, a summary of reboots, service failures, crashes, low memory (event 2004), disk errors and PostgreSQL events, and whether the log still covers the window |
| `pt-winconfig.ps1` | `.\pt-winconfig.ps1 -Dest C:\temp\pt` | `sysctl` (registry), `df`, `mount`, `lsblk`, `swapon`, `power`, `boot`, `net`, `time`, `fsutil`, `services`, `hotfixes` |
| `pt-pg-summary.ps1` | `.\pt-pg-summary.ps1 -Dest C:\temp\pt -AskPassword` | Every PostgreSQL instance found from services, processes and the registry: configuration files (passwords redacted), `pg_controldata`, latest logs, Windows checks (antivirus exclusions, Lock Pages in Memory vs `huge_pages`, desktop heap, orphaned processes), and the pt-pg-summary SQL sections |
| `pt-winnet.ps1` | `.\pt-winnet.ps1 -Dest C:\temp\pt -Port 5432` | `netstat -ano`, `netstat -s`, an `ss`-style table with process names, and a summary by state, port, client and process, with ephemeral port usage |
| `pt-winlsof.ps1` | `.\pt-winlsof.ps1 -Dest C:\temp\pt -Path D:\pgdata` | Processes other than PostgreSQL that hold PGDATA files open (Restart Manager API), third-party DLLs loaded in `postgres.exe`, sockets |
| `pt-wintcpdump.ps1` | `.\pt-wintcpdump.ps1 -Dest C:\temp\pt -Duration 60` | `capture.pcapng` from `pktmon`, for `tcpdump -r` or Wireshark. Administrator |
| `pt-winperf.ps1` | `.\pt-winperf.ps1 -Dest C:\temp\pt -Mode cpu` | A `wpr` trace (`.etl`) with CPU stacks (`-Mode cpu`) or file, disk and registry I/O (`-Mode io`), for Windows Performance Analyzer. Administrator |
| `pt-wincrash.ps1` | `.\pt-wincrash.ps1 -Dest C:\temp\pt` | WER crash reports with faulting module and exception code, LocalDumps and kernel dump settings, existing dumps. `-EnableLocalDumps` prepares for the next crash; `-DumpProcessName postgres` writes dumps now |

# Tests

Every push runs [`tests/Invoke-CITest.ps1`](tests/Invoke-CITest.ps1) on GitHub's Windows Server 2022 and 2025 runners, with Windows PowerShell 5.1 and PowerShell 7, against the PostgreSQL service of the runner image. It runs each tool, checks exit codes, expected files, UTF-8 without BOM and LF line endings, and that the pg_gather output has the `COPY` headers the import needs. The collected files are kept as a build artifact for 14 days, so you can read exactly what a customer would send. PSScriptAnalyzer runs on every push too.

You can run the same test on your own Windows machine with PostgreSQL:

```
PS C:\pt-windows> $env:PGPASSWORD = '...'; .\tests\Invoke-CITest.ps1 -Dest C:\temp\ci-out
```

# Privacy and feedback

## Privacy

Like pt-summary, the reports include the hostname, serial number, process names and remote IP addresses of open connections. Command lines are not collected unless you pass `-CommandLine` to `pt-winstat.ps1`, because they can contain passwords. Review the output files and `pt-summary-samples.json` before you attach them to a ticket.

## Limitations

- `pt-summary.ps1` runs on Windows 11 Pro 26H2 as a standard user, and as Administrator on Windows Server 2022 and 2025 in CI.
- Windows reports `CurrentClockSpeed` from SMBIOS, which is often the base clock, not the current frequency.
- `UsedRSS` is the sum of working sets, so shared pages are counted more than once, as on Linux.
- The CI runs on clean GitHub runners with one PostgreSQL instance and little load. Busy servers, several instances, pgbouncer, and non-English Windows still need testing on real hosts.
- On hosts with more than 64 logical CPUs, `mpstat` labels CPUs as `group,cpu` (for example `1,3`), as Windows does.

## Feedback

Reports from real servers are the most useful input, especially from Windows Server, hosts with a RAID controller, and multi-socket NUMA machines. If a section is wrong or missing, open an issue with the report attached.

Reference: [pt-summary documentation](https://docs.percona.com/percona-toolkit/pt-summary.html).

## License

Apache License 2.0. See [LICENSE](LICENSE). Contributions are welcome under the same license.
