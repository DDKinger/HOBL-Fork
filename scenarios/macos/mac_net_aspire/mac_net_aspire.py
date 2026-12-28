# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# .NET Apire Compiling Workload
##

import logging
import os
import core.app_scenario
from core.parameters import Params
import time

class MacNetAspire(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "12"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '4')
    Params.setDefault(module, 'binlog', '0', desc="Collect an MSBuild binary log for each build (adds overhead).", valOptions=['0', '1'])
    Params.setDefault(module, 'cpu_account', '0', desc="Collect per-build process CPU seconds on matched ILLink rows.",
                      valOptions=['0', '1'])
    Params.setDefault(module, 'illink_analyzers', '',
                      desc="Lab only: matched stock or pinned preview ILLink analyzer inputs. Empty keeps ordinary runs unchanged.",
                      valOptions=['', 'stock', 'new'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.binlog = Params.get(self.module, 'binlog') == '1'
        self.illink = Params.get(self.module, 'illink_analyzers')
        if self.illink not in ('', 'stock', 'new') or int(self.loops) < 1:
            raise ValueError("Expected a positive loop count and empty, stock or new illink_analyzers")
        cpu = Params.get(self.module, 'cpu_account')
        if cpu not in ('0', '1') or (cpu == '1' and not self.illink):
            raise ValueError("cpu_account must be 0 or 1; profiling requires illink_analyzers=stock or new")
        self.cpu_account = cpu == '1'

        self.target = f"{self.dut_exec_path}/{self.resources}"

        # Upload resources on every run, not only before prep. Prep is skipped when its marker
        # already exists on the DUT, which would leave the run scripts from whichever branch
        # uploaded last.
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
            self._call(["zsh", '-c "cd /Users/Shared/hobl_bin/aspire && ./dotnet.sh restore Aspire.slnx"'])
        finally:
            self._copy_data_from_remote(self.result_dir)

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        core.app_scenario.Scenario.setUp(self)


    def runTest(self):
        for i in range(int(self.loops)):
            run_args = " --binlog" if self.binlog else ""
            if self.illink:
                run_args += f" --illink-analyzers {self.illink} --loop {i + 1}"
            if self.cpu_account:
                run_args += " --cpu-account"
            logging.info(f"Running loop {i + 1}")
            self._call(["zsh", f"{self.target}/{self.module}_run.sh{run_args}"])


    def tearDown(self):
        logging.info("Performing teardown.")
        try:
            core.app_scenario.Scenario.tearDown(self)
            logging.info("Executing teardown script.")
            self._call(["zsh", '-c "cd /Users/Shared/hobl_bin/aspire && ./dotnet.sh clean Aspire.slnx"'])
        finally:
            if self.illink:
                self._call(["zsh", '-c "cd /Users/Shared/hobl_bin/aspire && ./dotnet.sh build-server shutdown"'])


    def kill(self):
        return
        try:
            logging.debug("Killing command shell")
            # self._kill("zsh")
        except:
            pass

