# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Standalone, standard-library-only OrchardCore workload shared by both DUTs."""
import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path


VERSION = "1"
SDK = "11.0.100"
PINS = {
    "h01": "245e8155137389d20ae5624ae020ace1e00d357f",
    "m01": "d31bdda7648b74aa301cec80e3b4025e2f49a1aa",
}
# SHA-512 from the .NET 11 release metadata, not an unversioned installer.
ARCHIVES = {
    "win-arm64": ("zip", "8046f940a70c57428c09a732c9e618939af1695b06cba80fc536e2d2d23039cd"
                        "c9eed314193aaa23ab20096480aa9e226d9f5fd166ea4357185f30ba31e37f7a"),
    "osx-arm64": ("tar.gz", "6c8978e0a8f24a04b69a539fe29edf0c68e3247e46e24afb4920ee479e2ce125"
                           "6b17fdf0626f8835b9c743784c08b40ecb25abdd8dd49fc99d040daf1ddb4de2"),
}
WINDOWS_STOCK = "34fbec0fe27fb2a42a25072ce6f411c1304209a2314760259de6a786f1eccdd0"
FIXED = "51bf168831e815d277402b6bbf7eb4c6e7544dfb66d99abe7b1142bd63c6e065"
SERVER = Path("sdk", SDK, "Roslyn", "bincore", "VBCSCompiler.dll")
COMMON = ["-nologo", "-tl:off", "-p:NuGetAudit=false", "-p:TreatWarningsAsErrors=false",
          "-p:MSBuildTreatWarningsAsErrors=false", "-p:CodeAnalysisTreatWarningsAsErrors=false"]


class Options:
    def __init__(self, rid, revision, drive, roslyn, feed, loops, binlog, filesystem="auto"):
        if rid not in ARCHIVES or revision not in PINS or roslyn not in ("stock", "fixed"):
            raise ValueError("Invalid platform, source revision or compiler")
        if feed not in ("origin", "mirror") or binlog not in ("0", "1"):
            raise ValueError("Invalid package feed or binary logging option")
        if not re.fullmatch(r"[1-9][0-9]*", loops) or int(loops) > 100:
            raise ValueError("loops must be between 1 and 100")
        self.windows = rid == "win-arm64"
        if self.windows and not re.fullmatch("[A-Za-z]:", drive):
            raise ValueError("Expected a workload drive letter followed by a colon")
        if not self.windows and drive not in ("", "-"):
            raise ValueError("workload_drive is Windows-only")
        if filesystem not in (("auto", "NTFS", "ReFS") if self.windows else ("auto",)):
            raise ValueError("Invalid filesystem requirement")
        self.filesystem = filesystem
        self.rid, self.revision, self.drive = rid, revision, drive.upper() if self.windows else "-"
        self.roslyn, self.feed, self.loops, self.binlog = roslyn, feed, int(loops), binlog == "1"
        self.module = "orchardcore" if self.windows else "mac_orchardcore"
        self.identity = f"{VERSION}_{rid}_{revision}_{PINS[revision][:8]}_{SDK}_{self.drive[0]}_{roslyn}_{feed}"

    def arguments(self):
        return (f"{self.rid} {self.revision} {self.drive} {self.roslyn} {self.feed} "
                f"{self.loops} {int(self.binlog)} {self.filesystem}")

    def layout(self, base):
        # Keep TMPDIR short enough for Unix-domain compiler-server sockets.
        return base / "hobl_oc" / f"{VERSION}_{self.revision}_{self.roslyn[0]}{self.feed[0]}"


def digest(path, algorithm="sha256"):
    result = hashlib.new(algorithm)
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def check_hash(path, expected, algorithm="sha256"):
    if digest(path, algorithm) != expected:
        raise ValueError(f"Unexpected {algorithm} for {path}")


def capture(*args, **kwargs):
    return subprocess.check_output(args, text=True, encoding="utf-8", errors="replace", **kwargs).strip()


