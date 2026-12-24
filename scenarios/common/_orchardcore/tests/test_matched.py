# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Offline contract tests. No DUT, Git fetch, SDK download or dotnet process."""
import hashlib
import importlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch
import zipfile

from scenarios.common._orchardcore import orchardcore_worker as worker
from core.stub.parameters_stub import Params


class HostTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        app = types.ModuleType("core.app_scenario")
        app.Scenario = type("Scenario", (), {"setUp": lambda self: None})
        with patch.dict(sys.modules, {"core.app_scenario": app, "core.parameters": sys.modules[Params.__module__]}):
            cls.windows = importlib.import_module("scenarios.windows.orchardcore").OrchardCore
            cls.mac = importlib.import_module("scenarios.macos.mac_orchardcore").MacOrchardCore

    def host(self, cls, cold=True, **overrides):
        dut = cls()
        win = cls is self.windows
        dut.dut_exec_path = r"D:\hobl_bin" if win else "/Users/Shared/hobl_bin"
        dut.dut_data_path = r"D:\hobl_data" if win else "/Users/Shared/hobl_data"
        dut.prep_status_enable = True
        dut.prep_run_only = False
        for method in ("_call", "_upload", "_remote_make_dir", "resolve", "createPrepStatusControlFile"):
            setattr(dut, method, Mock())
        dut.resolve.return_value = "downloads/net_aspire/VBCSCompiler.dll"
        dut.checkPrepStatus = Mock(return_value=cold)
        values = dict(Params.defaults[dut.module], platform="Windows" if win else "MacOS")
        values.update(overrides)
        with patch.object(Params, "get", side_effect=lambda section, key: values[key]):
            dut.setUp()
        return dut

    def test_platforms_use_same_worker_and_default_to_stock(self):
        for cls, drive in ((self.windows, "D:"), (self.mac, "-")):
            host = self.host(cls)
            host.runTest()
            host.resolve.assert_not_called()
            self.assertEqual(Path(host._upload.call_args_list[0].args[0]).name, "orchardcore_worker.py")
            self.assertTrue(all(not c.kwargs["check_modified"] for c in host._upload.call_args_list))
            self.assertEqual(host._call.call_count, 2)
            for call, phase in zip(host._call.call_args_list, ("prep", "run")):
                self.assertIn(f"{phase} {host.rid} m01 {drive} stock origin 11 0 auto", call.args[0][1])
            marker = host.createPrepStatusControlFile.call_args.args[0]
            host.checkPrepStatus.assert_called_once_with([host.module + marker])

    def test_cached_prep_uploads_and_restores_but_prep_only_never_builds(self):
        host = self.host(self.windows, cold=False, revision="h01", workload_drive="e:", filesystem="ReFS")
        host.prep_run_only = True
        host.runTest()
        self.assertEqual(host._upload.call_count, 2)
        host._call.assert_called_once()
        self.assertIn("restore win-arm64 h01 E: stock origin 11 0 ReFS", host._call.call_args.args[0][1])
        host.createPrepStatusControlFile.assert_not_called()

    def test_bad_options_and_missing_fixed_payload_fail_closed(self):
        for bad in (dict(loops="0"), dict(revision="main"), dict(workload_drive="E: & other"),
                    dict(binlog="yes"), dict(roslyn="other"), dict(feed="x"), dict(filesystem="FAT")):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.host(self.windows, **bad)
        with patch("pathlib.Path.open", side_effect=FileNotFoundError), self.assertRaises(FileNotFoundError):
            self.host(self.windows, roslyn="fixed")

    def test_only_fixed_uploads_an_approved_payload(self):
        with patch.object(worker, "check_hash") as check:
            host = self.host(self.mac, roslyn="fixed")
        check.assert_called_once_with(Path(host.resolve.return_value), worker.FIXED)
        host._upload.assert_called_with(host.resolve.return_value, "/Users/Shared/hobl_bin/orchardcore_payload",
                                        check_modified=False)


class WorkerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dotnet = self.root / "d" / "dotnet"
        self.hash = "server"
        self.options = worker.Options("win-arm64", "h01", "C:", "stock", "origin", "3", "0")
        self.calls = []

    def test_identity_partitions_storage_except_logging_and_loops(self):
        choices = [worker.Options("win-arm64", rev, drive, variant, feed, "11", "0")
                   for rev in worker.PINS for drive in ("C:", "E:")
                   for variant in ("stock", "fixed") for feed in ("origin", "mirror")]
        self.assertEqual(len({c.identity for c in choices}), len(choices))
        self.assertEqual(len({c.layout(Path(c.drive)) for c in choices}), len(choices))
        diag = worker.Options("win-arm64", "h01", "C:", "stock", "origin", "1", "1")
        self.assertEqual(diag.identity, self.options.identity)
        with self.assertRaises(ValueError):
            worker.Options("osx-arm64", "h01", "E:", "stock", "origin", "1", "0")

    def test_configuration_preserves_runner_and_mapping_and_ignores_ambient_overrides(self):
        cfg = self.root / "global.json"
        cfg.write_text(json.dumps({"sdk": {"version": worker.SDK}, "test": {"runner": "existing"}}))
        feed = self.root / "NuGet.config"
        feed.write_text("https://api.nuget.org/v3/index.json;mapping")
        worker.configure(self.root, "mirror")
        result = json.loads(cfg.read_text())
        self.assertEqual(result["test"]["runner"], "existing")
        self.assertEqual(result["sdk"], dict(version="11.0.100", rollForward="latestFeature", allowPrerelease=False))
        self.assertTrue(feed.read_text().endswith("index.json;mapping"))
        self.assertNotIn("api.nuget.org", feed.read_text())
        with patch.dict("os.environ", NUGET_PACKAGES="shared", DOTNET_PROCESSOR_COUNT="1", MSBuildSDKsPath="bad"):
            env = worker.private_environment(self.root)
            self.assertNotIn("DOTNET_PROCESSOR_COUNT", env)
            self.assertNotIn("MSBuildSDKsPath", env)
            for key in ("TEMP", "TMPDIR", "NUGET_PACKAGES", "NUGET_HTTP_CACHE_PATH", "DOTNET_ROOT", "RestoreConfigFile"):
                self.assertIn(self.root, Path(env[key]).parents)

    def fake_invoke(self, command, src, env, log):
        self.calls.append(command)
        if command[1] == "build":
            if command[-1].startswith("-bl:"):
                Path(command[-1].split(";", 1)[0][4:]).write_bytes(b"test")
            return [99, 2, 4][len(self.calls) // 2 - 1]
        return 50

    def collect(self, options, folder, invoke=None, pids=None):
        folder.mkdir()
        with patch.object(worker, "capture", return_value=worker.SDK), patch.object(worker, "check_hash"), \
                patch.object(worker, "servers", side_effect=pids or [{42: "compiler"}] * 3), \
                patch.object(worker, "invoke", side_effect=invoke or self.fake_invoke):
            return worker.rounds(options, self.root / "s", self.dotnet, {}, folder, self.hash)

    def test_same_commands_warmup_exclusion_and_unique_binlogs(self):
        stock = self.collect(self.options, self.root / "stock")
        self.assertEqual(stock, [99, 2, 4])
        worker.metrics(self.options, self.root, stock)
        metrics = (self.root / "orchardcore_results.csv").read_text()
        self.assertIn("scenario_runtime,3.000000\nbuild_time,3.000000", metrics)
        self.assertIn("sample_sd,1.414214", metrics)
        original, self.calls = self.calls, []
        self.assertEqual([c[1] for c in original], ["clean", "build"] * 3)
        self.assertTrue(all(not any(str(x).startswith("-bl:") for x in c) for c in original))
        diag = worker.Options("osx-arm64", "h01", "-", "stock", "origin", "3", "1")
        self.collect(diag, self.root / "diagnostic")
        for a, b in zip(original, self.calls):
            if a[1] == "clean":
                self.assertEqual(a, b)
            else:
                self.assertIn("--no-restore", a)
                self.assertEqual(a, b[:-1])
                self.assertTrue(b[-1].endswith(";ProjectImports=None"))
        self.assertEqual(len(list((self.root / "diagnostic").glob("*.binlog"))), 3)

    def test_clean_failure_or_server_change_never_produces_metrics(self):
        failure = Mock(side_effect=subprocess.CalledProcessError(9, "clean"))
        with self.assertRaises(subprocess.CalledProcessError):
            self.collect(self.options, self.root / "failed", invoke=failure)
        failure.assert_called_once()
        row = json.loads((self.root / "failed" / "rounds.ndjson").read_text())
        self.assertEqual((row["phase"], row["exit"], row["success"]), ("clean", 9, False))
        with self.assertRaises(RuntimeError):
            self.collect(self.options, self.root / "restart", pids=[{1: "compiler"}, {2: "compiler"}])
        self.assertFalse(list(self.root.glob("*results.csv")))

    def test_changed_payload_is_rejected_before_use(self):
        file = self.root / "payload"
        file.write_bytes(b"not the approved server")
        with self.assertRaises(ValueError):
            worker.check_hash(file, worker.FIXED)

    def test_fixed_only_changes_its_own_new_extraction(self):
        archive = io.BytesIO()
        with zipfile.ZipFile(archive, "w") as package:
            package.writestr(worker.SERVER.as_posix(), b"stock")
        contents = archive.getvalue()
        stock, fixed = self.root / "stock", self.root / "fixed"
        stock.mkdir()
        fixed.mkdir()
        payload = self.root / "orchardcore_payload" / worker.SERVER.name
        payload.parent.mkdir()
        hashes = {"win-arm64": ("zip", hashlib.sha512(contents).hexdigest())}
        with patch.object(worker, "__file__", str(self.root / "worker.py")), \
                patch.object(worker.urllib.request, "urlopen", side_effect=lambda *a, **k: io.BytesIO(contents)), \
                patch.object(worker, "ARCHIVES", hashes), \
                patch.object(worker, "WINDOWS_STOCK", hashlib.sha256(b"stock").hexdigest()), \
                patch.object(worker, "FIXED", hashlib.sha256(b"fixed").hexdigest()):
            worker.install_sdk(stock, self.options)
            payload.write_bytes(b"fixed")
            worker.install_sdk(fixed, worker.Options("win-arm64", "h01", "C:", "fixed", "origin", "1", "0"))
        self.assertEqual((stock / "d" / worker.SERVER).read_bytes(), b"stock")
        self.assertEqual((fixed / "d" / worker.SERVER).read_bytes(), b"fixed")

    def test_restore_is_not_a_build_and_closes_only_this_sdk(self):
        options = worker.Options("osx-arm64", "m01", "-", "stock", "mirror", "11", "0")
        root = options.layout(self.root)
        root.mkdir(parents=True)
        (root / "layout.json").write_text("{}")
        with patch.object(worker, "__file__", str(self.root / "bin" / "worker.py")), \
                patch.object(worker.sys, "platform", "darwin"), patch.object(worker.platform, "machine", return_value="arm64"), \
                patch.object(worker.platform, "platform", return_value="macOS"), \
                patch.object(worker.subprocess, "check_output", return_value=worker.plistlib.dumps({"FilesystemType": "apfs"})), \
                patch.object(worker, "manifest", return_value={}), patch.object(worker, "servers", return_value={}), \
                patch.object(worker, "capture", side_effect=["boot", "RID: osx-arm64", worker.SDK]), \
                patch.object(worker, "restore_inventory", return_value={"app.csproj": ["net11.0"]}), \
                patch.object(worker, "invoke") as invoke, patch.object(worker, "close_servers") as close:
            worker.execute("restore", options, self.root)
        invoke.assert_called_once()
        self.assertEqual(invoke.call_args.args[0][1:], ["restore", str(root / "s" / "OrchardCore.slnx"), "-v:m", *worker.COMMON])
        close.assert_called_once_with(root / "d")

    def test_restore_inventory_rejects_a_shared_cache(self):
        (self.root / "OrchardCore.slnx").write_text(
            '<Solution><Project Path="ignored.csproj"><Build Project="false"/></Project>'
            '<Project Path="src/app.csproj"/></Solution>')
        assets = self.root / "src" / "obj"
        assets.mkdir(parents=True)
        restore = {"configFilePaths": ["local"], "packagesPath": "shared"}
        (assets / "project.assets.json").write_text(json.dumps({"project": {"restore": restore}}))
        with self.assertRaisesRegex(RuntimeError, "package cache for src/app.csproj"):
            worker.restore_inventory(self.root, {"RestoreConfigFile": "local", "NUGET_PACKAGES": "private"})

    def test_occupied_sdk_and_wrong_filesystem_stop_before_build(self):
        with patch.object(worker.sys, "platform", "win32"), patch.object(worker.platform, "machine", return_value="arm64"), \
                patch.object(worker, "capture", return_value="NTFS"), patch.object(worker, "manifest") as manifest, \
                patch.object(Path, "is_dir", return_value=True), patch.object(worker, "invoke") as invoke:
            options = worker.Options("win-arm64", "m01", "E:", "stock", "origin", "1", "0", "ReFS")
            with self.assertRaisesRegex(RuntimeError, "Expected ReFS"):
                worker.execute("prep", options, self.root)
            manifest.assert_not_called()
            with patch.object(worker, "private_environment"), patch.object(Path, "read_text", return_value="{}"), \
                    patch.object(worker, "servers", return_value={7: "compiler"}), patch.object(worker, "close_servers") as stop:
                manifest.return_value = {}
                with self.assertRaisesRegex(RuntimeError, "already in use"):
                    worker.execute("run", self.options, self.root)
                stop.assert_not_called()
            invoke.assert_not_called()


if __name__ == "__main__":
    unittest.main()
