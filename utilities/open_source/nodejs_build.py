# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""DUT worker for the opt-in Node.js build. Requires only the scenario's Python."""

import argparse
import ast
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile


COMMIT = "0b3a10d4c8ba5e15429287e725d22615be896e95"  # nodejs/node v25.0.0
WINDOWS = sys.platform == "win32"
MODULE = "nodejs" if WINDOWS else "mac_nodejs"


def check_source(root):
    marker = root / ".hobl-commit"
    if (root.is_symlink() or root.is_junction() or not marker.is_file() or
            marker.read_text().strip() != COMMIT or not (root / "configure").is_file()):
        raise RuntimeError(f"Invalid aligned source at {root}; re-prep required")


def prepare(root):
    if root.exists():
        check_source(root)
        return
    root.parent.mkdir(parents=True, exist_ok=True)
    # Publish only a complete tree. The legacy tag archives and sources are not reused.
    with tempfile.TemporaryDirectory(dir=root.parent) as temp:
        archive = Path(temp) / "node.archive"
        ext = "zip" if WINDOWS else "tar.gz"
        url = f"https://github.com/nodejs/node/archive/{COMMIT}.{ext}"
        subprocess.run(["curl", "-fLsS", "--retry", "2", "-o", archive, url], check=True)
        if WINDOWS:
            with zipfile.ZipFile(archive) as package:
                package.extractall(temp)
        else:
            with tarfile.open(archive) as package:
                package.extractall(temp, filter="data")
        tree = Path(temp) / f"node-{COMMIT}"
        (tree / ".hobl-commit").write_text(COMMIT)
        check_source(tree)
        tree.rename(root)


def clean(root):
    check_source(root)
    # vcbuild may create a Release junction even with nobuild.
    link = root / "Release"
    if link.is_junction():
        link.rmdir()
    out = root / "out"
    if out.is_symlink() or out.is_junction():
        raise RuntimeError(f"Refusing to clean redirected output: {out}")
    if out.exists():
        shutil.rmtree(out)
    for name in ("config.gypi", "node.sln"):
        (root / name).unlink(missing_ok=True)


def commands(arch, jobs, profile, prefix):
    if WINDOWS:
        # vcbuild's explicit "release" also requests LTCG and cctest. Its default
        # configuration is already Release. Keep its ClangCL and GYP discovery.
        configure = ["cmd.exe", "/d", "/c", "vcbuild.bat", arch, "openssl-no-asm", "projgen", "nobuild"]
        build = ["msbuild", "node.sln", "/t:node", "/p:Configuration=Release",
                 f"/p:Platform={arch.upper() if arch == 'arm64' else arch}",
                 f"/m:{min(2, jobs)}", "/p:UseMultiToolTask=true",
                 "/p:EnforceProcessCountAcrossBuilds=true", f"/p:MultiProcMaxCount={jobs}",
                 "/nr:false", "/nologo", "/v:minimal"]
        if profile:
            build += [f"/bl:{prefix}.binlog;ProjectImports=None", "/clp:PerformanceSummary"]
    else:
        configure = [sys.executable, "configure", f"--dest-cpu={arch}", "--openssl-no-asm",
                     "--write-snapshot-as-array-literals"]
        # The top-level node rule calls the generated Makefile's broader default goal.
        build = ["make", "-C", "out", f"-j{jobs}", "BUILDTYPE=Release", "node"]
        if profile:
            build += ["V=1", "CFLAGS.target=$(CPPFLAGS) $(CFLAGS) -ftime-trace",
                      "CXXFLAGS.target=$(CPPFLAGS) $(CXXFLAGS) -ftime-trace"]
    return configure, build


