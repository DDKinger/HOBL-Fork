# .NET Aspire Build Workload

Builds the [.NET Aspire](https://github.com/dotnet/aspire) cloud-app orchestration stack from
source at commit `23127cfd` (Aspire 17.1 dev), which includes
[microsoft/aspire#22815](https://github.com/microsoft/aspire/pull/22815). It restores, cleans, then performs a no-restore rebuild of
`Aspire.slnx` and reports build time — a large managed (.NET / MSBuild) build workload.

## What HOBL sets up (from `net_aspire_resources/net_aspire_prep.ps1`)

- winget: .NET SDK 11.0.100, .NET SDK 10, Git
- Clones `dotnet/aspire` @ `23127cfd3d0233fb92c258e9cbbb441d6fa00364` to `<drive>\aspire`. Delete an
  existing v9.4.2 checkout there first (on macOS, `/Users/Shared/hobl_bin/aspire`); otherwise prep
  fails at checkout because the old clone does not contain this commit.

## Run it standalone (Windows)

```powershell
winget install --id Microsoft.DotNet.SDK.11 --source winget --version 11.0.100
winget install --id Microsoft.DotNet.SDK.10 --source winget
winget install --id Git.Git --source winget

git clone https://github.com/dotnet/aspire.git
cd aspire
git checkout 23127cfd3d0233fb92c258e9cbbb441d6fa00364

# Timed workload
dotnet restore Aspire.slnx
dotnet clean Aspire.slnx
dotnet build Aspire.slnx --no-restore
```

## Windows Roslyn comparison

Use `net_aspire:roslyn_variant=A`, `B` or `C`. All three run the same `net_aspire_run.ps1`
and use the installed .NET SDK 11.0.100. Only the selected variant's payload is uploaded.

| Variant | Compiler | Required file under `downloads\net_aspire` on the HOBL host |
|---|---|---|
| A (default) | Stock SDK, normal MSBuild nodes | None |
| B | Stock SDK with only `VBCSCompiler.dll` temporarily replaced; normal MSBuild nodes | `VBCSCompiler.dll` |
| C | Roslyn `643def47` with the fix, private toolset and separate MSBuild node reuse | `roslyn-main.zip` |

The payloads are lab artifacts, not part of Git. B uses the SDK `297acf93` server rebuilt
with the merged [request-read change](https://github.com/dotnet/roslyn/pull/86827).
C uses the Release `tasks\netcore` contents from the same Roslyn main revision as
[Plan 22409](https://powerlab2/plan/Scenarios?PlanID=22409), not a second SDK installation.
The wrapper checks the exact artifact hashes. A vs. B measures the single-DLL change
including the rebuild; C also changes the compiler version and loading paths.

**Use B only on an exclusively reserved DUT with SDK write access.** The wrapper stops
the SDK compiler server, backs up the DLL beside it, and restores it after the loop
block, including on build failure. If the process is forcibly interrupted, run
`net_aspire_roslyn.ps1 -Variant Recover` on the DUT before releasing it. Teardown
and the next setup also check for a pending recovery. Do not remove the backup or
the `net_aspire_roslyn.pending` marker manually.

## Lab-only drive comparison (Windows)

Use the existing `net_aspire10` DUT setup and a local fixed volume. Set `net_aspire:workload_drive=D:`
for ReFS and explicitly select the OS drive for the matched NTFS control. Empty keeps the original
checkout and user caches. No volume is provisioned or trusted by the scenario. Allow at least
20 GiB free for prep and 5 GiB for subsequent builds.

Each explicit volume gets `\hobl_workloads\net_aspire\aspire` (including `artifacts`) and separate
`cache\nuget-packages`, `cache\nuget-http-cache` and `cache\tmp` directories. SDK, runtime, user
configuration, plugin cache, browsers, HOBL scripts and results stay in their original locations.
Prep clones from the default checkout without hard links. After reformatting a volume, remove only
its `net_aspire10_drive_<letter>` prep marker and re-prep. Do not reuse an unrelated checkout.

Check `workload_drive`, `workload_filesystem`, `workload_devdrive` and `workload_disk` in the results
CSV, plus the volume, `fsutil devdrv query` and effective path lines in `hobl.log`. Keep the same
power mode and `binlog=0` on both volumes. Compare the per-loop `.trace` values within a boot.

## Roslyn request diagnostics

Set `net_aspire:roslyn_log=1` with variant A or B for a diagnostic run. The wrapper starts fresh
clients and a single compiler server per task, then reuses them across loops. `roslynlog` contains
the timestamped client/server logs and `markers.ndjson` (loop 1 is warm-up); `cpu_account` contains
the per-build CPU samples. Measure request-read latency from the client's pipe connection to the
server's `Received request`, matching by request ID and build window. Do not mix diagnostic build
times with the normal timing study. The CPU sampler is the same tool as in commit `9d2370d`.

## Lab-only combined studies

`net_aspire:vbcs_shards=4` assigns projects to four compiler pipes by stable project-name hash.
The task verifies CPU activity on all four servers and shuts down only its own named pipes. The
default is one server. `net_aspire:illink_analyzers=new` redirects only existing ILLink analyzer
inputs to the hash-checked pair described in `illink_analyzer\PROVENANCE.txt`. They are staged
under the selected package root; no installed NuGet package is modified. Both options require
the stock or server-only toolchain without request logging. Use explicit workload drives.

### Matched Roslyn x ILLink rows (Windows, SDK 11.0.100)

On an exclusively reserved DUT, set `net_aspire:factorial=timing` and the same explicit
`net_aspire:workload_drive` (OS drive) for **every** row, including stock. Cross
`net_aspire:roslyn_variant=A` or `B` with `net_aspire:illink_analyzers=default` or `new`.
Keep one server, default MSBuild pool, normal protection, no PPM tool, `roslyn_log=0` and
`binlog=0`. Use `net_aspire:loops=11`, discard loop 1, reverse the row order within the
same boot and repeat on a fresh boot. B needs the external server DLL described above.

The wrapper stops MSBuild and the compiler server at each row boundary, not between loops.
`net_aspire_factorial.ndjson` records the cell, process IDs and start times, server and
analyzer hashes, and compiler diagnostics per loop. A stale or changed process set fails
the row. Compare node counts across rows. `factorial=off` preserves ordinary routing.

Repeat all four cells separately with `net_aspire:factorial=diagnostic` for load evidence.
These builds enable `ReportAnalyzer` and detailed output; optional `binlog=1` allows
per-project inspection. `analyzerFiles` identifies files on disk; `analyzerReports`
counts compiler execution reports by assembly version, not paths or assembly references.
Diagnostic rows fail on missing or unexpected versions. Compare warnings and outputs
across cells before interpreting performance. Exclude diagnostic rows (separate
`net_aspire_factorial_diagnostic.trace`) and all failed tasks from timing.

### Matched CPU and binlog profiles

`net_aspire:factorial=profile` keeps the timing row's process and input checks without
`ReportAnalyzer` or verbose console logging. Set `net_aspire:cpu_account=1` and/or
`net_aspire:binlog=1`. Use the explicit OS drive, `roslyn_variant=B`, `illink_analyzers=new`,
one compiler server, default protection and pool, no request log. The server DLL and
exclusive-use requirements for B still apply.

The sampler covers `dotnet build` only, not clean/restore. Match `cpu_account/loopN.json`,
the role/process/sample CSVs and `cpu_account/markers.ndjson` to the recorded binlog name.
Discard loop 1, check `stop_reason`, coverage, warnings and sampling window against the
markers. Profile rows write `net_aspire_factorial_profile.trace`, not timing samples.

Optional `net_aspire:wpr_cpu=1` requires CPU accounting, at least two loops, `global:trace=0`
and no HOBL trace providers (explicitly omit `power_light` and `etl_trace`). It uses an
isolated WPR instance only around the final build. Reserve space for a multi-GB ETL and
merge time. `net_aspire_cpu_loopN.etl` contains CPU samples, CSwitch/ReadyThread stacks,
CLR threading/contended locks, rundown and phase markers. Check lost events and sampling
coverage before interpreting stacks. Exclude the WPR loop from cross-platform CPU means.
Keep binlogs and process command lines internal.

### Power comparison

For the AC-only power comparison, add the `ppm_core_parking_epp_sched` tool on top of Best
Performance. Verify `PPM VERIFIED` and `PPM RESTORE VERIFIED` in `hobl.log`. The tool tracks
scheme and overlay values separately, leaves unset overlay keys inherited, and keeps its
pending state outside the per-task results until restoration is verified.

## Notes

- On ARM64, HOBL points `DOTNET_INSTALL_DIR` at the system dotnet to avoid pulling an
  x64-only legacy runtime. If `dotnet restore` complains about an old runtime, set
  `$env:DOTNET_INSTALL_DIR="C:\Program Files\dotnet"`.
- Aspire restores only from Microsoft/dnceng NuGet feeds. Default: 4 loops.
