# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# nodejs building Workload
##

import logging
import core.app_scenario
from core.parameters import Params
from utilities.open_source import nodejs_scenario
from datetime import datetime

class Nodejs(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "8"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '1')
    nodejs_scenario.register(module)


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')

        self.target = f"{self.dut_exec_path}\\{self.resources}"

        nodejs_scenario.stage(self, 'windows', 'ps1')

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        core.app_scenario.Scenario.setUp(self)


    def prepare_tools(self):
        args = " -ToolsOnly" if self.aligned else ""
        self._call(["pwsh", f"{self.target}\\{self.module}_prep.ps1{args}"], timeout=3600)


    def run_aligned(self, action, loop=1):
        args = f"-AlignedAction {action}"
        if getattr(self, 'workload_drive', ''):
            args += f" -WorkloadDrive {self.workload_drive}"
        if action == 'build':
            args += f" -Jobs {self.jobs} -Loop {loop}"
            if self.profile:
                args += " -ProfileBuild"
            if getattr(self, 'defender_exclusion', False):
                args += " -DefenderExclusion"
        self._call(["pwsh", f"{self.target}\\{self.module}_run.ps1 {args}"], timeout=3600)


    def runTest(self):
        start_time = datetime.now().astimezone().isoformat()
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            if self.aligned:
                self.run_aligned('build', i + 1)
                continue
            self._call(["pwsh", f"{self.target}\\{self.module}_run.ps1 -startTime {start_time}"], timeout = 3600)


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        core.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        if self.aligned:
            return self.run_aligned('clean')
        self._call(["pwsh", f"{self.target}\\{self.module}_teardown.ps1"])


    def kill(self):
        try:
            logging.debug("Killing powershell shell")
            self._kill("pwsh.exe")
        except:
            pass

