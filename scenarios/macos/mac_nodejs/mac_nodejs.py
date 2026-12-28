# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

##
# Node JS building Workload
##

import logging
import core.app_scenario
from core.parameters import Params
from utilities.open_source import nodejs_scenario

class MacNodejs(core.app_scenario.Scenario):

    module = __module__.split('.')[-1]
    prep_version = "5"
    resources = module + "_resources"


    # Set default parameters
    Params.setDefault(module, 'loops', '1')
    nodejs_scenario.register(module)


    def setUp(self):
        # Get parameters
        self.platform = Params.get('global', 'platform')
        self.loops = Params.get(self.module, 'loops')

        self.target = f"{self.dut_exec_path}/{self.resources}"
        nodejs_scenario.stage(self, 'macos', 'sh')

        # Call base class setUp() to dump config, call tool callbacks, and start measurment
        core.app_scenario.Scenario.setUp(self)


    def prepare_tools(self):
        # Create SUDO_ASKPASS helper script to automate sudo password entry
        self._call(["zsh", f"-c \"echo '#!/bin/sh\necho {self.password}' > {self.dut_exec_path}/get_password.sh\""])
        self._call(["zsh", f"-c \"chmod 700 {self.dut_exec_path}/get_password.sh\""])
        args = " --tools-only" if self.aligned else ""
        self._call(["zsh", f"{self.target}/{self.module}_prep.sh{args}"])


    def run_aligned(self, action, loop=1):
        args = f"--aligned {action}"
        if action == 'build':
            args += f" --jobs {self.jobs} --loop {loop}"
            if self.profile:
                args += " --profile"
        self._call(["zsh", f"{self.target}/{self.module}_run.sh {args}"], timeout=3600)


    def runTest(self):
        for i in range(int(self.loops)):
            logging.info(f"Running loop {i + 1}")
            if self.aligned:
                self.run_aligned('build', i + 1)
                continue
            self._call(["zsh", f"{self.target}/{self.module}_run.sh"])


    def tearDown(self):
        logging.info("Performing teardown.")
        # Call base class tearDown() to stop measurment, copy back data from DUT, and call tool callbacks
        core.app_scenario.Scenario.tearDown(self)

        logging.info("Executing teardown script.")
        if self.aligned:
            return self.run_aligned('clean')
        self._call(["zsh", f"{self.target}/{self.module}_teardown.sh"])

    def kill(self):
        return
