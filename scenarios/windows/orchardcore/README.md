# Matched OrchardCore builds

`orchardcore` (Windows Arm64) and `mac_orchardcore` (Apple Silicon) run the
same standard-library Python worker. They build `OrchardCore.slnx`, not Aspire
or a repository CI wrapper. These are research scenarios; validate both devices
with a one-loop diagnostic before collecting timings.

| `revision` | OrchardCMS/OrchardCore commit |
|---|---|
| `h01` | `245e8155137389d20ae5624ae020ace1e00d357f` |
| `m01` (default) | `d31bdda7648b74aa301cec80e3b4025e2f49a1aa` |

## Prerequisites

Use an exclusively scheduled DUT with Git, writable workload storage and access
to GitHub, the .NET download service, NuGet and the configured translation feed.
Windows needs PowerShell 7 and an existing native Arm64 Python 3.9+ selected by
`pyenv which python`. macOS needs the Command Line Tools and native
`/usr/bin/python3` (3.9+). No Python packages or system SDK are installed.

The worker verifies the [official SDK archive hashes](https://builds.dotnet.microsoft.com/dotnet/release-metadata/11.0/releases.json)
for .NET 11.0.100, extracts into a new private directory and checks the selected
SDK version and RID. It shallow-fetches only the selected SHA and preserves
non-SDK fields in `global.json`, selecting `latestFeature`, no prereleases.
The default `feed=origin` keeps the upstream package sources. `feed=mirror`
substitutes the Microsoft package feed proxy for nuget.org only. Choose one
policy explicitly for both devices; there is no automatic fallback.

The workload root is `hobl_oc` on the Windows script drive or explicit
`workload_drive`, or alongside `hobl_bin` on macOS. Source, output, SDK,
CLI home, temp and caches are private per revision, drive, feed and compiler.
Prep markers also include the native RID, SDK, revision hash and prep version.
Only scripts are refreshed on each stock row. The worker rechecks the manifest
and refuses changed tracked source, missing artifacts or stale private servers.
After an interrupted run, check the owner of `orchardcore_worker.lock` and
the affected private layout before manual recovery. Never shut down unrelated
build servers or remove shared toolchains. The worker does not configure
volumes, trust, protection, power or system settings.

## Rows

Pass these as HOBL scenario parameters, using `mac_orchardcore:` instead of
`orchardcore:` on macOS and omitting both Windows-only parameters:

```text
orchardcore:revision=h01 orchardcore:workload_drive=C: orchardcore:filesystem=NTFS orchardcore:loops=1 orchardcore:binlog=1
orchardcore:revision=m01 orchardcore:workload_drive=E: orchardcore:filesystem=ReFS orchardcore:loops=11 orchardcore:binlog=0
mac_orchardcore:revision=m01 mac_orchardcore:loops=11 mac_orchardcore:binlog=0
```

`filesystem=auto` records the detected format. `NTFS` and `ReFS` enforce it
before prep; ReFS alone does not prove Dev Drive trust or scanner policy.
Confirm those separately before interpreting a storage comparison.

One `dotnet restore OrchardCore.slnx -v:m` per row runs before measurement,
including when the prep marker exists. `restored.json` records declared TFMs
for 256 enabled project paths after checking cache and config isolation.
Every loop requires `dotnet clean OrchardCore.slnx -v:q` to succeed and times
only `dotnet build OrchardCore.slnx --no-restore -v:m`. All three use
`-nologo -tl:off -p:NuGetAudit=false -p:TreatWarningsAsErrors=false
-p:MSBuildTreatWarningsAsErrors=false -p:CodeAnalysisTreatWarningsAsErrors=false`.
Default configuration and parallelism are unchanged. Each row starts without
private servers and requires one stable compiler server across loops.

`loops` defaults to 11. The row CSV reports `scenario_runtime` and `build_time`
as the mean wall seconds excluding loop 1, plus the median and sample SD when
defined. For a single-loop smoke it reports that loop only. Unique result
directories include SDK info, metadata, restore/clean/build logs and per-loop
`rounds.ndjson`. Only `binlog=1` adds separate per-loop binary logs without
embedded project imports. Keep logs private: they may still contain environment
details. Never pool diagnostics with timings or combine revisions. Verify
project/TFM/RID, Csc, executed CoreCompile and Copy counts before comparing
platforms. Use same-boot counterbalanced rows and repeat on another boot.

## Optional compiler-server comparison

`roslyn=stock` (default) never looks up or uploads a replacement. `roslyn=fixed`
requires a separately supplied managed `downloads/net_aspire/VBCSCompiler.dll`
on the controller, built from the SDK compiler revision with the
[buffered request-read change](https://github.com/dotnet/roslyn/pull/86827).
The host and DUT require SHA-256
`51bf168831e815d277402b6bbf7eb4c6e7544dfb66d99abe7b1142bd63c6e065`.
No payload is distributed. Only the fresh **fixed** SDK extraction receives the
file; the system and stock copies are never patched. A missing or unexpected
payload fails the row. Smoke-test compatibility separately on each OS. This
contrast includes the server rebuild, not just the source change.

Offline checks from the HOBL root, without a DUT:

```powershell
python -B .\core\hobl.py -dv "orchardcore mac_orchardcore"
python -B -m unittest discover -s .\scenarios\common\_orchardcore\tests -b
```
