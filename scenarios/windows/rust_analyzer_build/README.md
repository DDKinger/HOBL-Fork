# rust_analyzer_build

Clean offline release build of the rust-analyzer server on Windows.

## Self-contained scenario

This package owns its lifecycle module, `rust_analyzer_build_resources/build.py`,
`rust_analyzer_build_resources/invoke.ps1`, pinned JSON recipe, and regression tests.
There is no shared Rust scenario module or resource directory. The preparation
and build implementation is intentionally duplicated so removing another Rust
scenario does not remove this one's dependencies. Platform variants are also
self-contained, following HOBL's per-platform scenario layout.

The DUT receives only this package's resources in `<dut_exec_path>/rust_analyzer_build_resources`.
Its Python environment lives inside that directory; source, Rust installation,
Cargo cache, targets and ownership markers live in `<dut_exec_path>/rust_analyzer_build-work`.
Uploads preserve the existing environment. Prep verifies resources on every
setup, rather than trusting only the status marker. The resource-path change
uses prep version 2. Old prototype `rust_build_resources` directories are not
automatically deleted: inspect any existing DUT before removing legacy data.

## Prerequisites and parameters

Git, rustup, and native development tools must already be installed (Visual
Studio C++/SDK on Windows; Xcode Command Line Tools on macOS). Missing tools fail
explicitly. Prep uses HOBL pyenv, installs the pinned Python version only if
missing, and creates a private dependency-free venv without changing shared
Python packages.

Defaults: `loops=1`, `jobs=0` (all logical CPUs), `toolchain=1.100.0`, `linker=default`.
The JSON recipe pins source and compiler versions. Upstream default features
and release profiles are preserved. No distribution PGO, custom profile
overrides, plugin builds or release packaging are added.

| HOBL parameter | Windows behavior |
| --- | --- |
| `rust_analyzer_build:linker=default` | Preserve project settings. The pinned revision uses `link.exe` on Arm64 and `rust-lld` on x64. |
| `rust_analyzer_build:linker=rust-lld` | Require the prepared toolchain's `rust-lld.exe` and append `--config target.<host-triple>.linker="rust-lld"` to Cargo in both timing modes. |

The override applies to native build scripts, proc macros and the server binary.
For an Arm64 comparison, run `default`, `rust-lld`, `rust-lld`, `default` in
one boot with other parameters unchanged. Both choices use `rust-lld` on x64.
Standalone callers must pass the same `-Linker` (`--linker` in `build.py`) to
prep and run. Older prep receipts remain valid for `default`. `prepared.json`
and each build sample record `requested_linker` and the effective `linker_policy`;
`configured_linker` in the receipt is the upstream setting before any override.

Select `rust_analyzer_build` with the same HOBL profile and instrumentation used for other
developer scenarios. Windows/macOS x64 and Arm64 are supported by their
respective packages; Linux is not supported.

## Measurement and lifecycle

The default `timing_mode=wall` command is:

```text
cargo build --frozen --release -p PACKAGE --bin BINARY --jobs N
```

`scenario_runtime` and `build_time` are the same Cargo wall-clock interval.
Prep, downloads, native-tool discovery, target deletion, provenance checks,
binary smoke checks and result collection are outside this metric. The outer
HOBL DAQ/trace window may include wrapper work and is not the Cargo-only metric.
Every sample starts with empty compiler outputs; dependency sources and OS
caches remain warm. Ambient compiler overrides are removed; checked-in project
configuration remains intact.

Use a separate `timing_mode=diagnostic` run for `--timings --message-format=json`
and timestamped rustc linker logging. Only diagnostics require fresh artifact
messages and HTML; they never publish wall metrics. Both modes record unique
per-attempt JSON (including failures), Cargo logs, and verify the fresh binary.
Successful wall samples append key/value CSV rows. For `loops>1` keys include
`sample_0001_`, `sample_0002_`, etc.; single-loop metric names are unchanged.
For standalone multi-sample runs pass `-TimingMode wall -Loops N` on Windows
or append `--timing-mode wall --loops N` after the sample number on macOS.
macOS records child CPU/RSS; summed Cargo unit durations are not elapsed build time.
Cancellation targets only the owned process tree. Concurrent work is rejected.
Teardown removes only target outputs, preserving all prep-installed resources.
A stale lock requires operator investigation, not automatic deletion.

## Validation

From the repository root:

```text
python -B -m unittest discover -s scenarios/windows/rust_analyzer_build/rust_analyzer_build_resources/tests -v
```

Tests cover lifecycle ordering, failures, cancellation, owned cleanup, isolated
environments, and loading/running the scenario with only its package present.
Standalone CI uses this package's launcher with an explicit Python executable
and temporary work/data directories. Prior hosted build evidence is linked in
PR #223; relocation does not change the measured Cargo command or source pins.
Physical-DUT, SimpleRemote, DAQ and mixed-workload qualification remain separate.
