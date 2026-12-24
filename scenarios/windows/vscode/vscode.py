# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# VS Code Build Workload
##

import logging
import scenarios.app_scenario
from parameters import Params

class Vscode(scenarios.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "11"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '1')
    Params.setDefault(module, 'mode', 'clean', valOptions=['clean', 'incremental'])
    Params.setDefault(module, 'diagnostic', 'none', valOptions=['none', 'etw', 'outputs', 'verify_opt'])
    Params.setDefault(module, 'layout', 'default', valOptions=['default', 'C', 'D'])
    Params.setDefault(module, 'exclusions', '0', valOptions=['0', '1'])
    Params.setDefault(module, 'opt', 'none', valOptions=['none', 'draft_a', 'step1', 'draft_a+step1', 'draft_a_tsgo', 'draft_a_tsgo+step1', 'step2', 'draft_a+step2'])


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')
        self.mode = Params.get(self.module, 'mode')
        self.diagnostic = Params.get(self.module, 'diagnostic')
        if self.diagnostic not in ('none', 'etw', 'outputs', 'verify_opt'):
            raise ValueError("Invalid diagnostic")
        self.layout = Params.get(self.module, 'layout')
        self.exclusions = Params.get(self.module, 'exclusions')
        self.opt = Params.get(self.module, 'opt')
        if self.opt not in ('none', 'draft_a', 'step1', 'draft_a+step1', 'draft_a_tsgo', 'draft_a_tsgo+step1', 'step2', 'draft_a+step2'):
            raise ValueError("Invalid opt")
        if self.layout not in ('default', 'C', 'D') or self.exclusions not in ('0', '1'):
            raise ValueError("Invalid P4 layout")
        if self.layout != 'default' and (self.diagnostic == 'etw' or self.mode != 'clean'):
            raise ValueError("Explicit layout requires clean runs without ETW")
        if self.layout == 'default' and self.exclusions != '0':
            raise ValueError("Temporary exclusions require a dedicated P4 layout")
        if self.diagnostic == 'verify_opt' and (self.opt == 'none' or self.mode != 'clean'):
            raise ValueError("diagnostic=verify_opt requires clean mode and opt != none")
        if int(self.loops) < 1 or self.mode not in ('clean', 'incremental'):
            raise ValueError("Expected positive loops and mode=clean or incremental")

        self.target = f"{self.dut_exec_path}\\{self.resources}"
        # The prep marker is shared by checkouts, but their runners need not be identical.
        logging.info(f"Uploading test files to {self.target}")
        self._upload(f"scenarios\\windows\\{self.module}\\{self.resources}", self.dut_exec_path)
        self._upload("scenarios\\common\\vscode_benchmark", self.dut_exec_path)

        # Test if already set up
        if self.checkPrepStatus([self.module + self.prep_version]):
            logging.info("Preparing for first use.")

            # Execute prep script
            logging.info("Executing prep, this may take 30-60 minutes...")
            try:
                self._call(["pwsh", f"{self.target}\\{self.module}_prep.ps1"], timeout = 3600)
            finally:
                self._copy_data_from_remote(self.result_dir)
            self.createPrepStatusControlFile(self.prep_version)

        # Call base class setUp() to dump config, call tool callbacks, and start measurement
        scenarios.app_scenario.Scenario.setUp(self)


    def runTest(self):
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            args = (f"{self.target}\\{self.module}_run.ps1 -Loop {i + 1} -Mode {self.mode} "
                    f"-Diagnostic {self.diagnostic} -Layout {self.layout} -Exclusions {self.exclusions} -Opt {self.opt}")
            self._call(["pwsh", args], timeout=3600)


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurement, copy back data from DUT, and call tool callbacks
        try:
            scenarios.app_scenario.Scenario.tearDown(self)
        finally:
            logging.info("Executing teardown script.")
            self._call(["pwsh", f"{self.target}\\{self.module}_teardown.ps1 -Layout {self.layout}"])


    def kill(self):
        try:
            logging.debug("Killing powershell shell")
            self._kill("pwsh.exe")
        except:
            pass
        try:
            logging.debug("Killing node processes")
            self._kill("node.exe")
        except:
            pass
