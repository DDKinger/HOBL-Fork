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
import time

class MacNetAspire(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "17"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '4')
    Params.setDefault(module, 'binlog', '0', desc="Collect an MSBuild binary log for each build (adds overhead).", valOptions=['0', '1'])
    Params.setDefault(module, 'max_cpu_count', '0', desc="Experiment: limit MSBuild worker nodes for the timed build (-maxcpucount:N). 0 = MSBuild default (one node per logical CPU).")
    Params.setDefault(module, 'build_env', '', desc="Experiment: comma-separated NAME=VALUE environment variables for clean/restore/build, e.g. DOTNET_ThreadPool_UnfairSemaphoreSpinLimit=0. Build servers are restarted before the first loop so they pick the values up.")
    Params.setDefault(module, 'cpu_bench', '0', desc="Experiment: run the CPU benchmark (mac_net_aspire_resources/cpu_bench, same IL as on Windows) in each loop instead of clean/restore/build.", valOptions=['0', '1'])
    Params.setDefault(module, 'vbcs_shards', '0', desc="Experiment: spread compilations over N compiler servers instead of one, by setting SharedCompilationId from a hash of the project name (mac_net_aspire_resources/vbcs_shards.targets). 0 or 1 = one shared server (default).")
    Params.setDefault(module, 'cpu_account', '0', desc="Diagnostics: CPU time of the whole machine during each loop's timed build, by process role (mac_net_aspire_resources/cpu_account, same IL as on Windows): every process's CPU time (ps) at the start and the end of the build and once per second in between (MSBuild server and worker nodes, VBCSCompiler, dotnet build, dotnet exec tools by name, shells, antivirus, kernel, system, other), plus the system-wide busy time (host_statistics), which also covers processes that start and exit between two polls. Results in /Users/Shared/hobl_data/cpu_account/loop<N>.json, .csv, _processes.csv and _samples.csv, a CPUACCT line per build in the run log. Costs one ps per second.", valOptions=['0', '1'])
    Params.setDefault(module, 'illink_analyzers', '', desc="Experiment: the ILLink Roslyn analyzers (trim, AOT and single-file analyzers: ILLink.RoslynAnalyzer.dll of the Microsoft.NET.ILLink.Tasks package that the SDK references in IsAotCompatible, IsTrimmable and PublishAot projects), as net_aspire:illink_analyzers on Windows, with the same files. off = upper-bound control: removed from the Analyzer items of every project by mac_net_aspire_resources/illink_analyzers_off.targets (through CustomAfterDirectoryBuildTargets), restore unchanged. new = after the restore, ILLink.RoslynAnalyzer.dll and ILLink.CodeFixProvider.dll of every Microsoft.NET.ILLink.Tasks version in the build's assets files (11.0.0 and 10.0.15 with SDK 11.0.100) are replaced in the NuGet global packages folder by mac_net_aspire_resources/illink_analyzer, an official .NET 12 build that contains dotnet/runtime#134732 and #134594 (see PROVENANCE.txt); build servers are restarted (with vbcs_shards: new shard pipe names) whenever the files change, and the originals are restored (hash-checked) by the next run without new and by mac_net_aspire_teardown.sh. Both log evidence after each restore (the Analyzer items of src/Components/Aspire.Npgsql per target framework) and fail if it does not hold. Empty = unchanged.", valOptions=['', 'off', 'new'])
    Params.setDefault(module, 'srvops_bench', '0', desc="Diagnostics: write Roslyn compiler-server logs (RoslynCommandLineLogFile) to /Users/Shared/hobl_data/roslynlog in every loop and, after the last loop's timed build, replay the file-system operations of that build's compilations as the warm compiler server does them, with the same .NET calls in the same order (mac_net_aspire_resources/srvops_bench, same IL as on Windows), with 1, 4 and 8 workers and also with one attribute query per reference instead of two. Results in /Users/Shared/hobl_data/srvops, headline numbers (srvops_*) in the results CSV. Adds a few minutes after the last build; not for timing rows.", valOptions=['0', '1'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.binlog = Params.get(self.module, 'binlog') == '1'
        self.max_cpu_count = int(Params.get(self.module, 'max_cpu_count'))
        if self.max_cpu_count < 0:
            raise ValueError(f"{self.module}:max_cpu_count must be 0 (MSBuild default) or a positive node count, got {self.max_cpu_count}.")
        self.build_env = Params.get(self.module, 'build_env').strip()
        if self.build_env and not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*=[^,\s"\']*(,[A-Za-z_][A-Za-z0-9_]*=[^,\s"\']*)*', self.build_env):
            raise ValueError(f"{self.module}:build_env must be comma-separated NAME=VALUE pairs without spaces, got {self.build_env!r}.")
        self.vbcs_shards = int(Params.get(self.module, 'vbcs_shards'))
        if not 0 <= self.vbcs_shards <= 64:
            raise ValueError(f"{self.module}:vbcs_shards must be between 0 and 64, got {self.vbcs_shards}.")
        self.cpu_bench = Params.get(self.module, 'cpu_bench') == '1'
        self.srvops_bench = Params.get(self.module, 'srvops_bench') == '1'
        if self.srvops_bench and self.cpu_bench:
            raise ValueError(f"{self.module}:srvops_bench applies to the Aspire build only; it cannot be combined with cpu_bench.")
        if self.srvops_bench and 'RoslynCommandLineLogFile=' in self.build_env:
            raise ValueError(f"{self.module}:srvops_bench sets RoslynCommandLineLogFile itself; remove it from build_env.")
        self.cpu_account = Params.get(self.module, 'cpu_account') == '1'
        if self.cpu_account and self.cpu_bench:
            raise ValueError(f"{self.module}:cpu_account applies to the Aspire build only; it cannot be combined with cpu_bench.")
        self.illink_analyzers = Params.get(self.module, 'illink_analyzers').strip().lower()
        if self.illink_analyzers not in ('', 'off', 'new'):
            raise ValueError(f"{self.module}:illink_analyzers must be empty, 'off' or 'new', got {self.illink_analyzers!r}.")
        if self.illink_analyzers and self.cpu_bench:
            raise ValueError(f"{self.module}:illink_analyzers applies to the Aspire build only; it cannot be combined with cpu_bench.")

        self.target = f"{self.dut_exec_path}/{self.resources}"

        # Always upload resources so run scripts match this checkout even when prep is
        # skipped (e.g. switching between branches that use different prep_versions).
        logging.info(f"Uploading test files to {self.target}")
        self._upload(f"scenarios\\MacOS\\{self.module}\\{self.resources}", self.dut_exec_path)

        # Test if already set up
        if self.checkPrepStatus([self.module + self.prep_version]):
            logging.info("Preparing for first use.")

            # Create SUDO_ASKPASS helper script to automate sudo password entry
            self._call(["zsh", f"-c \"echo '#!/bin/sh\necho {self.password}' > {self.dut_exec_path}/get_password.sh\""])
            self._call(["zsh", f"-c \"chmod 700 {self.dut_exec_path}/get_password.sh\""])

            # Excute prep script
            logging.info("Executing prep, this make take 10-15 minutes...")
            try:
                self._call(["zsh", f"{self.target}/{self.module}_prep.sh"])
            finally:
                self._copy_data_from_remote(self.result_dir)
            self.createPrepStatusControlFile(self.prep_version)


        try:
            self._call(["zsh", '-c "cd /Users/Shared/hobl_bin/aspire_v17; ./dotnet.sh restore Aspire.slnx"'])
        finally:
            self._copy_data_from_remote(self.result_dir)

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        core.app_scenario.Scenario.setUp(self)


    def runTest(self):
        run_args = " --binlog" if self.binlog else ""
        if self.max_cpu_count > 0:
            run_args += f" --max-cpu-count {self.max_cpu_count}"
        if self.build_env:
            run_args += f" --build-env {self.build_env}"
        if self.vbcs_shards > 1:
            run_args += f" --vbcs-shards {self.vbcs_shards}"
        if self.cpu_bench:
            run_args += " --cpu-bench"
        if self.srvops_bench:
            run_args += " --roslyn-log"
        if self.illink_analyzers:
            run_args += f" --illink-analyzers {self.illink_analyzers}"
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            # Restart MSBuild nodes and compiler servers before the first (warm-up) loop so they run with this study's settings.
            first_loop_args = " --shutdown-build-servers" if i == 0 else ""
            # After the last (warm) build, replay the file-system operations of its compilations.
            last_loop_args = " --srvops-bench" if self.srvops_bench and i == int(self.loops) - 1 else ""
            # CPU time by process role during this loop's timed build, in /Users/Shared/hobl_data/cpu_account/loop<N>.
            cpu_account_args = f" --cpu-account-loop {i + 1}" if self.cpu_account else ""
            self._call(["zsh", f"{self.target}/{self.module}_run.sh{run_args}{first_loop_args}{last_loop_args}{cpu_account_args}"])

            # TODO: Do we need to call teardown script between each loop to clear cache?


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        core.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        # Puts back the ILLink analyzer files that an illink_analyzers=new run replaced in the NuGet folder (no-op otherwise).
        self._call(["zsh", f"{self.target}/{self.module}_teardown.sh"])
        self._call(["zsh", '-c "cd /Users/Shared/hobl_bin/aspire_v17; ./dotnet.sh clean Aspire.slnx"'])


    def kill(self):
        return
        try:
            logging.debug("Killing command shell")
            # self._kill("zsh")
        except:
            pass

