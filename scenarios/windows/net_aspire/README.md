# .NET Aspire Build Workload

Builds the [.NET Aspire](https://github.com/dotnet/aspire) cloud-app orchestration stack from
source (tag `v17.0.0`). It restores, cleans, then performs a no-restore rebuild of
`Aspire.slnx` and reports build time — a large managed (.NET / MSBuild) build workload.

## What HOBL sets up (from `net_aspire_resources/net_aspire_prep.ps1`)

- winget: .NET SDK 11.0.100, .NET SDK 10, Git
- Clones `dotnet/aspire` @ `v17.0.0` to `<drive>\aspire_v17` (separate from the v9.4.2 checkout in `<drive>\aspire`)

## Choose the build drive (e.g. NTFS vs ReFS)

Set `net_aspire:workload_drive=E:` (also accepts `E`, `e:` and `E:\`).
The checkout moves to `E:\aspire_v17`; NuGet packages, HTTP cache and TEMP move to `E:\aspire_cache`.
The .NET SDK stays in its system install location. Each phase logs the filesystem and Dev Drive status.
HOBL scripts, logs and results stay on the original drive; build timing is unchanged.
Prep is tracked per drive (`net_aspire17_E`). An empty value or the HOBL script drive
keeps the existing paths, caches and `net_aspire17` prep marker. macOS is unchanged.

## Run it standalone (Windows)

```powershell
winget install --id Microsoft.DotNet.SDK.11 --source winget --version 11.0.100
winget install --id Microsoft.DotNet.SDK.10 --source winget
winget install --id Git.Git --source winget

git clone https://github.com/dotnet/aspire.git aspire_v17
cd aspire_v17
git checkout v17.0.0

# Timed workload
dotnet restore Aspire.slnx
dotnet clean Aspire.slnx
dotnet build Aspire.slnx --no-restore
```

## Notes

- On ARM64, HOBL points `DOTNET_INSTALL_DIR` at the system dotnet to avoid pulling an
  x64-only legacy runtime. If `dotnet restore` complains about an old runtime, set
  `$env:DOTNET_INSTALL_DIR="C:\Program Files\dotnet"`.
- Aspire restores only from Microsoft/dnceng NuGet feeds. Default: 4 loops.
- Experiment: `net_aspire:defender_exclusion=1` temporarily excludes the Aspire checkout,
  the NuGet global-packages folder and the dotnet install from Microsoft Defender in each
  run, and removes them right after the timed build (teardown removes any left by an
  interrupted run). Requires an elevated session; paths already excluded are left unchanged.
  `defender_exclusion=2` also adds process exclusions for the active SDK's build processes
  (`dotnet.exe`, `MSBuild.exe`, `Roslyn\bincore\VBCSCompiler.exe` and `csc.exe`).
- Experiment: `net_aspire:vbcs_shards=N` spreads compilations over N compiler servers instead of one.
  `net_aspire_resources\vbcs_shards.targets` is imported into every project through
  `CustomAfterMicrosoftCommonTargets` and sets `SharedCompilationId` (the compiler server pipe name) from a
  stable hash of the project name, so each shard runs its own VBCSCompiler process. The run log records how
  many VBCSCompiler processes exist after each build. Leftover shard servers are stopped whenever the build
  servers are restarted. No re-prep needed.
- Experiment: `net_aspire:vbcs_patch=1|2` swaps in a patched SDK 11.0.100 compiler server whose
  `BuildRequest.ReadAsync` reads the whole request before parsing it (see `net_aspire_resources\vbcs_patch\README.md`):
  `1` reads into `new byte[length]`, `2` into a buffer rented from `ArrayPool<byte>.Shared`; `3` is the control, the same
  sources and build without the fix (the patched files are IL-only rebuilds while the SDK's own is ReadyToRun, so
  `3` vs `2` isolates the fix). Rows can switch between the variants directly; the SDK's original file is restored by
  the next run without the option and by teardown.
- Experiment: `net_aspire:cpu_bench=1` (and `mac_net_aspire:cpu_bench=1` on macOS) runs
  `net_aspire_resources\cpu_bench\CpuBench.dll` in each loop instead of clean/restore/build: the same IL on both
  platforms, run by the SDK's own .NET runtime. Its integer, floating-point, allocation, dictionary and in-memory
  Roslyn compilation kernels run on 1 thread, half and all logical CPUs, and print `CPUBENCH ...` lines to the run log
  (source: DevHeavyOpt `tools/dut/cpu-bench`).
- Experiment: `net_aspire:oss_bench=orleans,jellyfin` builds open-source repositories instead of Aspire, to check
  whether the patched compiler server also helps other projects. `net_aspire_resources\oss_bench\Invoke-OssBench.ps1`
  makes one private copy of the active SDK under `<drive>\hobl_bin\oss_bench\sdk\bench` (the system install is not
  modified), shallow-clones the pinned commits from `oss_bench\repos.json`, points their `global.json` at that SDK and
  restores once (falling back to Microsoft's nuget.org mirror if api.nuget.org is unreachable). Per repository it builds
  once untimed (burn-in), then runs blocks `A,B,B,A`: each block stops the copy's compiler server, switches its
  `VBCSCompiler.dll`, builds once as warm-up and `oss_bench_per_block` (default 2) times measured, each build being
  `dotnet clean` + timed `dotnet build --no-restore`; MSBuild nodes stay warm. `oss_bench_variants=A:B` (default
  `orig:pooled`) picks the servers: `orig` (the SDK's own) or a `vbcs_patch` variant (`buffered`, `pooled`, `rebuilt`),
  e.g. `rebuilt:pooled` to measure the fix alone. (Two SDK
  copies side by side are not used: SDK 11 MSBuild nodes are `MSBuild.exe` processes found by name, so the two copies'
  hosts probe each other's nodes and one copy keeps starting cold nodes.) The row runs once (`loops` is ignored);
  per-build results are in `hobl_data\oss_bench\<run>.ndjson`, per-repo means in the metrics CSV (`<repo>_orig`,
  `<repo>_pooled`). Clones, the SDK copy and build outputs stay in `hobl_bin\oss_bench` for later rows (source:
  DevHeavyOpt `tools/oss-bench`). With `net_aspire:cpu_account=1`, `cpu_account\cpu-account.dll` runs around every
  measured build (`Invoke-OssBench.ps1 -CpuAccount`; not the burn-in and warm-up builds): started after the untimed
  clean, just before the timed build, stopped right after it. Its files per build are in
  `hobl_data\oss_bench\<run>_cpu\<repo>_b<block>_<variant>_measure<n>.*`; each build's record gets the whole machine's
  busy/user/kernel CPU-s and the CPU-s of the compiler servers (`cpu_vbcs`), the MSBuild worker nodes and server
  (`cpu_msbuild`), everything else (`cpu_other`) and all processes of the build (`cpu_build`); the summary in the run log
  compares them per repository (mean, SD, n, B - A in CPU-s and %), and the metrics CSV gets
  `<repo>_<variant>_busy_cpu_s`, `_vbcs_cpu_s` and `_msbuild_cpu_s`.
- Experiment: `net_aspire:codegen_release=1` compiles the repo's build-time code generators optimized and without DEBUG, as in a
  Release build: ConfigurationSchemaGenerator (`CoreGenerateConfigurationSchema`, 70 `dotnet exec` per build) and
  Aspire.Hosting.Native.CodeGeneration (`GenerateNativeCSharpClient`, `GenerateNativeAts`, `GenerateProviderContract`), plus the
  projects whose code they load (Native.Core, Ats.Abstractions, CodeGeneration.TypeScript, TypeSystem).
  `net_aspire_resources\codegen_release.targets` is imported through `CustomAfterDirectoryBuildTargets` (after Directory.Build.targets and
  Arcade) and sets `Optimize=true` and `DisableImplicitConfigurationDefines=true`. The output paths stay in `Debug`, so the build does the same work.
  Evidence: `Code generators compiled optimized: 6 project(s)` after each build.
- Experiment: `net_aspire:catalog_skip=1` does not run `GenerateCatalogFiles` of Aspire.ProjectTemplates (Windows only: PowerShell runs
  `eng\generate-catalog.ps1` and `makecat.exe` for the template .js files; the .cat is signed only by the official build).
  `net_aspire_resources\catalog_skip.targets` redefines the target empty, which also removes its AfterTargets hook. With
  `codegen_release=1` as well, the run script writes `hobl_bin\net_aspire_after_dbt.targets` importing both files. Evidence:
  `GenerateCatalogFiles skipped: 0 catalog file(s) generated in this build`.
- Experiment: `net_aspire:illink_analyzers=off|new` (and `mac_net_aspire:illink_analyzers=off|new` on macOS, see the end of
  this item) changes the ILLink Roslyn analyzers, i.e. the trim, AOT and single-file
  analyzers in `ILLink.RoslynAnalyzer.dll` of the `Microsoft.NET.ILLink.Tasks` package that the SDK references implicitly in
  `IsAotCompatible`, `IsTrimmable` and `PublishAot` projects (one version per target framework: `11.0.0` for net11.0 and
  `10.0.15` for net10.0 with SDK 11.0.100; about 100 CPU-s of an Aspire build, mostly `GetFlags` -> `GetDisplayName`).
  `off` (upper-bound control) imports `net_aspire_resources\illink_analyzers_off.targets` through
  `CustomAfterDirectoryBuildTargets` (combined with `codegen_release` and `catalog_skip` as above). It removes
  `ILLink.RoslynAnalyzer.dll` and `ILLink.CodeFixProvider.dll` from the `Analyzer` items of every project right after
  `ResolveLockFileAnalyzers` (and again before `CoreCompile`), so no compilation loads them; restore, the package's targets
  and all properties stay as in the default build, so restore and the `--no-restore` build agree. (Setting
  `EnableTrimAnalyzer`, `EnableAotAnalyzer` and `EnableSingleFileAnalyzer` to false would still load the analyzer in every
  compilation, and `_RequiresILLinkPack=false` would change restore, runtime pack selection and the assembly metadata.)
  `new` replaces, after each restore, both files of every `Microsoft.NET.ILLink.Tasks` version listed in the build's
  `artifacts\obj\*\project.assets.json`, in the NuGet folder recorded there (so `workload_drive` and `devdrive_inputs` are
  followed), by `net_aspire_resources\illink_analyzer`: the official .NET 12 daily build
  `Microsoft.NET.ILLink.Tasks 12.0.0-alpha.1.26612.102` (dnceng `dotnet12` feed), which contains dotnet/runtime#134732 and
  #134594 and, like 11.0.0, is built against Microsoft.CodeAnalysis 5.0, so the SDK 11.0.100 compiler (Roslyn 5.12) loads it
  (provenance, hashes and the compatibility check: `illink_analyzer\PROVENANCE.txt`). The originals are backed up to
  `hobl_bin\net_aspire_illink_analyzer\` and recorded with their SHA256 in `hobl_bin\net_aspire_illink_analyzer.txt` before
  they are replaced; the next run without `new` and teardown restore them, hash-checked (the package's `.nupkg`, kept by
  NuGet in the same folder, is the fallback source). The build servers, including leftover `vbcs_shards` compiler servers,
  are restarted whenever the files change, because compiler servers keep analyzer assemblies loaded.
  Evidence after each restore, from `dotnet msbuild -t:ResolveLockFileAnalyzers -getItem:Analyzer` with the build's global
  properties for each target framework of `src\Components\Aspire.Npgsql` (IsAotCompatible):
  `-- ILLink analyzer evidence: src\Components\Aspire.Npgsql\Aspire.Npgsql.csproj (net10.0): present: <path> (package 10.0.15;
  file version ..., sha256=...)` or `... no ILLink analyzer among N Analyzer item(s)`; the run fails if `off` still has the
  analyzer or `new` has another file. After the build: `-- ILLink analyzers off: removed in N project build(s) ...` resp.
  `-- ILLink analyzers new: N file(s) replaced, 0 changed during the build; CS8032/CS9057 for ILLink in the build log: 0`.
  On macOS, `mac_net_aspire:illink_analyzers` does the same with copies of the same files in `mac_net_aspire_resources`
  (`illink_analyzers_off.targets`, `illink_analyzer/`; the DLLs are IL only) and the same log lines (with `/` paths), through
  `mac_net_aspire_resources/illink_analyzers.sh`, which the run script and the new `mac_net_aspire_teardown.sh` (run by
  tearDown before the clean) source. `off` exports `CustomAfterDirectoryBuildTargets` (appended to a value from
  `build_env`). `new` reads `packageFolders` and the library paths of `artifacts/obj/*/project.assets.json` with awk (the DUT
  has no jq, and python3 may be only the Xcode stub), so `NUGET_PACKAGES` or `~/.nuget/packages` is followed as the build
  resolves it; state in `/Users/Shared/hobl_bin/mac_net_aspire_illink_analyzer.txt` and `.../mac_net_aspire_illink_analyzer/`.
  Whenever the files change, the run script runs `build-server shutdown` and, with `vbcs_shards`, writes a new shard pipe-name
  tag, so the compilations that follow start new shard servers. The probe runs `./dotnet.sh msbuild` with the build's
  environment; file and product versions come from the version resource of the DLL.
  No re-prep needed.
- Experiment: `net_aspire:devdrive_inputs=E` puts the compilation inputs on the Dev Drive E: (ReFS; only allowed file-system
  filters attach): `dotnet\packs` (the targeting-pack reference assemblies of every compilation) is mirrored to
  `E:\hobl_devdrive\packs` and used through `NetCoreTargetingPackRoot`, and `NUGET_PACKAGES=E:\hobl_devdrive\nuget\packages` is
  filled by the untimed restore. The SDK (MSBuild, Roslyn, runtime) and the sources stay on their volume, so MSBuild node
  reuse is unaffected. Defender path exclusions include both copies. Evidence after the restore:
  `Dev Drive evidence: NetCoreTargetingPackRoot=...; NuGetPackageRoot=...` (the run fails if either is not on the Dev Drive).
  The copies stay on E: for later runs.
  `net_aspire:devdrive_cleanup=E` removes `E:\hobl_devdrive` at the start of a run (logs the free space before and after).
- Diagnostics: `net_aspire:etw_build_trace=vbcs_cpu_fileio.wprp` records an ETW trace of the last loop's timed build only
  (WPR started just before `dotnet build` and stopped right after it, markers `build_start`/`build_end`), saved as
  `hobl_data\net_aspire_build.etl` (`-filemode`, `-compress`, `-skipPdbGen`). The value is a profile file in `providers\`
  (uploaded to the DUT) or a built-in WPR profile name. Use it instead of the `etl_trace` tool (it cannot be combined with
  it): on the N1X DUT, NVDisplay.Container (`_nvtopps.dll` -> `nvpcf.sys`) binds a thread to CPU 0..19 in turn once,
  30-60 s into a trace started at test begin, after which the sampled profile interrupt stops for good on every core (CPU
  samples end mid-trace while other events continue), so the timed builds of such traces have no CPU samples. Check each
  trace with DevHeavyOpt `vbcs-dive probe` and `sweeps <etl> 16 5`. `providers\vbcs_cpu_fileio.wprp` is the matching profile.
- Diagnostics: `net_aspire:etw_rearm_sampling=1` runs `wpr -setprofint 10001` and `10000` every 2 s during each timed build,
  meant to re-arm the sampled profile interrupt after such a sweep. Tested with `etl_trace`: it does not (no samples follow).
- Diagnostics: `net_aspire:roslyn_log=1` sets `RoslynCommandLineLogFile` so the compiler-server client (Csc task) and the
  servers write timestamped per-request logs (`server.<pid>.log`) to `<drive>\hobl_bin\net_aspire_roslynlog`; they are copied to
  `hobl_data\roslynlog` after each build (the servers keep them open, which HOBL's upload cannot read). About 27 MB per build;
  parse with DevHeavyOpt `tools/analysis/roslyn/server-log/parse_server_log.py`. Not for timing rows.
- Diagnostics: `net_aspire:srvops_bench=1` (requires `roslyn_log=1`; `mac_net_aspire:srvops_bench=1` on macOS, which also
  turns on the logs there) replays, after the last loop's timed build, the file-system operations that the warm compiler
  server does for each compilation of that build: `net_aspire_resources\srvops_bench\srvops-bench.dll replay` (same IL on
  both platforms, run by the SDK's .NET runtime) reads the build's requests from the Roslyn logs and repeats, with the
  server's .NET calls in its order, `File.Exists` and the metadata-cache timestamp per reference, the analyzer consistency
  check (MVID read) and the two analyzer type-map reads per analyzer, the analyzer config, source and key reads, a metadata
  read wherever the server's 500-entry metadata cache would miss (simulated per server from the logs), and the output
  writes (real sizes, to a temporary directory next to the outputs, deleted). It runs with 1, 4 and 8 workers, 3 passes,
  and also with one attribute query per reference instead of two, while the build's Defender exclusions and power policy
  are still in place. Results: `hobl_data\srvops` (`summary.md`, `srvops-replay.json`, `ops.csv`, `requests.csv`) and
  `srvops_*` keys in the results CSV; evidence `-- srvops_bench: replayed the build's compilations` and a `SRVOPS` line in
  the run log. Adds a few minutes after the last build; use `loops` >= 2 so that the replayed build is warm. Source:
  DevHeavyOpt `tools/analysis/roslyn/server-log/srvops-bench`.
- Diagnostics: `net_aspire:cpu_account=1` (and `mac_net_aspire:cpu_account=1` on macOS) accounts the CPU time of the
  whole machine during each loop's timed build, the same way on both platforms: `net_aspire_resources\cpu_account\cpu-account.dll`
  (same IL, run by the SDK's .NET runtime) takes the cumulative CPU time of every process at the start and the end of
  the build and once per second in between (Windows: NtQuerySystemInformation; macOS: `ps`), assigns roles from the image
  name, command line and parent (MSBuild server `/nodemode:8`, worker nodes `/nodemode:1`, VBCSCompiler, dotnet build,
  `dotnet_exec:<tool>`, `build_child:<name>` for other processes started by the build, shells, antivirus, kernel, system,
  other) and counts processes alive at both ends (the MSBuild nodes and compiler servers reused by warm loops) from the
  start and processes started during the build in full. The system-wide busy time over the same window (Windows:
  GetSystemTimes, with DPC/interrupt time as role `interrupts`; macOS: host_statistics) also covers processes that start
  and exit between two polls: the difference is `unattributed`, and an `est` column assigns each second's difference to
  the processes that exited in it (short `dotnet exec` code generators). Results per loop:
  `hobl_data\cpu_account\loop<N>.json`, `.csv` (per role), `_processes.csv`, `_samples.csv` (per second); a `CPUACCT` line
  in the run log (busy CPU-s, % of CPUs x wall time, per role, unattributed). The tool needs about 1% of one CPU (one
  snapshot per second; on Windows at AboveNormal priority so that snapshots are on time; on macOS one `ps` per second,
  counted as `cpu_account`). With `etw_build_trace` the trace's `build_start`/`build_end` markers enclose the accounting
  window of the last loop (cross-check). Compare platforms with DevHeavyOpt `tools/analysis/cpu-account/compare_cpu_account.py`.
  Together with `oss_bench`, it accounts every measured build of the OSS bench instead (see `oss_bench`); not with `cpu_bench`.
- `net_aspire:skip_playwright_browser_install=1` adds `-p:InstallBrowsersForPlaywright=false` to
  the timed build, matching microsoft/aspire#22815. The default `0` keeps the Aspire v17.0.0
  local Windows behavior, which runs the Playwright browser installer after build. No re-prep needed.
- Experiment: `net_aspire:max_cpu_count=N` (and `mac_net_aspire:max_cpu_count=N` on macOS) adds
  `-maxcpucount:N` to the timed build to limit MSBuild worker nodes. The default `0` keeps the
  MSBuild default of one node per logical CPU. No re-prep needed.
- Experiment: `net_aspire:sdk_runtimeconfig=<target>:<configProperty>=<value>[,...]` applies .NET runtime settings to one
  kind of build process only, where `build_env` (`DOTNET_*` variables) reaches every .NET process of the build. Each entry
  is set in `runtimeOptions.configProperties` of the active SDK's runtimeconfig.json for the target (other content kept):
  `msbuild` = `sdk\<version>\MSBuild.runtimeconfig.json`, read at startup by every `MSBuild.exe` (the apphost of
  `MSBuild.dll`): the MSBuild server (`/nodemode:8`, scheduler and in-proc node) and the worker nodes (`/nodemode:1`), not
  the `dotnet` CLI process (only the server's client); `vbcs` = `Roslyn\bincore\VBCSCompiler.runtimeconfig.json`, read by
  every compiler server including the `vbcs_shards` servers, not by `csc.exe` fallbacks. Values `true`/`false` are written
  as JSON booleans (the runtime compares them with `"true"`), integers as numbers, other `[A-Za-z0-9_.-]` text as strings;
  `System.GC.*` and `System.Threading.ThreadPool.*` names are checked against the .NET 11 settings (case-sensitive).
  Examples: `msbuild:System.Threading.ThreadPool.UnfairSemaphoreSpinLimit=0` (no spinning in the portable thread pool's
  worker semaphore, default 1024), `msbuild:System.Threading.ThreadPool.UseWindowsThreadPool=true`,
  `vbcs:System.GC.HeapCount=5,vbcs:System.GC.NoAffinitize=true` (5 server GC heaps per compiler server instead of one per
  CPU, threads not bound to CPUs; a heap count also turns DATAS off),
  `vbcs:System.GC.MaxHeapCount=5,vbcs:System.GC.NoAffinitize=true` (at most 5 heaps, DATAS stays on),
  `vbcs:System.GC.Server=false`, `vbcs:System.GC.RetainVM=true`. Without `NoAffinitize`, heap N's GC thread is bound to
  CPU N in every compiler server, so with fewer heaps all `vbcs_shards` servers share the same first CPUs. A
  `DOTNET_`/`COMPlus_` variable for the same setting (in `build_env` or the environment) would override it in every process
  (the runtime reads the variable first), so such a row is rejected. The run script backs up each original file to
  `hobl_bin` (`net_aspire_sdk_runtimeconfig_<target>.txt` records the path, the original and the written SHA256 and the
  write time), writes the file and stops the build servers and the SDK's remaining `MSBuild.exe` processes whenever a file
  changes, before loop 1 restarts the build servers and runs clean/restore; later loops keep the file and reuse the
  processes. The next run without an entry for a file and teardown restore the original (hash-checked). Every run logs each
  file's state and `configProperties` (`-- SDK runtimeconfig msbuild: ...`), and after each build the MSBuild and compiler
  server processes with their start times compared to the files' last write (the run fails if one started before), plus
  their GC and thread pool threads by thread description, e.g. `.NET Server GC 20 [20 bound to one CPU]` per compiler
  server (one thread per server GC heap) or `.NET TP Worker` per MSBuild process (none with `UseWindowsThreadPool`).
  No re-prep needed.
- Experiment: `net_aspire:vbcs_priority=belownormal` and/or `net_aspire:msbuild_priority=abovenormal` change process
  priority classes for the timed build, to test whether MSBuild's scheduling and IPC threads queue behind compiler
  threads. A watcher thread in the run script polls the process list every 50 ms (`EnumProcesses`, about 1-2 ms per
  poll) and sets each new matching process of the active dotnet install once: `VBCSCompiler.exe`, resp. every
  `MSBuild.exe` plus the `dotnet build` process. In SDK 11 `dotnet build` hands the build to the MSBuild server
  (`MSBuild.exe /nodemode:8`, the scheduler and in-proc node 1), which starts the worker nodes (`MSBuild.exe
  /nodemode:1`); the `dotnet` process is then only its client (it runs the scheduler only if the server is off). The
  watcher is needed because an above-normal priority class is not inherited by child processes. The run log shows one
  line per rule, e.g. `-- Process priority: VBCSCompiler -> BelowNormal for 5 process(es) (PIDs ...; 0 already
  BelowNormal); after build 1 still running, 1 of them at BelowNormal`. MSBuild keeps only Normal or BelowNormal worker
  nodes for reuse, so with `msbuild_priority=abovenormal` the worker nodes exit after every build and each loop starts new
  ones (only the MSBuild server is reused); `vbcs_priority=belownormal` gives MSBuild the same lead over the compiler and
  keeps node reuse. `vbcs_priority=abovenormal` does the opposite: compilations, often on the critical path, are not
  preempted by other build work (belownormal made the N1X build about 5 s slower). Without the options, processes left
  changed by an earlier run are reset to Normal at run start (logged only if there were any). No re-prep needed.
- Experiment: `net_aspire:csc_yield=2` lets the C# compile task yield its MSBuild node while the compiler server
  compiles, so the node can build other projects meanwhile. SDK 11 defines `$(YieldDuringToolExecution)=true` but no
  task passes it. `csc_yield=1` only adds `YieldDuringToolExecution="true"` to the `<Csc>` task in the active SDK's
  `Roslyn\Microsoft.CSharp.Core.targets`; that has no effect with the compiler server, because `ToolTask` yields only
  while it waits for a tool process it started, and `ManagedCompiler.ExecuteTool` sends the compilation to VBCSCompiler
  without one (only csc.exe fallbacks yield). `csc_yield=2` puts the same attribute on `HoblYieldingCsc`
  (`net_aspire_resources\csc_yield`: source, project and the DLL built against SDK 11.0.100), a `Csc` subclass that
  yields around its whole `ExecuteTool` and pins its `TaskEnvironment` (project directory and environment) meanwhile,
  because the requests that MSBuild runs on the yielded node change the process-wide current directory. The run script
  backs up the targets file to `hobl_bin` (`net_aspire_csc_yield.txt` records the path and original SHA256), patches it
  (for `2` also adding a `UsingTask` and copying `HoblYieldingCsc.dll` next to it) and restarts the build servers
  whenever the file changes, since MSBuild caches imported targets. The next run without the option and teardown
  restore the original (hash-checked) and remove the DLL; every run logs the file's state and SHA256. MSBuild stops
  scheduling new requests once executing plus yielded requests reach the node count + 2; `MSBUILDSCHEDULINGUNLIMITED=1`
  or `MSBUILDNODELIMITOFFSET=N` in `build_env` raise that limit. No re-prep needed.
- `net_aspire:build_env=MSBUILDNOINPROCNODE=1` (no code change) disables the in-proc node 1, so that no project builds
  in the MSBuild server process, which then only schedules; checked with SDK 11 (all tasks run on worker nodes 2..N+1).
