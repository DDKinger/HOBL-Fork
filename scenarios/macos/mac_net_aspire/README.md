# mac_net_aspire: matched ILLink study

Use `mac_net_aspire:illink_analyzers=stock` or `mac_net_aspire:illink_analyzers=new`
on **every** row of a stock/new/new/stock comparison. Omitting the parameter preserves
the ordinary run. Both arms keep Aspire `23127cfd`, the repository SDK 11.0.100,
the stock compiler server and the existing prep marker. No Roslyn patch or sharding.

Only `new` redirects the existing ILLink analyzer and code-fix inputs before
`CoreCompile` to `12.0.0-alpha.1.26612.102` (see `illink_analyzer/PROVENANCE.txt`).
Neither arm edits NuGet packages, the SDK or the checkout. Both restart build
servers before the first loop, reuse them during the row, and shut them down on
teardown. Clean, restore and input validation are outside the timer. Only
`./dotnet.sh build Aspire.slnx --no-restore` is timed with `binlog=0`.

Require successful rows, matching compiler hashes, validated ILLink paths and
hashes for both target frameworks, and the expected 48 + 39 input counts from
Plan 22513. `mac_net_aspire_illink.trace` records loop, arm, wall seconds and
compiler hash; `mac_net_aspire_illink_<loop>.inputs` lists distinct analyzer inputs.
These are input checks, not analyzer execution profiles. Exclude loop 1 **per row**.
Compare with stock-server Windows rows, not a Roslyn-patched combination.

## Separate CPU and binlog profiles

Add `mac_net_aspire:cpu_account=1` to an explicit `illink_analyzers=stock` or `new`
row. The repository-local runtime starts the same sampler as on Windows after
clean/restore, waits for readiness and stops it immediately after the timed build.
The profile trace is `mac_net_aspire_illink_profile.trace`. Use `cpu_account/loopN.json`
and the adjacent role/process/sample CSVs, not `/usr/bin/time` user+sys for reused
servers. With `mac_net_aspire:binlog=1` match `mac_net_aspire_build_loopN.binlog`.
Discard loop 1; check window, coverage and warnings before comparing process roles.
Keep binlogs and process command lines internal. Never mix profiles with timed rows.
