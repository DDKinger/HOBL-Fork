# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Offline host and worker tests. No HOBL RPC, tool installation or source download."""

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from utilities.open_source import nodejs_build as worker


SCENARIOS = Path(__file__).parents[3]
PARAMS = SimpleNamespace()


def scenario(mac=False, missing=(), **options):
    module, cls = ("mac_nodejs", "MacNodejs") if mac else ("nodejs", "Nodejs")
    path = SCENARIOS / ("macos" if mac else "windows") / module / f"{module}.py"
    spec = importlib.util.spec_from_file_location(module, path)
    host = importlib.util.module_from_spec(spec)
    values = {"platform": "MacOS" if mac else "Windows"}
    PARAMS.setDefault = lambda _, k, v, **kw: values.setdefault(k, v)
    PARAMS.get = lambda _, k: values[k]
    base = SimpleNamespace(setUp=lambda _: None, tearDown=lambda _: None)
    core = SimpleNamespace(app_scenario=SimpleNamespace(Scenario=type("Scenario", (), vars(base))))
    with patch.dict(sys.modules, {"core": core, "core.app_scenario": core.app_scenario,
                                  "core.parameters": SimpleNamespace(Params=PARAMS)}):
        spec.loader.exec_module(host)
    values.update(options)
    instance = getattr(host, cls)()
    instance.dut_exec_path = "/Users/Shared/hobl_bin" if mac else r"D:\hobl_bin"
    instance.result_dir = "unused"
    instance.password = "unused"
    instance.checkPrepStatus = lambda markers: markers[0] in missing
    for name in ("_upload", "_call", "_copy_data_from_remote", "_remote_make_dir", "createPrepStatusControlFile"):
        setattr(instance, name, Mock())
    return instance


class HostTests(unittest.TestCase):
    def test_cached_legacy_refreshes_files_but_keeps_command_and_teardown(self):
        for mac in (False, True):
            host = scenario(mac)
            host.setUp()
            host._call.assert_not_called()
            files = [c.args[0] for c in host._upload.call_args_list if c.kwargs["check_modified"] is False]
            self.assertEqual(len(files), 3)
            self.assertTrue(all(path.endswith((".ps1", ".sh")) for path in files))
            host.runTest()
            command = host._call.call_args.args[0][1]
            if mac:
                self.assertEqual(command, f"{host.target}/mac_nodejs_run.sh")
            else:
                self.assertTrue(command.startswith(f"{host.target}\\nodejs_run.ps1 -startTime "))
            host.tearDown()
            self.assertIn("_teardown.", host._call.call_args.args[0][1])

    def test_cold_and_cached_aligned_prep_are_isolated(self):
        for mac, base in ((False, "nodejs8"), (True, "mac_nodejs5")):
            for missing in ([], [base + "_aligned1"], [base + "_aligned1", base]):
                host = scenario(mac, missing, aligned="1", jobs="6", loops="2", profile="1")
                host.setUp()
                calls = [c.args[0][1] for c in host._call.call_args_list]
                self.assertEqual(any("_prep." in c for c in calls), base in missing)
                self.assertEqual(any("prepare" in c for c in calls), bool(missing))
                self.assertEqual(host.createPrepStatusControlFile.called, bool(missing))
                if missing:
                    host.createPrepStatusControlFile.assert_called_once_with(base[-1] + "_aligned1")
                self.assertIn("nodejs_build.py", host._upload.call_args_list[3].args[0])
                self.assertTrue(all(c.args[1].endswith("_resources_aligned") for c in host._upload.call_args_list))
                host._call.reset_mock()
                host.runTest()
                host.tearDown()
                first, second, cleanup = [c.args[0][1].lower() for c in host._call.call_args_list]
                self.assertIn("jobs 6", first)
                self.assertIn("loop 2", second)
                self.assertIn("profile", second)
                self.assertTrue(cleanup.endswith(" clean"))
                self.assertNotIn("profile", cleanup)

    def test_invalid_options_and_failed_prep_do_not_mark_success(self):
        for opts in (dict(profile="1"), dict(aligned="1", jobs="0"), dict(aligned="1", jobs="2;echo")):
            host = scenario(**opts)
            with self.assertRaises(ValueError):
                host.setUp()
            host._upload.assert_not_called()
        host = scenario(missing=["nodejs8_aligned1"], aligned="1")
        host._call.side_effect = RuntimeError("prep failed")
        with self.assertRaises(RuntimeError):
            host.setUp()
        host.createPrepStatusControlFile.assert_not_called()


