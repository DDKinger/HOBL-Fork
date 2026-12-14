# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# .NET Apire Compiling Workload
##

import logging
import ntpath
import os
import re
import core.app_scenario
from core.parameters import Params
from datetime import datetime

class NetAspire(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "17"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '4')
    Params.setDefault(module, 'workload_drive', '', desc="Optional DUT drive for the Aspire checkout, NuGet caches and TEMP (e.g. E:). Default: the HOBL script drive.")
    Params.setDefault(module, 'binlog', '0', desc="Collect an MSBuild binary log for each build (adds overhead).", valOptions=['0', '1'])
    Params.setDefault(module, 'defender_exclusion', '0', desc="Experiment: temporarily exclude the Aspire checkout, NuGet cache and dotnet install from Microsoft Defender during each run (requires admin; removed afterwards). 2 = also exclude the build processes (dotnet, MSBuild, VBCSCompiler, csc).", valOptions=['0', '1', '2'])
    Params.setDefault(module, 'skip_playwright_browser_install', '0', desc="Skip Playwright browser installation during the timed build, matching microsoft/aspire#22815 (0 = install, the Aspire v17.0.0 local Windows default).", valOptions=['0', '1'])
    Params.setDefault(module, 'max_cpu_count', '0', desc="Experiment: limit MSBuild worker nodes for the timed build (-maxcpucount:N). 0 = MSBuild default (one node per logical CPU).")
    Params.setDefault(module, 'build_env', '', desc="Experiment: comma-separated NAME=VALUE environment variables for clean/restore/build, e.g. DOTNET_ThreadPool_UnfairSemaphoreSpinLimit=0. Build servers are restarted before the first loop so they pick the values up.")
    Params.setDefault(module, 'sdk_runtimeconfig', '', desc="Experiment: runtime settings for one kind of build process only (build_env reaches every .NET process): comma-separated <target>:<configProperty>=<value> entries set in runtimeOptions.configProperties of the active SDK's runtimeconfig.json for the target, msbuild = MSBuild.runtimeconfig.json (MSBuild server and worker nodes, MSBuild.exe) or vbcs = Roslyn\\bincore\\VBCSCompiler.runtimeconfig.json (compiler servers), e.g. msbuild:System.Threading.ThreadPool.UnfairSemaphoreSpinLimit=0 or vbcs:System.GC.HeapCount=5,vbcs:System.GC.NoAffinitize=true. Values: true/false (JSON booleans), integers (numbers) or other [A-Za-z0-9_.-] text (strings). The build servers and MSBuild processes are restarted whenever a file changes; the SDK's original files are restored (hash-checked) by the next run without the option and by teardown. Rejected with a DOTNET_/COMPlus_ variable in build_env that overrides one of the settings. The run log shows each file's configProperties and, after each build, the start times and .NET runtime threads (e.g. '.NET Server GC' per GC heap) of the processes that ran it.")
    Params.setDefault(module, 'vbcs_patch', '0', desc="Experiment: swap in a patched SDK 11.0.100 compiler server (net_aspire_resources\\vbcs_patch) whose BuildRequest.ReadAsync reads the whole request before parsing: 1 = into new byte[length] (VBCSCompiler.dll), 2 = into a buffer rented from ArrayPool<byte>.Shared (VBCSCompiler.pooled.dll), 3 = control: the same sources and build without the fix (VBCSCompiler.rebuilt.dll; separates the fix from the rebuild, which is IL-only while the SDK's original is ReadyToRun), 4 = 2 plus fewer file-system calls per compilation (VBCSCompiler.fsopt.dll: one attribute query per reference, reference timestamps under packs and the NuGet cache cached across compilations, which build_env=RoslynServerReferenceTimestampCache=0 disables, and analyzer MVIDs cached), 5 = 2 plus only the single attribute query per reference (VBCSCompiler.fsopta.dll). The SDK's original file is restored by the next run without this option and by teardown.", valOptions=['0', '1', '2', '3', '4', '5'])
    Params.setDefault(module, 'codegen_release', '0', desc="Experiment: compile the repo's build-time code generators (ConfigurationSchemaGenerator, Aspire.Hosting.Native.CodeGeneration and the projects they load) optimized and without DEBUG as in a Release build, keeping their Debug output paths (net_aspire_resources\\codegen_release.targets via CustomAfterDirectoryBuildTargets). The Debug build runs them with dotnet exec about 74 times per build.", valOptions=['0', '1'])
    Params.setDefault(module, 'devdrive_inputs', '', desc="Experiment: drive letter of a Dev Drive (e.g. E) for the compilation inputs: the targeting packs (dotnet\\packs, the reference assemblies of every compilation) are mirrored to <drive>:\\hobl_devdrive\\packs and used through NetCoreTargetingPackRoot, and NUGET_PACKAGES points to <drive>:\\hobl_devdrive\\nuget\\packages (filled by the untimed restore). The SDK and the sources stay where they are. The copies are kept for later runs. Empty = unchanged.")
    Params.setDefault(module, 'devdrive_cleanup', '', desc="Housekeeping: drive letter whose <drive>:\\hobl_devdrive (the copies made by devdrive_inputs) is removed at the start of the run, to give a shared Dev Drive its space back. Cannot be combined with devdrive_inputs. Empty = keep.")
    Params.setDefault(module, 'catalog_skip', '0', desc="Experiment: do not run Aspire.ProjectTemplates' GenerateCatalogFiles (Windows-only PowerShell + makecat.exe step whose .cat is signed only by the official build), via net_aspire_resources\\catalog_skip.targets (empty redefinition, imported through CustomAfterDirectoryBuildTargets).", valOptions=['0', '1'])
    Params.setDefault(module, 'illink_analyzers', '', desc="Experiment: the ILLink Roslyn analyzers (trim, AOT and single-file analyzers: ILLink.RoslynAnalyzer.dll of the Microsoft.NET.ILLink.Tasks package that the SDK references in IsAotCompatible, IsTrimmable and PublishAot projects; about 100 CPU-s per Aspire build). off = upper-bound control: removed from the Analyzer items of every project by net_aspire_resources\\illink_analyzers_off.targets (through CustomAfterDirectoryBuildTargets), restore unchanged. new = after the restore, ILLink.RoslynAnalyzer.dll and ILLink.CodeFixProvider.dll of every Microsoft.NET.ILLink.Tasks version in the build's assets files (11.0.0 and 10.0.15 with SDK 11.0.100) are replaced in the NuGet global packages folder by net_aspire_resources\\illink_analyzer, an official .NET 12 build that contains dotnet/runtime#134732 and #134594 (see PROVENANCE.txt); build servers are restarted whenever the files change, and the originals are restored (hash-checked) by the next run without new and by teardown. Both log evidence after each restore (the Analyzer items of src\\Components\\Aspire.Npgsql per target framework) and fail if it does not hold. Empty = unchanged.", valOptions=['', 'off', 'new'])
    Params.setDefault(module, 'roslyn_log', '0', desc="Diagnostics: Roslyn compiler-server client/server logs (RoslynCommandLineLogFile) for every compile, written outside hobl_data while the servers hold them open and copied to hobl_data\\roslynlog after each build (about 27 MB per build). Adds a little overhead; not for timing rows.", valOptions=['0', '1'])
    Params.setDefault(module, 'etw_rearm_sampling', '0', desc="Diagnostics for etl_trace rows: during each timed build, run wpr -setprofint 10001 and 10000 every 2 s. On the N1X DUT a vendor display service occasionally binds a thread to every core in turn, after which ETW CPU sampling stops for good on each core; re-setting the interval was meant to re-arm it, but it does not (tested: no samples follow). Use etw_build_trace instead. Logs the number of re-arms and the profile interval.", valOptions=['0', '1'])
    Params.setDefault(module, 'etw_build_trace', '', desc="Diagnostics: record an ETW trace of the last loop's timed build only, from just before dotnet build to just after it, saved as hobl_data\\net_aspire_build.etl (wpr -filemode, -compress, -skipPdbGen; markers build_start and build_end). Value: a WPR profile file in providers\\ (e.g. vbcs_cpu_fileio.wprp, uploaded to the DUT) or a built-in WPR profile name (e.g. GeneralProfile). Use it instead of the etl_trace tool, whose trace starts at test begin: on the N1X DUT a vendor display service binds a thread to every core in turn once, 30-60 s into such a trace, after which CPU sampling stops for good on every core, so the timed builds get no CPU samples. Cannot be combined with the etl_trace tool (one WPR session at a time).")
    Params.setDefault(module, 'srvops_bench', '0', desc="Diagnostics (requires roslyn_log=1): after the last loop's timed build, replay the file-system operations of that build's compilations as the warm compiler server does them, with the same .NET calls in the same order (net_aspire_resources\\srvops_bench, same IL as on macOS), with 1, 4 and 8 workers and also with one attribute query per reference instead of two. Results in hobl_data\\srvops, headline numbers (srvops_*) in the results CSV. Adds a few minutes after the last build.", valOptions=['0', '1'])
    Params.setDefault(module, 'cpu_account', '0', desc="Diagnostics: CPU time of the whole machine during each loop's timed build, by process role (net_aspire_resources\\cpu_account, same IL as on macOS): every process's CPU time at the start and the end of the build and once per second in between (MSBuild server and worker nodes, VBCSCompiler, dotnet build, dotnet exec tools by name, shells, antivirus, kernel, system, other), plus the system-wide busy time (GetSystemTimes), which also covers processes that start and exit between two polls. Results in hobl_data\\cpu_account\\loop<N>.json, .csv, _processes.csv and _samples.csv, a CPUACCT line per build in the run log. With oss_bench: around every measured build of the OSS bench instead (not the burn-in and warm-up builds), files in hobl_data\\oss_bench\\<run>_cpu\\<repo>_b<block>_<variant>_measure<n>.*, the whole machine's busy/user/kernel CPU-s and the CPU-s of the compiler servers, the MSBuild nodes + server and everything else in each build's record of <run>.ndjson, compared per repository in the summary, and <repo>_<variant>_busy_cpu_s, _vbcs_cpu_s and _msbuild_cpu_s in the metrics CSV. Costs a few ms of CPU per second.", valOptions=['0', '1'])
    Params.setDefault(module, 'cpu_bench', '0', desc="Experiment: run the CPU benchmark (net_aspire_resources\\cpu_bench, same IL as on macOS) in each loop instead of clean/restore/build.", valOptions=['0', '1'])
    Params.setDefault(module, 'vbcs_shards', '0', desc="Experiment: spread compilations over N compiler servers (VBCSCompiler processes) instead of one, by setting SharedCompilationId from a hash of the project name (net_aspire_resources\\vbcs_shards.targets). 0 or 1 = one shared server (default).")
    Params.setDefault(module, 'oss_bench', '', desc="Experiment: instead of Aspire, A/B-build these open-source repositories (comma-separated names from net_aspire_resources\\oss_bench\\repos.json, e.g. orleans,jellyfin) with the original and the patched (vbcs_patch\\VBCSCompiler.pooled.dll) compiler server, swapped in a private copy of the active .NET SDK in blocks orig,patched,patched,orig. The system install is not modified. Runs once per row (loops is ignored). With cpu_account=1, also the CPU time by process role of every measured build.")
    Params.setDefault(module, 'oss_bench_per_block', '2', desc="Measured builds per block for oss_bench (each block starts with a fresh compiler server and one warm-up build).")
    Params.setDefault(module, 'oss_bench_variants', 'orig:pooled', desc="Compiler servers compared by oss_bench as A:B, from orig (the SDK's own), buffered, pooled, rebuilt, fsopt, fsopta (vbcs_patch variants; rebuilt = unpatched control). B cannot be orig.")
    Params.setDefault(module, 'power_policy', '', desc="Experiment: processor power policy for the timed build, restored afterwards. perf = EPP 0, min processor state 100%, no core parking; pcore = perf + schedule threads on performance cores only.", valOptions=['', 'perf', 'pcore'])
    Params.setDefault(module, 'vbcs_priority', '', desc="Experiment: priority class of the compiler server (VBCSCompiler.exe) during the timed build, set by a watcher in the run script within about 50 ms of the process appearing. belownormal = lower it, so that MSBuild's scheduling and IPC threads do not queue behind compiler threads; abovenormal = raise it, so that compilations (often on the critical path) are not preempted by other build work. Empty = unchanged (processes left changed by an earlier run are reset to Normal).", valOptions=['', 'belownormal', 'abovenormal'])
    Params.setDefault(module, 'msbuild_priority', '', desc="Experiment: priority class of the MSBuild processes during the timed build, set like vbcs_priority: the MSBuild server (MSBuild.exe /nodemode:8, which runs the scheduler and the in-proc node in SDK 11), the worker nodes (MSBuild.exe /nodemode:1) and the dotnet build process. abovenormal = raise them. Note: MSBuild reuses only Normal or BelowNormal worker nodes, so raised nodes exit after each build and every loop starts new ones (vbcs_priority=belownormal gives MSBuild the same lead over the compiler and keeps node reuse). Empty = unchanged (processes left changed by an earlier run are reset to Normal).", valOptions=['', 'abovenormal'])
    Params.setDefault(module, 'csc_yield', '0', desc="Experiment: let the Csc task yield its MSBuild node while compiling, by patching the SDK's Roslyn\\Microsoft.CSharp.Core.targets (build servers are restarted on every change; the original is restored by the next run without this option and by teardown). 1 = YieldDuringToolExecution=\"true\" on the stock Csc task: no effect with the compiler server, because ToolTask only yields while it waits for a csc.exe process. 2 = the same on HoblYieldingCsc (net_aspire_resources\\csc_yield), a Csc subclass that also yields while the compiler server compiles.", valOptions=['0', '1', '2'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.binlog = Params.get(self.module, 'binlog') == '1'
        self.defender_exclusion = Params.get(self.module, 'defender_exclusion').strip()
        if self.defender_exclusion not in ('0', '1', '2'):
            raise ValueError(f"{self.module}:defender_exclusion must be 0, 1 or 2, got {self.defender_exclusion!r}.")
        self.skip_playwright_browser_install = Params.get(self.module, 'skip_playwright_browser_install') == '1'
        self.max_cpu_count = int(Params.get(self.module, 'max_cpu_count'))
        if self.max_cpu_count < 0:
            raise ValueError(f"{self.module}:max_cpu_count must be 0 (MSBuild default) or a positive node count, got {self.max_cpu_count}.")
        self.build_env = Params.get(self.module, 'build_env').strip()
        if self.build_env and not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*=[^,\s"]*(,[A-Za-z_][A-Za-z0-9_]*=[^,\s"]*)*', self.build_env):
            raise ValueError(f"{self.module}:build_env must be comma-separated NAME=VALUE pairs without spaces, got {self.build_env!r}.")
        self.sdk_runtimeconfig = Params.get(self.module, 'sdk_runtimeconfig').strip()
        if self.sdk_runtimeconfig:
            entry = r'(msbuild|vbcs):([A-Za-z][A-Za-z0-9_.]*)=([A-Za-z0-9_.-]+)'
            if not re.fullmatch(f'{entry}(,{entry})*', self.sdk_runtimeconfig):
                raise ValueError(f"{self.module}:sdk_runtimeconfig must be comma-separated <msbuild|vbcs>:<configProperty>=<value> entries, values of [A-Za-z0-9_.-] only, got {self.sdk_runtimeconfig!r}.")
            if Params.get(self.module, 'cpu_bench') == '1' or Params.get(self.module, 'oss_bench').strip():
                raise ValueError(f"{self.module}:sdk_runtimeconfig applies to the Aspire build only; it cannot be combined with cpu_bench or oss_bench.")
            # .NET 11 runtimeconfig knobs (case-sensitive; a misspelled one would be ignored silently): GC settings from
            # src/coreclr/gc/gcconfig.h, thread pool settings from System.Private.CoreLib.
            gc_knobs = ('Server Concurrent RetainVM NoAffinitize CpuGroup LargePages LOHThreshold HeapCount MaxHeapCount HeapAffinitizeMask '
                        'HeapAffinitizeRanges HighMemoryPercent Gen0MaxBudget HeapHardLimit HeapHardLimitPercent RegionRange RegionSize '
                        'UOHWaitBGCSizeIncPercent HeapHardLimitSOH HeapHardLimitLOH HeapHardLimitPOH HeapHardLimitSOHPercent '
                        'HeapHardLimitLOHPercent HeapHardLimitPOHPercent ConserveMemory Name Path DynamicAdaptationMode DTargetTCP '
                        'DGen0GrowthPercent DGen0GrowthMinFactor DGen0GrowthMaxFactor').split()
            tp_knobs = ('UnfairSemaphoreSpinLimit UnfairSemaphoreWakeCooldown UseWindowsThreadPool MinThreads MaxThreads ThreadsToKeepAlive '
                        'SpuriousDispatchNoSpinThreshold ThreadTimeoutMs DisableStarvationDetection DebugBreakOnWorkerStarvation '
                        'EnableWorkerTracking IOCompletionPortCount ProcessorsPerIOPollerThread CpuUtilizationIntervalMs PrioritizationExperiment '
                        'Blocking.CooperativeBlocking Blocking.DelayStepMs Blocking.IgnoreMemoryUsage Blocking.MaxDelayMs '
                        'Blocking.ThreadsPerDelayStep_ProcCountFactor Blocking.ThreadsToAddWithoutDelay_ProcCountFactor HillClimbing.Bias '
                        'HillClimbing.Disable HillClimbing.ErrorSmoothingFactor HillClimbing.GainExponent HillClimbing.MaxChangePerSample '
                        'HillClimbing.MaxChangePerSecond HillClimbing.MaxSampleErrorPercent HillClimbing.MaxWaveMagnitude '
                        'HillClimbing.SampleIntervalHigh HillClimbing.SampleIntervalLow HillClimbing.TargetSignalToNoiseRatio '
                        'HillClimbing.WaveHistorySize HillClimbing.WaveMagnitudeMultiplier HillClimbing.WavePeriod').split()
            build_env_names = {pair.split('=', 1)[0].lower() for pair in self.build_env.split(',') if pair}
            seen = set()
            for target, name, value in re.findall(entry, self.sdk_runtimeconfig):
                if (target, name) in seen:
                    raise ValueError(f"{self.module}:sdk_runtimeconfig sets {target}:{name} twice.")
                seen.add((target, name))
                if re.fullmatch(r'-?0[0-9]+', value):
                    raise ValueError(f"{self.module}:sdk_runtimeconfig value {value!r} for {name} has a leading zero (octal or decimal?).")
                gc_match, tp_match = re.fullmatch(r'System\.GC\.(.+)', name), re.fullmatch(r'System\.Threading\.ThreadPool\.(.+)', name)
                if (gc_match and gc_match[1] not in gc_knobs) or (tp_match and tp_match[1] not in tp_knobs):
                    raise ValueError(f"{self.module}:sdk_runtimeconfig: {name} is not a .NET 11 runtime setting (names are case-sensitive).")
                # Variables that the runtime reads before the runtimeconfig.json value, in every process.
                if gc_match:
                    knob = {'HighMemoryPercent': 'GCHighMemPercent', 'UOHWaitBGCSizeIncPercent': 'UOHWaitBGCSizeIncPercent'}.get(gc_match[1], 'GC' + gc_match[1])
                elif tp_match:
                    knob = {'MinThreads': 'ThreadPool_ForceMinWorkerThreads', 'MaxThreads': 'ThreadPool_ForceMaxWorkerThreads'}.get(tp_match[1])
                    knob = knob or ('HillClimbing_' + tp_match[1][13:] if tp_match[1].startswith('HillClimbing.') else 'ThreadPool_' + tp_match[1].split('.')[-1])
                else:
                    knob = None
                if knob and {f'dotnet_{knob}'.lower(), f'complus_{knob}'.lower()} & build_env_names:
                    raise ValueError(f"{self.module}:build_env sets DOTNET_/COMPlus_{knob}, which overrides sdk_runtimeconfig {target}:{name} in every process; use one of them.")
        self.vbcs_patch = Params.get(self.module, 'vbcs_patch').strip()
        if self.vbcs_patch not in ('0', '1', '2', '3', '4', '5'):
            raise ValueError(f"{self.module}:vbcs_patch must be 0, 1, 2, 3, 4 or 5, got {self.vbcs_patch!r}.")
        self.cpu_bench = Params.get(self.module, 'cpu_bench') == '1'
        self.vbcs_shards = int(Params.get(self.module, 'vbcs_shards'))
        if not 0 <= self.vbcs_shards <= 64:
            raise ValueError(f"{self.module}:vbcs_shards must be between 0 and 64, got {self.vbcs_shards}.")
        self.oss_bench = Params.get(self.module, 'oss_bench').strip()
        if self.oss_bench and not re.fullmatch(r'[A-Za-z0-9_.-]+(,[A-Za-z0-9_.-]+)*', self.oss_bench):
            raise ValueError(f"{self.module}:oss_bench must be comma-separated repository names without spaces, got {self.oss_bench!r}.")
        self.oss_bench_per_block = int(Params.get(self.module, 'oss_bench_per_block'))
        if not 1 <= self.oss_bench_per_block <= 20:
            raise ValueError(f"{self.module}:oss_bench_per_block must be between 1 and 20, got {self.oss_bench_per_block}.")
        self.oss_bench_variants = Params.get(self.module, 'oss_bench_variants').strip()
        m = re.fullmatch(r'(orig|buffered|pooled|rebuilt|fsopt|fsopta):(buffered|pooled|rebuilt|fsopt|fsopta)', self.oss_bench_variants)
        if not m or m[1] == m[2]:
            raise ValueError(f"{self.module}:oss_bench_variants must be A:B with A in orig|buffered|pooled|rebuilt|fsopt|fsopta, B in buffered|pooled|rebuilt|fsopt|fsopta and A != B, got {self.oss_bench_variants!r}.")
        self.power_policy = Params.get(self.module, 'power_policy').strip().lower()
        if self.power_policy not in ('', 'perf', 'pcore'):
            raise ValueError(f"{self.module}:power_policy must be empty, 'perf' or 'pcore', got {self.power_policy!r}.")
        self.vbcs_priority = Params.get(self.module, 'vbcs_priority').strip().lower()
        if self.vbcs_priority not in ('', 'belownormal', 'abovenormal'):
            raise ValueError(f"{self.module}:vbcs_priority must be empty, 'belownormal' or 'abovenormal', got {self.vbcs_priority!r}.")
        self.msbuild_priority = Params.get(self.module, 'msbuild_priority').strip().lower()
        if self.msbuild_priority not in ('', 'abovenormal'):
            raise ValueError(f"{self.module}:msbuild_priority must be empty or 'abovenormal', got {self.msbuild_priority!r}.")
        self.csc_yield = Params.get(self.module, 'csc_yield').strip()
        if self.csc_yield not in ('0', '1', '2'):
            raise ValueError(f"{self.module}:csc_yield must be 0, 1 or 2, got {self.csc_yield!r}.")
        if (self.vbcs_priority or self.msbuild_priority or self.csc_yield != '0') and (self.cpu_bench or self.oss_bench):
            raise ValueError(f"{self.module}:vbcs_priority, msbuild_priority and csc_yield apply to the Aspire build only; they cannot be combined with cpu_bench or oss_bench.")
        self.roslyn_log = Params.get(self.module, 'roslyn_log') == '1'
        self.srvops_bench = Params.get(self.module, 'srvops_bench') == '1'
        if self.srvops_bench and not self.roslyn_log:
            raise ValueError(f"{self.module}:srvops_bench replays the last build from this run's Roslyn compiler-server logs; it requires {self.module}:roslyn_log=1.")
        if self.srvops_bench and (self.cpu_bench or self.oss_bench):
            raise ValueError(f"{self.module}:srvops_bench applies to the Aspire build only; it cannot be combined with cpu_bench or oss_bench.")
        self.cpu_account = Params.get(self.module, 'cpu_account') == '1'
        if self.cpu_account and self.cpu_bench:
            raise ValueError(f"{self.module}:cpu_account accounts the CPU time of builds (Aspire or oss_bench); it cannot be combined with cpu_bench.")
        self.codegen_release = Params.get(self.module, 'codegen_release') == '1'
        self.catalog_skip = Params.get(self.module, 'catalog_skip') == '1'
        self.devdrive_inputs = Params.get(self.module, 'devdrive_inputs').strip().rstrip(':\\').upper()
        if self.devdrive_inputs and not re.fullmatch(r'[A-Z]', self.devdrive_inputs):
            raise ValueError(f"{self.module}:devdrive_inputs must be a drive letter (e.g. E), got {self.devdrive_inputs!r}.")
        if self.devdrive_inputs and (self.cpu_bench or self.oss_bench):
            raise ValueError(f"{self.module}:devdrive_inputs applies to the Aspire build only; it cannot be combined with cpu_bench or oss_bench.")
        self.devdrive_cleanup = Params.get(self.module, 'devdrive_cleanup').strip().rstrip(':\\').upper()
        if self.devdrive_cleanup and not re.fullmatch(r'[A-Z]', self.devdrive_cleanup):
            raise ValueError(f"{self.module}:devdrive_cleanup must be a drive letter (e.g. E), got {self.devdrive_cleanup!r}.")
        if self.devdrive_cleanup and self.devdrive_inputs:
            raise ValueError(f"{self.module}:devdrive_cleanup removes what devdrive_inputs uses; do not combine them.")
        if (self.codegen_release or self.catalog_skip) and (self.cpu_bench or self.oss_bench):
            raise ValueError(f"{self.module}:codegen_release and catalog_skip apply to the Aspire build only; they cannot be combined with cpu_bench or oss_bench.")
        self.illink_analyzers = Params.get(self.module, 'illink_analyzers').strip().lower()
        if self.illink_analyzers not in ('', 'off', 'new'):
            raise ValueError(f"{self.module}:illink_analyzers must be empty, 'off' or 'new', got {self.illink_analyzers!r}.")
        if self.illink_analyzers and (self.cpu_bench or self.oss_bench):
            raise ValueError(f"{self.module}:illink_analyzers applies to the Aspire build only; it cannot be combined with cpu_bench or oss_bench.")
        self.etw_build_trace = Params.get(self.module, 'etw_build_trace').strip()
        if self.etw_build_trace:
            if not re.fullmatch(r'[A-Za-z0-9_.-]+', self.etw_build_trace):
                raise ValueError(f"{self.module}:etw_build_trace must be a WPR profile file name from providers\\ or a built-in WPR profile name, got {self.etw_build_trace!r}.")
            if 'etl_trace' in re.split(r'[\s,]+', Params.get('global', 'tools') or ''):
                raise ValueError(f"{self.module}:etw_build_trace runs its own WPR session; it cannot be combined with the etl_trace tool.")
            if self.cpu_bench or self.oss_bench:
                raise ValueError(f"{self.module}:etw_build_trace applies to the Aspire build only; it cannot be combined with cpu_bench or oss_bench.")
        drive = Params.get(self.module, 'workload_drive').strip()
        if drive:
            match = re.fullmatch(r'([A-Za-z]):?\\?', drive)
            if not match:
                raise ValueError(f"{self.module}:workload_drive must be a DUT drive letter such as 'E:', got {drive!r}.")
            drive = match[1].upper() + ":"
            if drive == ntpath.splitdrive(self.dut_exec_path)[0].upper():
                drive = ""
        self.drive_arg = f" -WorkloadDrive {drive}" if drive else ""
        prep_suffix = self.prep_version + (f"_{drive[0]}" if drive else "")

        self.target = f"{self.dut_exec_path}\\{self.resources}"

        # Always upload resources so run/teardown scripts match this checkout even when
        # prep is skipped (e.g. switching between branches that use different prep_versions).
        logging.info(f"Uploading test files to {self.target}")
        self._upload(f"scenarios\\windows\\{self.module}\\{self.resources}", self.dut_exec_path)
        self.etw_build_trace_arg = self.etw_build_trace
        if self.etw_build_trace.lower().endswith('.wprp'):
            self._upload(self.resolve("providers\\" + self.etw_build_trace), self.dut_exec_path)
            self.etw_build_trace_arg = f"{self.dut_exec_path}\\{self.etw_build_trace}"

        # Test if already set up
        if self.checkPrepStatus([self.module + prep_suffix]):
            logging.info("Preparing for first use.")

            # Excute prep script
            logging.info("Executing prep, this make take 10-15 minutes...")
            try:
                self._call(["pwsh", f"{self.target}\\{self.module}_prep.ps1{self.drive_arg}"])
            finally:
                self._copy_data_from_remote(self.result_dir)
            self.createPrepStatusControlFile(prep_suffix)

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        core.app_scenario.Scenario.setUp(self)


    def runTest(self):
        start_time = datetime.now().astimezone().isoformat()
        run_args = self.drive_arg + (" -binlog" if self.binlog else "")
        if self.defender_exclusion != '0':
            run_args += " -defenderExclusion"
        if self.defender_exclusion == '2':
            run_args += " -defenderProcessExclusion"
        if self.skip_playwright_browser_install:
            run_args += " -skipPlaywrightBrowserInstall"
        if self.max_cpu_count > 0:
            run_args += f" -maxCpuCount {self.max_cpu_count}"
        if self.build_env:
            run_args += f" -buildEnv {self.build_env}"
        if self.sdk_runtimeconfig:
            run_args += f" -sdkRuntimeConfig {self.sdk_runtimeconfig}"
        if self.power_policy:
            run_args += f" -powerPolicy {self.power_policy}"
        priority_classes = {'belownormal': 'BelowNormal', 'abovenormal': 'AboveNormal'}
        if self.vbcs_priority:
            run_args += f" -vbcsPriority {priority_classes[self.vbcs_priority]}"
        if self.msbuild_priority:
            run_args += f" -msbuildPriority {priority_classes[self.msbuild_priority]}"
        if self.csc_yield != '0':
            run_args += " -cscYield " + {'1': 'attribute', '2': 'task'}[self.csc_yield]
        if self.roslyn_log:
            run_args += " -roslynLog"
        if self.codegen_release:
            run_args += " -codegenRelease"
        if self.catalog_skip:
            run_args += " -catalogSkip"
        if self.illink_analyzers:
            run_args += f" -illinkAnalyzers {self.illink_analyzers}"
        if self.devdrive_inputs:
            run_args += f" -devDriveInputs {self.devdrive_inputs}"
        if self.devdrive_cleanup:
            run_args += f" -devDriveCleanup {self.devdrive_cleanup}"
        if Params.get(self.module, 'etw_rearm_sampling') == '1':
            run_args += " -etwRearmSampling"
        if self.vbcs_patch != '0':
            run_args += " -vbcsPatch"
        if self.vbcs_patch == '2':
            run_args += " -vbcsPatchVariant pooled"
        if self.vbcs_patch == '3':
            run_args += " -vbcsPatchVariant rebuilt"
        if self.vbcs_patch == '4':
            run_args += " -vbcsPatchVariant fsopt"
        if self.vbcs_patch == '5':
            run_args += " -vbcsPatchVariant fsopta"
        if self.cpu_bench:
            run_args += " -cpuBench"
        if self.vbcs_shards > 1:
            run_args += f" -vbcsShards {self.vbcs_shards}"
        if self.oss_bench:
            # One call does all repositories and blocks; it can take hours, so lift _call's 30-minute default.
            # With cpu_account, the OSS bench accounts every measured build itself (cpu_account\cpu-account.dll).
            oss_cpu_account_args = " -ossBenchCpuAccount" if self.cpu_account else ""
            logging.info(f"Running OSS bench: {self.oss_bench} ({self.oss_bench_variants}, {self.oss_bench_per_block} builds per block{', CPU accounting' if self.cpu_account else ''})")
            self._call(["pwsh", f"{self.target}\\{self.module}_run.ps1 -startTime {start_time}{run_args} -ossBench {self.oss_bench} -ossBenchPerBlock {self.oss_bench_per_block} -ossBenchVariants {self.oss_bench_variants}{oss_cpu_account_args}"], timeout=14400)
            return
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            # Restart MSBuild nodes and compiler servers before the first (warm-up) loop so they run with this study's settings.
            first_loop_args = " -shutdownBuildServers" if i == 0 else ""
            last_loop = i == int(self.loops) - 1
            # After the last (warm) build, replay the file-system operations of its compilations.
            last_loop_args = " -srvopsBench" if self.srvops_bench and last_loop else ""
            if self.etw_build_trace and last_loop:
                last_loop_args += f" -etwBuildTrace {self.etw_build_trace_arg}"
            # CPU time by process role during this loop's timed build, in hobl_data\cpu_account\loop<N>.
            cpu_account_args = f" -cpuAccountLoop {i + 1}" if self.cpu_account else ""
            self._call(["pwsh", f"{self.target}\\{self.module}_run.ps1 -startTime {start_time}{run_args}{first_loop_args}{last_loop_args}{cpu_account_args}"])


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        core.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        self._call(["pwsh", f"{self.target}\\{self.module}_teardown.ps1{self.drive_arg}"])


    def kill(self):
        try:
            logging.debug("Killing command shell")
            self._kill("cmd.exe")
        except:
            pass

