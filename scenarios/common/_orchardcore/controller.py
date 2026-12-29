# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""HOBL host side. Only the standalone worker and its launcher go to the DUT."""
import ntpath
import posixpath
from pathlib import Path

from core.app_scenario import Scenario
from core.parameters import Params
from . import orchardcore_worker as worker


def defaults(module, rid):
    Params.setDefault(module, "revision", "m01", desc="Pinned OrchardCore source.", valOptions=list(worker.PINS))
    Params.setDefault(module, "loops", "11", desc="Builds including the first (warm-up) iteration.")
    Params.setDefault(module, "binlog", "0", desc="Diagnostic row only.", valOptions=["0", "1"])
    Params.setDefault(module, "roslyn", "stock", desc="Private SDK compiler server.", valOptions=["stock", "fixed"])
    Params.setDefault(module, "feed", "origin", desc="Explicit NuGet source policy.", valOptions=["origin", "mirror"])
    if rid == "win-arm64":
        Params.setDefault(module, "workload_drive", "", desc="Drive letter including colon; default: script drive.")
        Params.setDefault(module, "filesystem", "auto", desc="Require a specific volume format.",
                          valOptions=["auto", "NTFS", "ReFS"])
        Params.setDefault(module, "defender_exclusion", "0", desc="Reversible Defender path exclusion during run.",
                          valOptions=["0", "1"])


class MatchedBuild(Scenario):
    prep_version = worker.VERSION

    def setUp(self):
        windows = self.rid == "win-arm64"
        self.platform = Params.get("global", "platform")
        if self.platform.lower() != ("windows" if windows else "macos"):
            raise ValueError("OrchardCore scenario does not match the DUT platform")
        path = ntpath if windows else posixpath
        drive = ""
        self.defender_exclusion = "0"
        if windows:
            drive = Params.get(self.module, "workload_drive") or ntpath.splitdrive(self.dut_exec_path)[0]
            self.defender_exclusion = Params.get(self.module, "defender_exclusion")
            if self.defender_exclusion not in ("0", "1"):
                raise ValueError("defender_exclusion must be 0 or 1")
        options = worker.Options(self.rid, Params.get(self.module, "revision"), drive,
                                 Params.get(self.module, "roslyn"), Params.get(self.module, "feed"),
                                 Params.get(self.module, "loops"), Params.get(self.module, "binlog"),
                                 Params.get(self.module, "filesystem") if windows else "auto")
        self.exclusion_root = (
            f"{options.drive}\\hobl_oc\\{worker.VERSION}_{options.revision}_{options.roslyn[0]}{options.feed[0]}"
            if windows else ""
        )
        folder = Path(__file__).parent
        for name in (["orchardcore_worker.py", "orchardcore_launch.ps1"] if windows else ["orchardcore_worker.py"]):
            self._upload(str(folder / name), self.dut_exec_path, check_modified=False)

        if options.roslyn == "fixed":
            payload = self.resolve("downloads/net_aspire/VBCSCompiler.dll")
            worker.check_hash(Path(payload), worker.FIXED)
            dest = path.join(self.dut_exec_path, "orchardcore_payload")
            self._remote_make_dir(dest)
            self._upload(str(payload), dest, check_modified=False)

        if windows:
            self.launcher = ["pwsh", f'-NoProfile -NonInteractive -File "{self.dut_exec_path}\\orchardcore_launch.ps1"']
        else:
            self.launcher = ["/usr/bin/python3", f'-I -B "{self.dut_exec_path}/orchardcore_worker.py"']
        self.arguments = f'{options.arguments()} "{self.dut_data_path}"'
        suffix = options.identity
        cold = not self.prep_status_enable or self.checkPrepStatus([self.module + suffix])
        try:
            self._invoke("prep" if cold else "restore")
        except Exception:
            self._copy_data_from_remote(self.result_dir)
            raise
        if cold and self.prep_status_enable:
            self.createPrepStatusControlFile(suffix)
        super().setUp()

    def _invoke(self, phase):
        program, launcher = self.launcher
        extra = ""
        if self.rid == "win-arm64" and phase == "run" and getattr(self, "defender_exclusion", "0") == "1":
            extra = f' -DefenderExclusion -ExclusionRoot "{self.exclusion_root}"'
        self._call([program, f"{launcher}{extra} {phase} {self.arguments}"], timeout=14400)

    def runTest(self):
        if not self.prep_run_only:
            self._invoke("run")

    def kill(self):
        # Never terminate other dotnet processes on the device.
        pass
