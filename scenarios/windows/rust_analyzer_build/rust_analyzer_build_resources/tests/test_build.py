import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("build", ROOT / "build.py")
build = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(build)


def simulate_cargo(command, source, env, work, prefix, timeout, elapsed=1):
    binary = command[command.index("--bin") + 1]
    exe = work / "target" / "release" / (binary + (".exe" if os.name == "nt" else ""))
    exe.parent.mkdir(parents=True)
    exe.touch()
    if "--message-format=json" in command:
        report = work / "target" / "cargo-timings" / "cargo-timing.html"
        report.parent.mkdir()
        report.write_text("test")
        prefix.with_suffix(".stdout.jsonl").write_text(
            '{"reason":"compiler-artifact","fresh":false}\n{"reason":"build-finished","success":true}')
    return dict(exit_code=0, scenario_runtime=elapsed, build_time=elapsed)


class BuildTests(unittest.TestCase):
    def test_foreign_workload_is_rejected_before_prep(self):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, "-B", str(ROOT / "build.py"), "prep",
                 "--workload", "other_workload", "--scenario", ROOT.parent.name,
                 "--work-root", str(Path(directory) / "work"),
                 "--data-dir", str(Path(directory) / "data")],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("invalid choice", result.stderr)
            self.assertEqual(list(Path(directory).iterdir()), [])

    @unittest.skipUnless(os.name == "nt" and shutil.which("pwsh"), "Windows launcher with PowerShell")
    def test_private_launcher_resolves_its_own_engine_and_recipe(self):
        with tempfile.TemporaryDirectory(prefix="hobl isolated launcher ") as directory:
            root = Path(directory)
            resources = root / ROOT.name
            resources.mkdir()
            workload = build.WORKLOADS[0]
            for name in ("build.py", "invoke.ps1", workload + ".json"):
                shutil.copyfile(ROOT / name, resources / name)
            result = subprocess.run(
                ["pwsh", "-NoProfile", "-NonInteractive", "-File", str(resources / "invoke.ps1"),
                 "-Phase", "prep", "-Workload", workload, "-Scenario", ROOT.parent.name,
                 "-PythonExe", sys.executable, "-Toolchain", "invalid",
                 "-WorkRoot", str(root / "work"), "-DataDir", str(root / "data")],
                capture_output=True, text=True, timeout=60,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("toolchain must be an exact stable release", result.stdout + result.stderr)
            self.assertTrue((resources / ".venvs" / ROOT.parent.name / "Scripts" / "python.exe").is_file())
            self.assertFalse((root / "work").exists())

            (resources / "build.py").write_text("import sys\nprint(sys.argv[sys.argv.index('--linker') + 1])\n")
            result = subprocess.run(
                ["pwsh", "-NoProfile", "-NonInteractive", "-File", str(resources / "invoke.ps1"),
                 "-Phase", "run", "-Workload", workload, "-Scenario", ROOT.parent.name,
                 "-Linker", "rust-lld", "-WorkRoot", str(root / "work"), "-DataDir", str(root / "data")],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("rust-lld", result.stdout)

    def test_linux_prep_rejected_before_creating_resources(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = SimpleNamespace(
                workload="rust_analyzer_build", toolchain=None,
                work_root=str(root / "work"), data_dir=str(root / "data"),
            )
            with patch.object(build.platform, "system", return_value="Linux"), \
                    patch.object(build, "native_environment") as native:
                with self.assertRaisesRegex(RuntimeError, "Unsupported operating system: Linux"):
                    build.prepare(args)
                native.assert_not_called()
            self.assertEqual(list(root.iterdir()), [])

    def test_cli_rejects_linux_scenario_names(self):
        with tempfile.TemporaryDirectory() as directory:
            for workload in build.WORKLOADS:
                with self.subTest(workload=workload):
                    result = subprocess.run(
                        [sys.executable, "-B", str(ROOT / "build.py"), "prep",
                         "--workload", workload, "--scenario", "lnx_" + workload,
                         "--work-root", str(Path(directory) / "work"),
                         "--data-dir", str(Path(directory) / "data")],
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                    self.assertIn("scenario must be one of the registered HOBL scenario names",
                                  result.stderr)
            self.assertEqual(list(Path(directory).iterdir()), [])

    @unittest.skipUnless(os.name == "nt", "Windows command-line quoting")
    def test_cmd_batch_path_with_spaces(self):
        with tempfile.TemporaryDirectory(prefix="hobl command ") as directory:
            batch = Path(directory) / "developer tools.cmd"
            batch.write_text("@echo off\nset HOBL_QUOTE_TEST=passed\n", encoding="ascii")
            output = build.capture(
                f'"{os.environ["COMSPEC"]}" /d /s /c "call "{batch}" >nul && set HOBL_QUOTE_TEST"'
            )
            self.assertEqual(output, "HOBL_QUOTE_TEST=passed")

    def test_environment_removes_external_overrides_not_project_config(self):
        env = build.build_environment(Path("owned"), "1.100.0", {
            "PATH": "native", "CARGO_PROFILE_RELEASE_LTO": "false",
            "CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER": "other",
            "RUSTFLAGS": "-C opt-level=0", "RUSTC_WRAPPER": "sccache", "CC": "other",
        })
        self.assertEqual(env["PATH"], "native")
        self.assertEqual(env["RUSTUP_TOOLCHAIN"], "1.100.0")
        self.assertNotIn("RUSTFLAGS", env)
        self.assertNotIn("RUSTC_WRAPPER", env)
        self.assertNotIn("CARGO_PROFILE_RELEASE_LTO", env)
        self.assertNotIn("CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER", env)
        self.assertNotIn("CC", env)

    def test_teardown_only_removes_owned_build_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "target").mkdir()
            (root / "source").mkdir()
            (root / "cargo-home").mkdir()
            with self.assertRaises(RuntimeError):
                build.remove_target(root, "rust_analyzer_build")
            build.write_json(root / ".hobl-rust-workload.json", {"workload": "rust_analyzer_build"})
            with self.assertRaises(RuntimeError):
                build.remove_target(root, "unrelated_workload")
            build.remove_target(root, "rust_analyzer_build")
            build.remove_target(root, "rust_analyzer_build")
            self.assertTrue((root / "source").is_dir())
            self.assertTrue((root / "cargo-home").is_dir())
            self.assertFalse((root / "target").exists())

    def test_concurrent_workload_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            with build.locked(root):
                with self.assertRaises(RuntimeError):
                    with build.locked(root):
                        self.fail("Concurrent work acquired the lock")
            self.assertFalse((root / "active.lock").exists())

    def test_build_failure_is_not_success_shaped(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            result = build.execute_build(
                [sys.executable, "-c", "raise SystemExit(7)"],
                root, dict(os.environ), root, root / "failure", 10,
            )
            self.assertEqual(result["exit_code"], 7)
            self.assertGreater(result["scenario_runtime"], 0)
            self.assertNotIn("verified", result)

    def test_timeout_and_cancel_stop_only_owned_process(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            command = [sys.executable, "-c", "import time; time.sleep(20)"]
            with self.assertRaises(TimeoutError):
                build.execute_build(command, root, dict(os.environ), root, root / "timeout", 0.2)
            (root / "cancel").touch()
            with self.assertRaisesRegex(RuntimeError, "cancelled"):
                build.execute_build(command, root, dict(os.environ), root, root / "cancelled", 10)

    def test_native_linker_selection_from_prep_through_cargo(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(build, "host_triple") as host, patch.object(build, "assert_source"), \
                patch.object(build, "native_environment", return_value={"PATH": ""}), \
                patch.object(build, "ensure_rustup", return_value="rustup"), \
                patch.object(build, "inventory", return_value={}), \
                patch.object(build.subprocess, "run"), patch.object(build, "capture") as capture, \
                patch.object(build, "execute_build", side_effect=simulate_cargo) as execute:
            root = Path(directory)
            name = build.WORKLOADS[0]
            args = SimpleNamespace(workload=name, scenario=name, toolchain=None, repository=None,
                                   work_root=root, jobs=2, sample=1, loops=1, timeout=60)
            build.write_json(root / ".hobl-rust-workload.json", {"workload": name})
            cargo_config = root / "source" / ".cargo" / "config.toml"
            cargo_config.parent.mkdir(parents=True)
            cargo_config.write_text('[target.x86_64-pc-windows-msvc]\nlinker = "rust-lld"\n')
            (root / "source" / "Cargo.lock").touch()
            tools = root / "toolchain" / "bin"
            tools.mkdir(parents=True)
            suffix = ".exe" if os.name == "nt" else ""
            for tool in ("cargo", "rustc", "rustdoc"):
                (tools / (tool + suffix)).touch()

            def tool_info(command, **kwargs):
                if "which" in command:
                    return str(tools / (command[-1] + suffix))
                return f"host: {host.return_value}" if "-vV" in command else "test"

            capture.side_effect = tool_info
            arm = "aarch64-pc-windows-msvc"
            lld = tools.parent / "lib" / "rustlib" / arm / "bin" / "rust-lld.exe"
            lld.parent.mkdir(parents=True)
            lld.touch()
            for triple, requested, configured, effective in (
                    ("x86_64-pc-windows-msvc", "default", "rust-lld", "rust-lld"),
                    (arm, "default", None, "link.exe"), (arm, "rust-lld", None, "rust-lld")):
                with self.subTest(triple=triple, linker=requested):
                    host.return_value = triple
                    args.linker = requested
                    args.data_dir = root / "data" / triple / requested
                    build.prepare(args)
                    receipt = json.loads((args.data_dir / "prepared.json").read_text())
                    self.assertEqual(receipt["configured_linker"], configured)
                    self.assertEqual(receipt["requested_linker"], requested)
                    self.assertEqual(receipt["linker_policy"], effective)
                    for mode in ("wall", "diagnostic"):
                        args.timing_mode = mode
                        build.run(args)
                        sample = next(args.data_dir.glob(f"*-{mode}-*.json"))
                        record = json.loads(sample.read_text())
                        self.assertTrue(record["verified"])
                        self.assertEqual(record["requested_linker"], requested)
                        self.assertEqual(record["linker_policy"], effective)
                        command = execute.call_args.args[0]
                        self.assertEqual("--config" in command, requested == "rust-lld")
                        if requested == "rust-lld":
                            self.assertEqual(command[command.index("--config") + 1], f'target.{arm}.linker="rust-lld"')
            lld.unlink()
            with self.assertRaisesRegex(RuntimeError, "rust-lld.exe missing"):
                build.run(args)
            args.linker = "default"
            with self.assertRaisesRegex(RuntimeError, "requested linker"):
                build.run(args)

    def test_wall_samples_survive_diagnostics_and_failures(self):
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(build, "host_triple", return_value="test-host"), \
                patch.object(build, "native_environment", return_value={"PATH": "", "RUSTC_LOG": "info"}), \
                patch.object(build, "assert_source"), patch.object(build, "capture", return_value="2"), \
                patch.object(build, "execute_build") as execute:
            root = Path(directory)
            name = build.WORKLOADS[0]
            args = SimpleNamespace(workload=name, scenario=ROOT.parent.name, toolchain=None,
                                   work_root=root, data_dir=root / "data", jobs=2, sample=1,
                                   loops=2, timing_mode="wall", timeout=60)
            _, toolchain, _, data = build.load_context(args)
            build.write_json(root / ".hobl-rust-workload.json", {"workload": name})
            (root / "source").mkdir()
            lock = root / "source" / "Cargo.lock"
            lock.touch()
            tools = {key: str(lock) for key in ("rustc", "cargo", "rustdoc")}
            build.write_json(root / "prepared.json", {
                "workload": name, "toolchain": toolchain, "host_triple": "test-host",
                "recipe_sha256": build.digest(ROOT / (name + ".json")),
                "tools": tools, "tool_hashes": {key: build.digest(lock) for key in tools},
                "lock_sha256": build.digest(lock), "linker_policy": "test",
            })

            def simulate(command, source, env, work, prefix, timeout):
                diagnostic = args.timing_mode == "diagnostic"
                self.assertNotIn("--config", command)
                for option in ("--timings", "--message-format=json"):
                    self.assertEqual(option in command, diagnostic)
                self.assertEqual("RUSTC_LOG" in env, diagnostic)
                return simulate_cargo(command, source, env, work, prefix, timeout, elapsed=args.sample)

            execute.side_effect = simulate
            build.run(args)
            args.sample = 2
            build.run(args)
            csv_path = data / f"{args.scenario}_results.csv"
            original = csv_path.read_text()
            self.assertIn("sample_0001_build_time,1", original)
            self.assertIn("sample_0002_build_time,2", original)
            args.timing_mode = "diagnostic"
            build.run(args)
            self.assertTrue(list(data.glob("*.timings.html")))
            diag = json.loads(next(data.glob("*-diagnostic-*.json")).read_text())
            self.assertNotIn("build_time", diag)
            self.assertNotIn("scenario_runtime", diag)
            args.timing_mode = "wall"
            execute.side_effect = TimeoutError("test timeout")
            with self.assertRaises(TimeoutError):
                build.run(args)
            records = [json.loads(p.read_text()) for p in data.glob("*.json")]
            self.assertEqual(len(records), 4)
            for record in records:
                self.assertEqual(record["requested_linker"], "default")
                self.assertEqual(record["linker_policy"], "test")
            self.assertEqual([r["error"] for r in records if not r["verified"]], ["test timeout"])
            self.assertEqual(csv_path.read_text(), original)

    def test_artifacts_reject_cached_or_failed_builds(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "cargo.jsonl"
            for fresh, success, valid in ((True, True, False), (False, False, False), (False, True, True)):
                path.write_text("\n".join(json.dumps(message) for message in (
                    {"reason": "compiler-artifact", "fresh": fresh},
                    {"reason": "build-finished", "success": success},
                )))
                if valid:
                    self.assertEqual(build.cargo_artifacts(path), 1)
                else:
                    with self.assertRaises(RuntimeError):
                        build.cargo_artifacts(path)

    def test_ensure_rustup_bootstraps_and_verifies_sha256(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "work"
            root.mkdir()
            env = build.build_environment(root, "1.100.0", {"PATH": ""})
            rustup_name = "rustup.exe" if os.name == "nt" else "rustup"
            payload = b"fake-rustup-init-binary"
            good_sha = build.hashlib.sha256(payload).hexdigest()

            def fake_download_bad(url, dest):
                Path(dest).write_bytes(f"{'0' * 64} *./rustup-init\n".encode() if url.endswith(".sha256") else payload)

            with unittest.mock.patch.object(build.shutil, "which", return_value=None), \
                 unittest.mock.patch.object(build.Path, "home", return_value=Path(directory) / "nohome"), \
                 unittest.mock.patch.object(build, "download_file", side_effect=fake_download_bad):
                with self.assertRaisesRegex(RuntimeError, "sha256 mismatch"):
                    build.ensure_rustup(root, env)

            def fake_download_good(url, dest):
                Path(dest).write_bytes(f"{good_sha} *./rustup-init\n".encode() if url.endswith(".sha256") else payload)

            def fake_run(cmd, env=None, check=False):
                self.assertEqual(Path(cmd[0]).name, "rustup-init.exe" if os.name == "nt" else "rustup-init")
                self.assertIn("--no-modify-path", cmd)
                self.assertIn("--default-toolchain", cmd)
                self.assertNotIn("RUSTUP_TOOLCHAIN", env)
                self.assertEqual(env["CARGO_HOME"], str(root / "cargo-home"))
                self.assertEqual(env["RUSTUP_HOME"], str(root / "rustup-home"))
                out = root / "cargo-home" / "bin" / rustup_name
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_bytes(b"ok")

            with unittest.mock.patch.object(build.shutil, "which", return_value=None), \
                 unittest.mock.patch.object(build.Path, "home", return_value=Path(directory) / "nohome"), \
                 unittest.mock.patch.object(build, "download_file", side_effect=fake_download_good), \
                 unittest.mock.patch.object(build.subprocess, "run", side_effect=fake_run) as run_mock:
                resolved = build.ensure_rustup(root, env)
                self.assertEqual(resolved, str(root / "cargo-home" / "bin" / rustup_name))
                self.assertEqual(run_mock.call_count, 1)
                # Second call reuses the isolated local rustup without downloading.
                self.assertEqual(build.ensure_rustup(root, env), resolved)
                self.assertEqual(run_mock.call_count, 1)


if __name__ == "__main__":
    unittest.main()
