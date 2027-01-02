# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# .NET Apire Compiling Workload
##

import logging
import os
import re
import core.app_scenario
from core.parameters import Params
from datetime import datetime

class NetAspire(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "10"
    resources = module + "_resources"
    proto_overlays = ['off', 'roslyn_base', 'roslyn_opt', 'sdk_base', 'sdk_opt', 'all_base', 'all_opt']


    # Set default parameters
    Params.setDefault(module, 'loops', '4')
    Params.setDefault(module, 'binlog', '0', desc="Collect an MSBuild binary log for each build (adds overhead).", valOptions=['0', '1'])
    Params.setDefault(module, 'workload_drive', '',
                      desc="Lab only: explicit OS drive (NTFS control) or ReFS drive for source, packages and TEMP. Empty keeps the default layout.")
    Params.setDefault(module, 'roslyn_variant', 'A',
                      desc="A: stock SDK; B: replace only VBCSCompiler.dll; C: isolated Roslyn main toolset.",
                      valOptions=['A', 'B', 'C'])
    Params.setDefault(module, 'roslyn_log', '0',
                      desc="Capture Roslyn request logs and per-build CPU usage. Diagnostics add overhead.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'vbcs_shards', '1', desc="Lab only: compiler servers per task.", valOptions=['1', '4'])
    Params.setDefault(module, 'illink_analyzers', 'default', desc="Lab only: use the pinned ILLink analyzer pair.",
                      valOptions=['default', 'new', 'control', 'valueset'])
    Params.setDefault(module, 'factorial', 'off',
                      desc="Lab only: matched timing, analyzer diagnostics, or profiling without ReportAnalyzer.",
                      valOptions=['off', 'timing', 'diagnostic', 'profile'])
    Params.setDefault(module, 'cpu_account', '0', desc="Profile mode: collect process CPU seconds around each build.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'wpr_cpu', '0', desc="Profile mode: additionally trace the last warm build with WPR.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'msbuild_batch', 'off', desc="Lab only: private MSBuild log packet budget in bytes.",
                      valOptions=['off', '0', '65536'])
    Params.setDefault(module, 'proto_overlay', 'off', desc="Lab only: bundled DLLs for a private IPC SDK with variant A.",
                      valOptions=proto_overlays)
    Params.setDefault(module, 'ipc_counts', '0', desc="Lab only: collect worker packet/write counts instead of timing.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'defender_exclusion', '0',
                      desc="Lab only: temporarily exclude the Aspire, NuGet and dotnet directories.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'msbuild_windows_threadpool', '0',
                      desc="Lab only: use the Windows thread pool for MSBuild, not the compiler server.",
                      valOptions=['0', '1'])

    def _recover_roslyn(self):
        if any(self._check_remote_file_exists(f"net_aspire_{name}.pending")
               for name in ('roslyn', 'paths', 'msbuild', 'shards')):
            if self.ipc_batch != 'off':
                self.fail("Resolve pending SDK or protection changes before private IPC experiments")
            self._call(["pwsh", f"{self.target}\\net_aspire_roslyn.ps1 -Variant Recover"])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.binlog = Params.get(self.module, 'binlog') == '1'
        drive = Params.get(self.module, 'workload_drive')
        self.drive_arg = ""
        prep_suffix = self.prep_version
        if drive:
            if not re.fullmatch(r'[A-Za-z](?::\\?)?', drive):
                self._assert("net_aspire:workload_drive must be a local drive letter, e.g. D:")
            drive = drive[0].upper() + ':'
            self.drive_arg = f" -WorkloadDrive {drive}"
            prep_suffix += f"_drive_{drive[0]}"
            logging.info("Aspire workload drive %s, prep marker %s%s", drive, self.module, prep_suffix)
        self.roslyn = Params.get(self.module, 'roslyn_variant')
        self.experiment_args = ""
        for option, switch in [('defender_exclusion', '-DefenderExclusion'),
                               ('roslyn_log', '-RoslynLog'),
                               ('cpu_account', '-CpuAccount'),
                               ('wpr_cpu', '-WprCpu'),
                               ('msbuild_windows_threadpool', '-MSBuildWindowsThreadPool')]:
            value = Params.get(self.module, option)
            if value not in ('0', '1'):
                self.fail(f"net_aspire:{option} must be 0 or 1")
            if value == '1':
                self.experiment_args += f" {switch}"
        shards = Params.get(self.module, 'vbcs_shards')
        analyzers = Params.get(self.module, 'illink_analyzers')
        if shards not in ('1', '4') or analyzers not in ('default', 'new', 'control', 'valueset'):
            self.fail("Invalid compiler shard count or analyzer selection")
        if shards == '4':
            self.experiment_args += " -FourShards"
        if analyzers in ('new', 'control', 'valueset'):
            self.experiment_args += f" -NewILLink -ILLinkFlavor {analyzers}"
        self.factorial = Params.get(self.module, 'factorial')
        if self.factorial not in ('off', 'timing', 'diagnostic', 'profile'):
            self.fail("Invalid net_aspire:factorial mode")
        cpu_account = Params.get(self.module, 'cpu_account') == '1'
        self.ipc_batch = Params.get(self.module, 'msbuild_batch')
        overlay = Params.get(self.module, 'proto_overlay')
        self.ipc_args = ""
        counts = Params.get(self.module, 'ipc_counts')
        if self.ipc_batch not in ('off', '0', '65536') or counts not in ('0', '1'):
            self.fail("Invalid MSBuild IPC settings")
        if overlay not in self.proto_overlays:
            self.fail("Invalid net_aspire:proto_overlay")
        if overlay != 'off' and (self.ipc_batch == 'off' or self.roslyn != 'A'):
            self.fail("proto_overlay requires roslyn_variant=A and a private msbuild_batch budget")
        if self.ipc_batch != 'off':
            tools = set((Params.get('global', 'tools') or '').replace(',', ' ').split())
            if ((overlay == 'off' and self.roslyn != 'B') or analyzers not in ('new', 'control', 'valueset')
                    or self.binlog or int(self.loops) < 2
                    or Params.get('global', 'trace') != '0' or Params.getCalculated('trace_providers').strip()
                    or not tools.issubset({'auto_recharge', 'display', 'audio_volume', 'run_report', 'power_mode'})
                    or (Params.get(self.module, 'wpr_cpu') == '1' and (self.factorial != 'profile' or not cpu_account))
                    or (self.factorial, counts, cpu_account) not in (
                        ('timing', '0', False), ('profile', '1', False), ('profile', '0', True))):
                self.fail("IPC requires B or A with proto_overlay, pinned ILLink and separate timing, packet-count or CPU-only rows, without tracing")
            self.ipc_args = f" -MSBuildBatch {self.ipc_batch}"
            if overlay != 'off':
                self.ipc_args += f" -ProtoOverlay {overlay}"
            self.experiment_args += self.ipc_args
            if counts == '1':
                self.experiment_args += " -IpcCounts"
        elif counts == '1':
            self.fail("ipc_counts requires a private msbuild_batch budget")
        if cpu_account and self.factorial != 'profile':
            self.fail("cpu_account=1 requires factorial=profile")
        if self.factorial == 'profile' and not (cpu_account or self.binlog or counts == '1'):
            self.fail("factorial=profile requires cpu_account=1, binlog=1 or ipc_counts=1")
        if Params.get(self.module, 'wpr_cpu') == '1':
            tools = set((Params.get('global', 'tools') or '').replace(',', ' ').split())
            non_tracing_tools = {'auto_recharge', 'display', 'audio_volume', 'run_report', 'power_mode'}
            if (not cpu_account or int(self.loops) < 2 or Params.get('global', 'trace') != '0'
                    or Params.getCalculated('trace_providers').strip()
                    or not tools.issubset(non_tracing_tools)):
                self.fail("wpr_cpu requires cpu_account=1, two or more loops, global:trace=0 and no competing trace tool")
        if self.factorial != 'off':
            if (not drive or self.roslyn not in ('A', 'B') or shards != '1' or
                    any(Params.get(self.module, key) != '0' for key in
                        ('msbuild_windows_threadpool', 'roslyn_log'))):
                self.fail("Factorial rows require an explicit workload drive, A/B, one server, default pool, no request log")
            if self.binlog and self.factorial == 'timing':
                self.fail("Factorial timing rows cannot collect binlogs")
        payloads = {'A': None, 'B': 'VBCSCompiler.dll', 'C': 'roslyn-main.zip'}
        if self.roslyn not in payloads:
            self.fail("net_aspire:roslyn_variant must be A, B or C")

        self.target = f"{self.dut_exec_path}\\{self.resources}"

        # Upload resources on every run, not only before prep. Prep is skipped when its marker
        # already exists on the DUT, which would leave the run/teardown scripts from whichever
        # branch uploaded last.
        logging.info(f"Uploading test files to {self.target}")
        self._upload(f"scenarios\\windows\\{self.module}\\{self.resources}", self.dut_exec_path)
        self._recover_roslyn()
        if self._check_remote_file_exists("ppm_core_parking_epp_sched.pending"):
            self._call(["powershell.exe", f'-NoProfile -ExecutionPolicy Bypass -File '
                       f'"{self.dut_exec_path}\\ppm_core_parking_epp_sched.ps1" -Action Restore'])
        if payloads[self.roslyn]:
            payload = self.resolve(os.path.join('downloads', self.module, payloads[self.roslyn]))
            self._upload(str(payload), self.target, check_modified=False)

        # Test if already set up
        if self.checkPrepStatus([self.module + prep_suffix]):
            if self.ipc_batch != 'off':
                self.fail("Private IPC rows require an already prepared workload; refusing system SDK prep")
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
        if self.factorial != 'off':
            run_args += f" -Factorial {self.factorial}"
        if self.factorial != 'off' or self.roslyn != 'A' or self.experiment_args:
            loops = int(self.loops)
            logging.info("Running Roslyn variant %s, %d builds", self.roslyn, loops)
            self._call(["pwsh", f"{self.target}\\net_aspire_roslyn.ps1 -Variant {self.roslyn} "
                               f"-Loops {loops} -StartTime {start_time}{run_args}{self.experiment_args}"],
                       timeout=1800 * loops)
            return
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            self._call(["pwsh", f"{self.target}\\{self.module}_run.ps1 -startTime {start_time}{run_args}"])


    def tearDown(self):
        logging.info("Performing teardown.")
        if self.factorial != 'off' or self.roslyn == 'B' or self.experiment_args:
            self._recover_roslyn()
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        core.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        self._call(["pwsh", f"{self.target}\\{self.module}_teardown.ps1{self.drive_arg}{self.ipc_args}"])


    def kill(self):
        try:
            logging.debug("Killing command shell")
            self._kill("cmd.exe")
        except:
            pass

