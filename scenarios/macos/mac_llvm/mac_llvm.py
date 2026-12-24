# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# LLVM Building Workload (macOS)
##

import logging
import os
import re
import scenarios.app_scenario
from parameters import Params
import time

class MacLlvm(scenarios.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "6"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '1')
    Params.setDefault(module, 'aligned_jobs', '', desc="Positive Ninja job count opts into the AArch64-only recipe on a provisioned Apple Silicon DUT.")
    Params.setDefault(module, 'aligned_profile', '0', desc="Diagnostic Ninja logs instead of timing. Requires aligned_jobs.", valOptions=['0', '1'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.aligned_jobs = Params.get(self.module, 'aligned_jobs').strip()
        self.aligned_profile = Params.get(self.module, 'aligned_profile')
        if self.aligned_profile not in ('0', '1') or (self.aligned_profile == '1' and not self.aligned_jobs):
            raise ValueError('aligned_profile must be 0 or 1 and profiling requires aligned_jobs.')

        if self.aligned_jobs:
            if not re.fullmatch(r'[1-9][0-9]*', self.aligned_jobs) or int(self.loops) < 1:
                raise ValueError('Aligned LLVM requires positive integer aligned_jobs and loops.')
            self.target = f"{self.dut_exec_path}/llvm_aligned"
            self._upload(r"utilities\open_source\llvm_aligned", self.dut_exec_path)
            try:
                self._call_aligned(0)
            finally:
                self._copy_data_from_remote(self.result_dir)
            return scenarios.app_scenario.Scenario.setUp(self)

        self.target = f"{self.dut_exec_path}/{self.resources}"

        # Test if already set up
        if self.checkPrepStatus([self.module + self.prep_version]):
            logging.info("Preparing for first use.")

            # Create SUDO_ASKPASS helper script to automate sudo password entry
            self._call(["zsh", f"-c \"echo '#!/bin/sh\necho {self.password}' > {self.dut_exec_path}/get_password.sh\""])
            self._call(["zsh", f"-c \"chmod 700 {self.dut_exec_path}/get_password.sh\""])

            # Copy over resources to DUT
            logging.info(f"Uploading test files to {self.target}")
            self._upload(f"scenarios\\MacOS\\{self.module}\\{self.resources}", self.dut_exec_path)

            # Execute prep script
            logging.info("Executing prep, this may take 15-30 minutes (cloning LLVM + configuring CMake)...")
            try:
                self._call(["zsh", f"{self.target}/{self.module}_prep.sh"])
            finally:
                self._copy_data_from_remote(self.result_dir)
            self.createPrepStatusControlFile(self.prep_version)

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        scenarios.app_scenario.Scenario.setUp(self)


    def _call_aligned(self, loop):
        profile = ' --profile' if self.aligned_profile == '1' else ''
        self._call(["/usr/bin/python3", f'"{self.target}/driver.py" {self.aligned_jobs} {loop} "{self.dut_data_path}"{profile}'],
                   timeout=3600)

    def runTest(self):
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            if self.aligned_jobs:
                self._call_aligned(i + 1)
                continue
            # Disable fail_on_exception because ninja build output includes LLVM source
            # filenames containing "Exception" (e.g., exception handling code), which
            # triggers a false positive in _call's output scanning.
            self._call(["zsh", f"{self.target}/{self.module}_run.sh"], fail_on_exception=False)


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        scenarios.app_scenario.Scenario.tearDown(self)


    def kill(self):
        return
        try:
            logging.debug("Killing command shell")
            # self._kill("zsh")
        except:
            pass
