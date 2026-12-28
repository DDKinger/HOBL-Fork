# Node.js Build Workload

Builds [Node.js](https://github.com/nodejs/node) v25.0.0 from source with the Visual Studio
build system (`vcbuild.bat`, ClangCL for v25), compiling the runtime and OpenSSL with `openssl-no-asm` for
cross-architecture reproducibility. It reports total build time — a heavy C++ build benchmark.

## What HOBL sets up (from `nodejs_resources/nodejs_prep.ps1`)

- Visual Studio 2022 C++ build tools, Git, Python 3.12.10 (pyenv, required by `vcbuild.bat`)
- Downloads the `nodejs/node` v25.0.0 source zip and extracts it to
  `<drive>\hobl_bin\nodejs\node-25.0.0`

## Run it standalone (Windows)

```powershell
# + Visual Studio 2022 with "Desktop development with C++"
pyenv install 3.12.10; pyenv local 3.12.10

Invoke-WebRequest "https://github.com/nodejs/node/archive/refs/tags/v25.0.0.zip" -OutFile node.zip
Expand-Archive node.zip -DestinationPath .
cd node-25.0.0

# Timed workload (from a Developer prompt with VsDevCmd loaded)
.\vcbuild.bat clean x64 openssl-no-asm       # arm64 on ARM64 devices
.\vcbuild.bat release x64 openssl-no-asm
```

## Notes

- Requires PowerShell 7+. Expect a long build (tens of minutes).
- Set `PYTHON` / `PYTHONHOME` to your pyenv Python so `vcbuild.bat` finds it.
- HOBL teardown removes `out/`, `Release/`, and `Debug/` (frees ~2–3 GB). Default: 1 loop.

## Opt-in paired workload (`nodejs` and `mac_nodejs`)

```text
nodejs:aligned=1 nodejs:jobs=8 nodejs:loops=1 nodejs:profile=0
mac_nodejs:aligned=1 mac_nodejs:jobs=8 mac_nodejs:loops=1 mac_nodejs:profile=0
```

Both switches default to `0`. Omit the new options for the historical recipes, metrics
and prep markers. Scripts are refreshed individually even on a prep hit. Aligned runs
use separate resource directories, `_aligned1` prep markers and an isolated
`hobl_bin/node25-aligned-0b3a10d4c8` tree from the immutable v25.0.0 commit
`0b3a10d4c8ba5e15429287e725d22615be896e95`. They reuse prepared tools or run the
scenario's prerequisite setup on a cold device. Teardown keeps the source.

Only the Release `node` executable and its dependencies are requested. The worker removes
the isolated output tree and regenerates GYP projects before timing, checks `config.gypi`
(native architecture, no OpenSSL assembly, no LTCG/LTO, full ICU, snapshots as array
literals and code cache), then times only the native build process. Windows generates via
`vcbuild.bat <arch> openssl-no-asm projgen nobuild` (the explicit `release` token also
enables LTCG and cctest), then uses `msbuild node.sln /t:node`. macOS uses pyenv Python
to run `configure` without `--enable-static`, then `make -C out BUILDTYPE=Release node`.
`jobs` (1–64, default 8) sets the Windows multi-tool process budget with up to two MSBuild
nodes, or Make's `-j` budget. These are not equivalent schedulers or measured concurrency.

`nodejs_phases.jsonl` appends per-loop commands, phase seconds, tool/config evidence,
product names and object counts. Check the per-loop object manifests and fresh binary
identity before comparing work. `scenario_runtime` and `build_time` are build wall
seconds for the last loop. Keep `profile=1` in **separate aligned rows**: it adds
MSBuild binary logs on Windows or verbose Make and Clang per-object times on macOS,
plus live child CPU samples about every five seconds on both. Short-lived processes
can be missed; CPU samples and cumulative compiler times are not wall time. Keep logs
private. One loop is for smoke testing, not a performance baseline.