def private_environment(root):
    env = {k: v for k, v in os.environ.items()
           if not k.upper().startswith(("NUGET_", "DOTNET_", "MSBUILD", "ROSLYN", "VBCS", "CSC_"))
           and k.upper() not in ("USESHAREDCOMPILATION", "RESTORECONFIGFILE", "CI")}
    for key, folder in {
        "DOTNET_ROOT": "d", "DOTNET_CLI_HOME": "home", "HOME": "home", "USERPROFILE": "home",
        "APPDATA": "home/roaming", "LOCALAPPDATA": "home/local", "NUGET_PACKAGES": "p",
        "NUGET_HTTP_CACHE_PATH": "http", "NUGET_PLUGINS_CACHE_PATH": "plugins", "NUGET_SCRATCH": "scratch",
        "TEMP": "t", "TMP": "t", "TMPDIR": "t",
    }.items():
        (root / folder).mkdir(parents=True, exist_ok=True)
        env[key] = str(root / folder)
    env.update(PATH=str(root / "d") + os.pathsep + env["PATH"],
               RestoreConfigFile=str(root / "s" / "NuGet.config"), DOTNET_CLI_UI_LANGUAGE="en-US",
               DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", DOTNET_MULTILEVEL_LOOKUP="0",
               DOTNET_SKIP_FIRST_TIME_EXPERIENCE="1", DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE="1",
               DOTNET_ADD_GLOBAL_TOOLS_TO_PATH="false", DOTNET_GENERATE_ASPNET_CERTIFICATE="false",
               GIT_TERMINAL_PROMPT="0")
    return env


def install_sdk(root, options):
    extension, checksum = ARCHIVES[options.rid]
    name = f"dotnet-sdk-{SDK}-{options.rid}.{extension}"
    archive = root / name
    with urllib.request.urlopen(f"https://builds.dotnet.microsoft.com/dotnet/Sdk/{SDK}/{name}", timeout=180) as response:
        with archive.open("xb") as out:
            shutil.copyfileobj(response, out)
    check_hash(archive, checksum, "sha512")
    sdk = root / "d"
    sdk.mkdir()
    if options.windows:
        with zipfile.ZipFile(archive) as package:
            package.extractall(sdk)
        check_hash(sdk / SERVER, WINDOWS_STOCK)
    else:
        subprocess.run(["/usr/bin/tar", "-xzf", archive, "-C", sdk], check=True)
    archive.unlink()
    if options.roslyn == "fixed":
        # This is a fresh, unpublished extraction, never the stock or system SDK.
        payload = Path(__file__).parent / "orchardcore_payload" / SERVER.name
        check_hash(payload, FIXED)
        shutil.copyfile(payload, sdk / SERVER)
        check_hash(sdk / SERVER, FIXED)


def configure(src, feed):
    config = src / "global.json"
    content = json.loads(config.read_text(encoding="utf-8-sig"))
    if content["sdk"]["version"] != SDK:
        raise ValueError("Native SDK pin changed")
    content["sdk"] = {"version": SDK, "rollForward": "latestFeature", "allowPrerelease": False}
    config.write_text(json.dumps(content, indent=2) + "\n", encoding="utf-8")
    if feed == "mirror":
        nuget = src / "NuGet.config"
        text = nuget.read_text(encoding="utf-8-sig")
        url = "https://api.nuget.org/v3/index.json"
        if text.count(url) != 1:
            raise ValueError("Unexpected NuGet source configuration")
        nuget.write_text(text.replace(url, "https://packagefeedproxy.microsoft.io/nuget/v3/index.json"),
                         encoding="utf-8")


def manifest(root, options):
    src = root / "s"
    sha = capture("git", "-C", src, "rev-parse", "HEAD")
    changed = capture("git", "-C", src, "diff", "--name-only", "HEAD").splitlines()
    if sha != PINS[options.revision] or set(changed) - {"global.json", "NuGet.config"}:
        raise ValueError("Checkout is not the pinned tree")
    server = digest(root / "d" / SERVER)
    if (options.roslyn == "fixed" and server != FIXED) or (options.roslyn == "stock" and server == FIXED):
        raise ValueError("Compiler does not match the requested variant")
    if options.windows and options.roslyn == "stock" and server != WINDOWS_STOCK:
        raise ValueError("Unexpected Windows stock compiler")
    return dict(identity=options.identity, sha=sha, sdk=SDK, rid=options.rid, roslyn=options.roslyn,
                server_sha256=server, archive_sha512=ARCHIVES[options.rid][1],
                configs={f: digest(src / f) for f in ("global.json", "NuGet.config", "OrchardCore.slnx")})


def prepare(root, options):
    root.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root.parent, prefix="prep-") as temp:
        stage = Path(temp) / "layout"
        stage.mkdir()
        install_sdk(stage, options)
        src = stage / "s"
        env = private_environment(stage)
        subprocess.run(["git", "init", "-q", src], env=env, check=True)
        git = ["git", "-C", src, "-c", "core.longpaths=true", "-c", "credential.helper="]
        for args in (["remote", "add", "origin", "https://github.com/OrchardCMS/OrchardCore.git"],
                     ["fetch", "-q", "--depth", "1", "origin", PINS[options.revision]],
                     ["checkout", "-q", "--detach", PINS[options.revision]]):
            subprocess.run(git + args, env=env, check=True)
        configure(src, options.feed)
        (stage / "layout.json").write_text(json.dumps(manifest(stage, options)), encoding="utf-8")
        stage.rename(root)