class WorkerTests(unittest.TestCase):
    def test_preparation_publishes_once_and_keeps_legacy_sources(self):
        def download(command, **kwargs):
            with worker.zipfile.ZipFile(command[command.index("-o") + 1], "w") as archive:
                archive.writestr(f"node-{worker.COMMIT}/configure", "fixture")

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "aligned"
            legacy = Path(temp) / "node-25.0.0"
            legacy.mkdir()
            with patch.object(worker, "WINDOWS", True), patch.object(subprocess, "run", side_effect=download) as curl:
                worker.prepare(root)
                worker.prepare(root)
                curl.assert_called_once()
                self.assertIn(worker.COMMIT, curl.call_args.args[0][-1])
            self.assertTrue(legacy.exists())
            self.assertEqual((root / "configure").read_text(), "fixture")

    def test_config_rejects_static_or_cross_compiled_results(self):
        variables = dict(host_arch="arm64", target_arch="arm64", node_target_type="executable",
                         openssl_no_asm=1, node_use_openssl="true", node_with_ltcg="false",
                         enable_lto="false", node_use_node_snapshot="true", clang=1,
                         node_write_snapshot_as_array_literals="true", node_use_node_code_cache="true",
                         v8_enable_i18n_support=1, icu_small="false")
        with tempfile.TemporaryDirectory() as temp, patch.object(worker, "WINDOWS", True):
            root = Path(temp)
            (root / "node.sln").touch()
            for changes in ({}, {"host_arch": "x64"}, {"node_target_type": "static_library"}):
                config = {"variables": {**variables, **changes}, "target_defaults": {"default_configuration": "Release"}}
                (root / "config.gypi").write_text("# GYP\n" + repr(config))
                if not changes:
                    worker.check_config(root, "arm64")
                else:
                    with self.assertRaises(RuntimeError):
                        worker.check_config(root, "arm64")

    def test_build_only_instrumentation_and_target(self):
        for windows in (False, True):
            with patch.object(worker, "WINDOWS", windows):
                configure, build = worker.commands("arm64", 6, False, "timing")
                prof_configure, prof_build = worker.commands("arm64", 6, True, "sample")
                self.assertEqual(configure, prof_configure)
                self.assertIn("openssl-no-asm", " ".join(configure))
                self.assertNotIn("--enable-static", configure)
                self.assertNotIn("release", configure)
                self.assertIn("/t:node" if windows else "node", build)
                self.assertIn("/p:MultiProcMaxCount=6" if windows else "-j6", build)
                flag = "/bl:" if windows else "-ftime-trace"
                self.assertNotIn(flag, " ".join(build))
                self.assertIn(flag, " ".join(prof_build))

    def test_unowned_output_and_wrong_commit_are_not_cleaned(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "out").mkdir()
            (root / ".hobl-commit").write_text("wrong")
            with self.assertRaises(RuntimeError):
                worker.clean(root)
            self.assertTrue((root / "out").exists())

    def test_successful_timing_excludes_other_phases_and_appends_loops(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / ".hobl-commit").write_text(worker.COMMIT)
            (root / "configure").touch()
            args = SimpleNamespace(profile=False, jobs=8, loop=1)

            def execute(command, **kwargs):
                if command[0] == "make":
                    output = root / "out" / "Release"
                    output.mkdir(parents=True)
                    (output / "node.o").touch()

            with patch.object(worker, "WINDOWS", False), patch.object(worker, "check_config", return_value={}), \
                    patch.object(worker.time, "perf_counter", side_effect=[0, 2, 3, 6, 7, 12, 13, 17] * 2), \
                    patch.object(subprocess, "run", side_effect=execute), \
                    patch.object(subprocess, "check_output", side_effect=["v25.0.0 arm64", "clang", "make"] * 2):
                for args.loop in (1, 2):
                    worker.run_loop(root, root, "arm64", args)
            rows = [json.loads(line) for line in (root / "nodejs_phases.jsonl").read_text().splitlines()]
            self.assertEqual([row["loop"] for row in rows], [1, 2])
            self.assertEqual(rows[0]["seconds"], {"clean": 2, "configure": 3, "build": 5, "verify": 4})
            self.assertIn("scenario_runtime,5.000000", next(root.glob("*.csv")).read_text())
            self.assertFalse(list(root.glob("*_cpu.jsonl")))

    def test_failed_build_records_phase_not_metrics(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / ".hobl-commit").write_text(worker.COMMIT)
            (root / "configure").touch()
            (root / "out").mkdir()
            args = SimpleNamespace(profile=False, jobs=8, loop=1)
            with patch.object(worker, "check_config", return_value={}), \
                    patch.object(subprocess, "run", side_effect=[None, subprocess.CalledProcessError(1, "build")]):
                with self.assertRaises(subprocess.CalledProcessError):
                    worker.run_loop(root, root, "arm64", args)
            row = json.loads((root / "nodejs_phases.jsonl").read_text())
            self.assertEqual((row["status"], row["phase"]), ("failed", "build"))
            self.assertFalse(list(root.glob("*.csv")))
            self.assertFalse((root / "out").exists())

    def test_process_samples_exclude_unrelated_work_and_include_grandchildren(self):
        for windows, cpu in ((True, "12500000"), (False, "0:01.25")):
            lines = f"8 6 {cpu} clang\n6 1 {cpu} make\n7 2 {cpu} unrelated"
            with patch.object(worker, "WINDOWS", windows), patch.object(subprocess, "check_output", return_value=lines):
                sample = worker.process_sample(1)
                self.assertEqual([(p["pid"], p["cpu_s"]) for p in sample], [(6, 1.25), (8, 1.25)])