def check_config(root, arch):
    config = ast.literal_eval((root / "config.gypi").read_text(encoding="utf-8"))
    expected = {"host_arch": arch, "target_arch": arch, "node_target_type": "executable",
                "openssl_no_asm": 1, "node_use_openssl": "true", "node_with_ltcg": "false",
                "enable_lto": "false", "node_use_node_snapshot": "true", "clang": 1,
                "node_write_snapshot_as_array_literals": "true",
                "node_use_node_code_cache": "true", "v8_enable_i18n_support": 1, "icu_small": "false"}
    variables = config["variables"]
    for key, value in expected.items():
        if variables.get(key) != value:
            raise RuntimeError(f"Expected {key}={value}, got {variables.get(key)}")
    project = root / ("node.sln" if WINDOWS else "out/Makefile")
    if not project.is_file() or config["target_defaults"]["default_configuration"] != "Release":
        raise RuntimeError(f"Missing Release configuration: {project}")
    return {key: variables.get(key) for key in (*expected, "llvm_version")}


def collect_clang_times(output, prefix):
    # Keep one total per compiler invocation, not thousands of full event streams.
    count = 0
    with Path(f"{prefix}_units.jsonl").open("w", encoding="utf-8") as dest:
        for obj in output.rglob("*.o"):
            trace = obj.with_suffix(".json")
            if not trace.is_file():
                continue
            events = json.loads(trace.read_bytes())["traceEvents"]
            total = next(e for e in events if e["name"] == "Total ExecuteCompiler")
            unit = {"object": str(obj.relative_to(output)), "seconds": total["dur"] / 1e6}
            dest.write(json.dumps(unit) + "\n")
            count += 1
    if not count:
        raise RuntimeError("No Clang time traces collected")
    return count


def process_sample(root_pid):
    """Cumulative CPU seconds for live members of this build tree only."""
    if WINDOWS:
        command = ["pwsh", "-NoProfile", "-Command",
                   "Get-CimInstance Win32_Process -Property ProcessId,ParentProcessId,KernelModeTime,"
                   "UserModeTime,Name | ForEach-Object { "
                   "'{0} {1} {2} {3}' -f $_.ProcessId,$_.ParentProcessId,"
                   "([long]$_.KernelModeTime + [long]$_.UserModeTime),$_.Name }"]
    else:
        command = ["ps", "-axo", "pid=,ppid=,time=,comm="]
    children = {}
    for line in subprocess.check_output(command, text=True, errors="replace", timeout=15).splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4 or not fields[0].isdigit():
            continue
        pid, parent, cpu, name = fields
        children.setdefault(int(parent), []).append((int(pid), cpu, name))
    pending = [root_pid]
    sample = []
    while pending:
        for pid, cpu, name in children.pop(pending.pop(), []):
            pending.append(pid)
            if WINDOWS:
                seconds = int(cpu) / 1e7
            else:
                seconds = 0
                for part in cpu.split(":"):
                    seconds = seconds * 60 + float(part)
            sample.append({"pid": pid, "name": Path(name).name, "cpu_s": seconds})
    return sample


def profile_build(command, prefix, **kwargs):
    with Path(f"{prefix}_cpu.jsonl").open("w", encoding="utf-8") as samples, \
            subprocess.Popen(command, **kwargs) as build:
        started = time.perf_counter()
        while True:
            try:
                if build.wait(timeout=5):
                    raise subprocess.CalledProcessError(build.returncode, command)
                break
            except subprocess.TimeoutExpired:
                sample = process_sample(build.pid)
                samples.write(json.dumps({"elapsed": time.perf_counter() - started, "children": sample}) + "\n")
                samples.flush()


