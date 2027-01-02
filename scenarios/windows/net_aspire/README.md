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

### Private MSBuild packet batching experiment (N1X only)

Use the existing prepared OS-volume layout, B compiler payload, `illink_analyzers=new`,
one compiler, stock protection and thread pool, `global:trace=0`, no tracing tools,
no Roslyn log and no binlog. `msbuild_batch=off` keeps the original scenario.
Both explicit budgets (`0` and `65536`) use **the same** private SDK and `-mt:false`
for clean, restore and build. The latter selects worker processes, not task hosts.
Do not use the stock SDK as the zero-budget arm.

The first row stages a physical SDK copy in `ipc-dotnet-07751a59` under the workload
root and checks both DLLs before reuse. The system SDK is not patched. A distinct
handshake salt and private dotnet path isolate node reuse. The experimental
`ipc\Microsoft.Build.dll` is Release net11.0 IL, built with SDK 11.0.101 from
`dotnet/msbuild` v18.12.2 (`9912e17e`), local source commit `977f04275fdbb453281116177b49b21e92b3105f`.
It adapts `b6ae1552` to read the budget once per connection without replacing
`Microsoft.Build.Framework.dll`. The output SHA-256 and MVID are pinned in
`net_aspire_ipc.ps1`. This is a lab build, not a servicing binary.

| Phase | Additional parameters | Rows |
|---|---|---|
| Count only | `factorial=profile ipc_counts=1 loops=3` | 0, 65536 |
| Time only | `factorial=timing loops=6` | 0, 65536, 65536, 0 |
| CPU only | `factorial=profile cpu_account=1 loops=3` | 0, 65536, 65536, 0 |

Prefix each parameter with `net_aspire:`. Discard loop 1 per row. Check identities,
diagnostics and output parity before timing. `ipc\summary.ndjson` records the budget
and verified worker IDs; `.worker` receipts contain the actual budget and module MVID.
Only count rows create a build-scoped marker and `.counts` per worker connection:
log frames, control frames, framed bytes, successful writes, written bytes, log writes,
shutdown frames. The counts exclude handshakes, the reverse direction, clean and restore.
Compare frames/write and bytes/write, not just writes. Changes in the emitted event mix
or serialized sizes are not themselves savings. Do not time the counter or CPU runs.

### Private prototype overlays (N1X only)

`net_aspire:proto_overlay=off` (default) preserves the original behavior, including the
external B payload for IPC. For the bundled prototypes, select `roslyn_variant=A` instead,
keep `msbuild_batch=65536` fixed, and use the same prepared drive, pinned ILLink flavor
and protection setting throughout each ABBA block. No file under `downloads\net_aspire`
is needed. Only the private SDK is modified, never the installed SDK.

| `proto_overlay` pair | Files replaced in addition to the private `Microsoft.Build.dll` |
|---|---|
| `roslyn_base`, `roslyn_opt` | `Roslyn\bincore\Microsoft.CodeAnalysis.dll` and `Roslyn\bincore\VBCSCompiler.dll` |
| `sdk_base`, `sdk_opt` | `Microsoft.Build.Tasks.Core.dll` and `Microsoft.NET.HostModel.dll`; stock compiler |
| `all_base`, `all_opt` | Both pairs, matched by suffix |

Each arm uses its own `ipc-dotnet-<overlay>` directory for run and teardown. The directory
isolates the Roslyn pipe; `hobl-aspire-<overlay>` isolates MSBuild nodes. Leave
`SharedCompilationId` unset. SHA-256 checks cover the uploaded files, staged copy and
cache. Check `protoOverlay`, `protoSha256` and `compilerSha256` in each factorial row.
Keep `factorial=timing` separate from `factorial=profile cpu_account=1`. Use
`defender_exclusion=0` or `1` consistently; the latter temporarily excludes the private
SDK, not the installed SDK, along with the workload source, packages and TEMP.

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