def servers(sdk):
    """Only compiler and MSBuild servers under this exclusive, initially idle private SDK."""
    if os.name == "nt":
        script = r"""
        $ErrorActionPreference='Stop'
        $base = $env:DOTNET_ROOT + '\'
        Get-CimInstance Win32_Process -Filter "Name='MSBuild.exe' OR Name='VBCSCompiler.exe' OR Name='dotnet.exe'" |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($base, 'OrdinalIgnoreCase') } |
            ForEach-Object {
                if ($_.Name -eq 'VBCSCompiler.exe' -or $_.CommandLine -match 'VBCSCompiler\.dll') {
                    "$($_.ProcessId) compiler"
                } elseif ($_.Name -eq 'MSBuild.exe' -or $_.CommandLine -match 'MSBuild\.dll') {
                    "$($_.ProcessId) msbuild"
                }
            }
        """
        lines = capture("pwsh", "-NoProfile", "-NonInteractive", "-Command", script,
                        env=dict(os.environ, DOTNET_ROOT=str(sdk))).splitlines()
        return {int(line.split()[0]): line.split()[1] for line in lines}

    found = {}
    for line in capture("/bin/ps", "-axww", "-o", "pid=,command=").splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) != 2:
            continue
        pid, command = fields
        if not command.lstrip('"').startswith(str(sdk) + "/"):
            continue
        if "/VBCSCompiler" in command:
            found[int(pid)] = "compiler"
        elif "/MSBuild" in command:
            found[int(pid)] = "msbuild"
    return found


def close_servers(sdk):
    for pid in servers(sdk):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    for _ in range(20):
        if not servers(sdk):
            return
        time.sleep(0.25)
    raise RuntimeError("Private build servers did not exit")


def invoke(command, src, env, log):
    with log.open("xb") as out:
        start = time.perf_counter()
        result = subprocess.run(command, cwd=src, env=env, stdout=out, stderr=subprocess.STDOUT)
        elapsed = time.perf_counter() - start
    result.check_returncode()
    return elapsed


def restore_inventory(src, env):
    projects = {}
    solution = ET.parse(src / "OrchardCore.slnx")
    for entry in solution.iter("Project"):
        if entry.find("Build[@Project='false']") is not None:
            continue
        name = entry.attrib["Path"]
        assets = (src / name).parent / "obj" / "project.assets.json"
        restore = json.loads(assets.read_text(encoding="utf-8-sig"))["project"]["restore"]
        configs = [Path(p) for p in restore["configFilePaths"]]
        if configs != [Path(env["RestoreConfigFile"])] or Path(restore["packagesPath"]) != Path(env["NUGET_PACKAGES"]):
            raise RuntimeError(f"Unexpected NuGet configuration or package cache for {name}")
        projects[name] = restore["originalTargetFrameworks"]
    if len(projects) != 256:
        raise RuntimeError(f"Unexpected restored project count: {len(projects)}")
    return projects


def rounds(options, src, dotnet, env, logs, server_hash):
    solution = str(src / "OrchardCore.slnx")
    expected_pid = None
    times = []
    with (logs / "rounds.ndjson").open("x", encoding="utf-8") as rows:
        for index in range(1, options.loops + 1):
            record = dict(loop=index, warmup=index == 1, binlog=options.binlog, phase="verify", success=False)
            try:
                version = capture(dotnet, "--version", cwd=src, env=env)
                print(f"Running loop {index}; Active SDK version: {version}; dotnet: {dotnet}", flush=True)
                if version != SDK:
                    raise ValueError("SDK changed")
                check_hash(dotnet.parent / SERVER, server_hash)
                record.update(phase="clean", sdk=version, server_sha256=server_hash)
                invoke([dotnet, "clean", solution, "-v:q", *COMMON], src, env, logs / f"{index}.clean.log")
                command = [dotnet, "build", solution, "--no-restore", "-v:m", *COMMON]
                if options.binlog:
                    command.append(f"-bl:{logs / f'build-{index}.binlog'};ProjectImports=None")
                record.update(phase="build", start_unix=time.time())
                elapsed = invoke(command, src, env, logs / f"{index}.build.log")
                record.update(phase="server", build_time=elapsed)
                pids = [pid for pid, role in servers(dotnet.parent).items() if role == "compiler"]
                record["compiler_pids"] = pids
                if len(pids) != 1 or expected_pid not in (None, pids[0]):
                    raise RuntimeError("Expected one stable private compiler server")
                expected_pid = pids[0]
                if options.binlog and not (logs / f"build-{index}.binlog").stat().st_size:
                    raise RuntimeError("Missing diagnostic binlog")
                record.update(phase="done", success=True)
                times.append(elapsed)
                print(f"Loop {index}: build_time={elapsed:.6f}s", flush=True)
            except subprocess.CalledProcessError as error:
                record["exit"] = error.returncode
                raise
            finally:
                record["end_unix"] = time.time()
                rows.write(json.dumps(record) + "\n")
                rows.flush()
    return times