def run_loop(root, data, arch, args):
    mode = "profile" if args.profile else "timing"
    prefix = data / f"{MODULE}_{mode}_{args.loop:03}"
    configure, build = commands(arch, args.jobs, args.profile, prefix)
    row = dict(loop=args.loop, mode=mode, platform=sys.platform, arch=arch, jobs=args.jobs,
               commit=COMMIT, source=str(root), python=platform.python_version(),
               configure=configure, build=build, seconds={}, status="failed")
    env = os.environ.copy()
    for key in ("CONFIG_FLAGS", "MSBUILD_ARGS", "MAKEFLAGS", "GYP_DEFINES", "NODE_OPTIONS",
                "CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "CL", "_CL_"):
        env.pop(key, None)
    if not WINDOWS:
        env.update(CC="clang", CXX="clang++", LC_ALL="C")
    try:
        row["phase"] = "clean"
        start = time.perf_counter()
        clean(root)
        row["seconds"]["clean"] = time.perf_counter() - start
        for phase, command in (("configure", configure), ("build", build)):
            row["phase"] = phase
            print(f"Node.js {mode} loop {args.loop} {phase}: {command}", flush=True)
            with Path(f"{prefix}_{phase}.log").open("wb") as log:
                start = time.perf_counter()
                options = dict(cwd=root, env=env, stdout=log, stderr=subprocess.STDOUT)
                if phase == "build" and args.profile:
                    profile_build(command, prefix, **options)
                else:
                    subprocess.run(command, check=True, **options)
                row["seconds"][phase] = time.perf_counter() - start
            if phase == "configure":
                row["config"] = check_config(root, arch)

        row["phase"] = "verify"
        start = time.perf_counter()
        output = root / "out" / "Release"
        binary = output / ("node.exe" if WINDOWS else "node")
        identity = subprocess.check_output([binary, "-p", "process.version + ' ' + process.arch"],
                                           cwd=root, env=env, text=True).strip()
        if identity != f"v25.0.0 {arch}":
            raise RuntimeError(f"Unexpected node binary: {identity}")
        row["binary"] = identity
        tools = [["msbuild", "-nologo", "-version"]] if WINDOWS else [["clang", "--version"], ["make", "--version"]]
        row["tools"] = {cmd[0]: subprocess.check_output(cmd, env=env, text=True).splitlines()[0] for cmd in tools}
        object_suffix = ".obj" if WINDOWS else ".o"
        object_files, products = [], []
        for path in output.rglob("*"):
            if path.suffix == object_suffix:
                object_files.append(str(path.relative_to(output)))
            elif path.suffix in (".a", ".lib", ".exe", ".dll", ".dylib") or (
                    not WINDOWS and path.parent == output and path.is_file() and os.access(path, os.X_OK)):
                products.append(str(path.relative_to(output)))
        row["products"] = sorted(products)
        objects = sorted(object_files)
        if not objects:
            raise RuntimeError("No compiled objects found")
        row["objects"] = len(objects)
        Path(f"{prefix}_objects.txt").write_text("\n".join(objects) + "\n", encoding="utf-8")
        if args.profile:
            if WINDOWS:
                if not Path(f"{prefix}.binlog").stat().st_size:
                    raise RuntimeError("Empty MSBuild binary log")
            else:
                row["traced_units"] = collect_clang_times(output, prefix)
        row["seconds"]["verify"] = time.perf_counter() - start
        row.update(status="ok", phase="complete")
    finally:
        with (data / "nodejs_phases.jsonl").open("a", encoding="utf-8") as log:
            log.write(json.dumps(row) + "\n")
    seconds = row["seconds"]["build"]
    print(f"Node.js {mode} metrics: {identity}, {len(objects)} objects, scenario_runtime={seconds:.3f}s")
    (data / f"{MODULE}_results.csv").write_text(
        f"scenario_runtime,{seconds:.6f}\nbuild_time,{seconds:.6f}\nprofile,{int(args.profile)}\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("prepare", "build", "clean"))
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--loop", type=int, default=1)
    parser.add_argument("--profile", action="store_true")
    parser.add_argument("--root", default="")
    args = parser.parse_args()
    if not 1 <= args.jobs <= 64 or args.loop < 1:
        parser.error("Expected jobs in 1..64 and a positive loop number")
    if sys.platform not in ("win32", "darwin") or sys.version_info[:3] != (3, 12, 10):
        parser.error("Expected Windows or macOS with pyenv Python 3.12.10")
    arch = {"arm64": "arm64", "amd64": "x64", "x86_64": "x64"}[platform.machine().lower()]
    bin_dir = Path(__file__).resolve().parents[1]
    if bin_dir.name != "hobl_bin":
        parser.error("Run from the staged scenario resources under hobl_bin")
    root = Path(args.root) if args.root else (bin_dir / f"node25-aligned-{COMMIT[:10]}")
    if args.action == "prepare":
        prepare(root)
    elif args.action == "clean":
        clean(root)
    else:
        run_loop(root, bin_dir.parent / "hobl_data", arch, args)


if __name__ == "__main__":
    main()
