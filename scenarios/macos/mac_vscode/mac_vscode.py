# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# VS Code Build Workload (macOS)
##

import logging
import scenarios.app_scenario
from parameters import Params

class MacVscode(scenarios.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "18"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '1')
    Params.setDefault(module, 'mode', 'clean', valOptions=['clean', 'incremental'])
    Params.setDefault(module, 'diagnostic', 'none', valOptions=['none', 'cpu', 'outputs', 'verify_opt'])
    Params.setDefault(module, 'opt', 'none', valOptions=['none', 'draft_a', 'step1', 'draft_a+step1', 'draft_a_tsgo', 'draft_a_tsgo+step1', 'step2', 'draft_a+step2'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.mode = Params.get(self.module, 'mode')
        self.diagnostic = Params.get(self.module, 'diagnostic')
        self.opt = Params.get(self.module, 'opt')
        if self.diagnostic not in ('none', 'cpu', 'outputs', 'verify_opt'):
            raise ValueError("Invalid diagnostic")
        if self.opt not in ('none', 'draft_a', 'step1', 'draft_a+step1', 'draft_a_tsgo', 'draft_a_tsgo+step1', 'step2', 'draft_a+step2'):
            raise ValueError("Invalid opt")
        if self.diagnostic == 'verify_opt' and (self.opt == 'none' or self.mode != 'clean'):
            raise ValueError("diagnostic=verify_opt requires clean mode and opt != none")
        if int(self.loops) < 1 or self.mode not in ('clean', 'incremental'):
            raise ValueError("Expected positive loops and mode=clean or incremental")

        self.target = f"{self.dut_exec_path}/{self.resources}"
        logging.info(f"Uploading test files to {self.target}")
        self._upload(f"scenarios\\MacOS\\{self.module}\\{self.resources}", self.dut_exec_path)
        self._upload("scenarios\\common\\vscode_benchmark", self.dut_exec_path)


        # Test if already set up
        if self.checkPrepStatus([self.module + self.prep_version]):
            logging.info("Preparing for first use.")

            # Create SUDO_ASKPASS helper script to automate sudo password entry
            self._call(["zsh", f"-c \"echo '#!/bin/sh\necho {self.password}' > {self.dut_exec_path}/get_password.sh\""])
            self._call(["zsh", f"-c \"chmod 700 {self.dut_exec_path}/get_password.sh\""])

            # Execute prep script
            logging.info("Executing prep, this may take 15-30 minutes...")
            try:
                self._call(["zsh", f"{self.target}/{self.module}_prep.sh"])
            finally:
                self._copy_data_from_remote(self.result_dir)
            self.createPrepStatusControlFile(self.prep_version)

        # Call base class setUp() to dump config, call tool callbacks, and start measurement
        scenarios.app_scenario.Scenario.setUp(self)


    def runTest(self):
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            self._call(["zsh", f"{self.target}/{self.module}_run.sh {i + 1} {self.mode} {self.diagnostic} {self.opt}"], timeout=3600)


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurement, copy back data from DUT, and call tool callbacks
        scenarios.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        self._call(["zsh", f"{self.target}/{self.module}_teardown.sh"])

    def kill(self):
        try:
            logging.debug("Killing node processes")
            self._kill("node")
        except:
            pass