def metrics(options, data, times):
    samples = times[1:] if len(times) > 1 else times
    mean = statistics.mean(samples)
    print(f"=== OrchardCore metrics summary: scenario_runtime={mean:.6f}s; "
          f"build_time={mean:.6f}s; samples={len(samples)}; binlog={int(options.binlog)} ===")
    with (data / f"{options.module}_results.csv").open("x", encoding="utf-8") as out:
        out.write(f"scenario_runtime,{mean:.6f}\nbuild_time,{mean:.6f}\nsamples,{len(samples)}\n")
        out.write(f"median,{statistics.median(samples):.6f}\nbinlog,{int(options.binlog)}\n")
        if len(samples) > 1:
            out.write(f"sample_sd,{statistics.stdev(samples):.6f}\n")


def execute(phase, options, data):
    if phase not in ("prep", "restore", "run"):
        raise ValueError("Unknown phase")
    if (sys.platform, platform.machine().lower()) != (("win32" if options.windows else "darwin"), "arm64"):
        raise RuntimeError(f"Expected native {options.rid} Python")
    base = Path(options.drive + "\\") if options.windows else Path(__file__).resolve().parent.parent
    if not base.is_dir() or not data.is_dir():
        raise FileNotFoundError("DUT workload volume or results directory missing")
    if options.windows:
        filesystem = capture("pwsh", "-NoProfile", "-Command", f"[IO.DriveInfo]::new('{options.drive}').DriveFormat")
        if options.filesystem != "auto" and filesystem.lower() != options.filesystem.lower():
            raise RuntimeError(f"Expected {options.filesystem} on {base}, found {filesystem}")
        boot = capture("pwsh", "-NoProfile", "-Command", "(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o')")
    else:
        volume = plistlib.loads(subprocess.check_output(["/usr/sbin/diskutil", "info", "-plist", "/"]))
        filesystem = volume.get("FilesystemType", "unknown")
        boot = capture("/usr/sbin/sysctl", "-n", "kern.boottime")
    root = options.layout(base)
    if phase == "prep" and not root.exists():
        prepare(root, options)
    meta = manifest(root, options)
    if meta != json.loads((root / "layout.json").read_text(encoding="utf-8")):
        raise ValueError("Stale private SDK, checkout or configuration; inspect the layout before re-preparing")
    env = private_environment(root)
    src, sdk = root / "s", root / "d"
    dotnet = sdk / ("dotnet.exe" if options.windows else "dotnet")
    if servers(sdk):
        raise RuntimeError("Private SDK already in use; refusing to interrupt existing processes")
    logs = data / f"{options.module}_{phase}_{uuid.uuid4().hex[:12]}"
    logs.mkdir()
    info = capture(dotnet, "--info", cwd=src, env=env)
    (logs / "dotnet-info.log").write_text(info, encoding="utf-8")
    if not re.search(rf"(?m)^\s*RID:\s*{options.rid}\s*$", info) or capture(dotnet, "--version", cwd=src, env=env) != SDK:
        raise RuntimeError("SDK version or architecture mismatch")
    meta.update(root=str(root), filesystem=filesystem, boot=boot, cpu_count=os.cpu_count(), common=COMMON,
                loops=options.loops, binlog=options.binlog, phase=phase, os=platform.platform())
    (logs / "meta.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
    print(json.dumps(meta), flush=True)
    try:
        if phase != "run":
            invoke([dotnet, "restore", str(src / "OrchardCore.slnx"), "-v:m", *COMMON],
                   src, env, logs / "restore.log")
            inventory = restore_inventory(src, env)
            (logs / "restored.json").write_text(json.dumps(inventory, indent=2, sort_keys=True), encoding="utf-8")
            return
        times = rounds(options, src, dotnet, env, logs, meta["server_sha256"])
    finally:
        close_servers(sdk)
    metrics(options, data, times)


def main(phase, options, data):
    lock = Path(__file__).with_suffix(".lock")
    with lock.open("x", encoding="utf-8") as stream:
        stream.write(str(os.getpid()))
    try:
        execute(phase, options, data)
    finally:
        lock.unlink()


if __name__ == "__main__":
    try:
        main(sys.argv[1], Options(*sys.argv[2:-1]), Path(sys.argv[-1]))
    except Exception as exc:
        print(f" ERROR - {exc}", file=sys.stderr)
        sys.exit(1)
