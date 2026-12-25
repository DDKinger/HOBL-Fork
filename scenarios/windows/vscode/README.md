# VS Code Build Workload

Compiles [Visual Studio Code](https://github.com/microsoft/vscode) (tag `1.132.0`) from source
via `npm run compile` (TypeScript → `out/`). It reports compile time — a large TypeScript /
Node.js build benchmark.

## What HOBL sets up (from `vscode_resources/vscode_prep.ps1`)

- Visual Studio 2022 C++ build tools (for native modules)
- Node.js 24.18.0 (winget), Git, Python 3.12.10 (pyenv, required by node-gyp)
- Clones `microsoft/vscode` @ `1.132.0` to `<drive>\vscode`; runs `npm install` during prep

## Run it standalone (Windows)

```powershell
winget install --id Git.Git --source winget
winget install --id OpenJS.NodeJS.24 --source winget --version 24.18.0 --architecture x64  # arm64 on ARM64
pyenv install 3.12.10; pyenv local 3.12.10
# + Visual Studio 2022 C++ build tools (needed by node-gyp)

git clone https://github.com/microsoft/vscode.git
cd vscode
git checkout 1.132.0
npm install

# Timed workload
npm run compile
```

## HOBL runs (Windows and macOS)

Use `vscode:loops=3 vscode:mode=clean` on Windows, or
`mac_vscode:loops=3 mac_vscode:mode=clean` on macOS. Defaults: one loop, `clean`.
Both scenarios upload their runners and `scenarios/common/vscode_benchmark` on every invocation.
Prep installs dependencies once; later runs require a clean tracked checkout at
`df53daabb18cd157bdb08c7f01c34df936cf12f4`, native Node v24.18.0 and npm 11.16.0.
Windows requires PowerShell 7+; ARM64 uses Visual Studio Community. macOS uses zsh,
the official `/usr/local/bin` Node package and the prep-time spdlog/fmt workaround.

### P4 diagnostics (not timing results)

Keep global tracing and `power_light` off. `vscode:diagnostic=etw vscode:loops=2`
records the command with WPR CPU and antimalware events; loop 2 also records FileIO.
`vscode:diagnostic=outputs vscode:mode=incremental` records `out/` timestamps and
content hashes after both invocations. `mac_vscode:diagnostic=cpu` samples the
`time` process tree with libproc every ~20 ms (`*_cpu.csv`; last observed totals,
not including work after the last observation). All diagnostics also run a separate
Monaco command after the first build to check its exit status. Default: `none`.

### P4 matched storage experiment (Windows, dedicated lab DUT only)

With the existing prep, use `vscode:layout=C` (NTFS) or `vscode:layout=D`
(trusted ReFS on the same disk). A one-time copy outside timing preserves the
prepared dependencies and localizes npm links. Both use `X:\vsc4\{s,npm,tmp}`
for checkout, npm cache and TEMP/TMP; Node remains on the OS drive. These
dedicated copies persist between rows; do not use them as working checkouts.
Use clean builds, `global:trace=0`, no `power_light`. `vscode:exclusions=1`
requires the dedicated layout and an authorized test environment. It measures
temporary path exclusions for those three directories and the Node installation
only during the build. Never interrupt a row: cleanup checks the original path
set, with a journal for teardown recovery. Check `*_run.log` for idle WPR,
same-boot evidence and restoration after **every** loop. Ordinary runs default
to `layout=default exclusions=0`.

### Controlled optimization A/B switches (`opt` and `diagnostic=verify_opt`)

Both Windows (`vscode:opt=<value>`) and macOS (`mac_vscode:opt=<value>`) accept
reversible, per-loop build-script patches applied outside timing and restored via
a write-ahead journal (`.git/hobl_vscode_opt.json`) in `finally` / `trap` and
teardown:

- `none` (default): unmodified VS Code `1.132.0` (`df53daab`).
- `draft_a`: fixes `build/gulpfile.editor.ts` `monaco-typecheck` to resolve the
  real `typescript` (`@typescript/typescript6`) `bin/tsc6` entrypoint via
  `createRequire`, launch via `process.execPath`, capture `stderr`, and reject
  non-zero exit codes/signals on `close`.
- `draft_a_tsgo`: migrates `monaco-typecheck` from single-threaded JS `tsc6` to
  the repository's native TS7 `spawnTsgo` helper (matching `package.json`'s
  `monaco-compile-check`), isolating its incremental cache under
  `.build/tsconfig.monaco.typecheck.tsbuildinfo` (outside `src/` so
  `gulp.src('src/**')` never copies it into `out/`, auto-cleaned with `.build/`
  between loops, keeping all 9,305 `out/` files 100% byte-exact with 0 extra
  files) and waiting on `close` to flush diagnostics.
- `step1`: eliminates synchronous pre-emit blocking and dead work in `compile-src`
  (start `spawnTsgo` immediately; run non-watch `MonacoGenerator` in a worker
  thread reusing a single `ts.LanguageService`; skip `util.loadSourcemaps()` and
  redundant full-tree `ts.parseJsonConfigFileContent()` / per-file
  `ts.getOutputFileNames()` under `transpileOnly && transpileWithEsbuild`).
  Preserves 100% SHA-256 byte-identical `out/` outputs.
- `draft_a+step1` / `draft_a_tsgo+step1`: combines either `monaco-typecheck`
  variant with `step1` for three-arm work-matched A/B timing (`draft_a` vs
  `draft_a+step1` vs `draft_a_tsgo+step1`).
- `step2` / `draft_a+step2`: optional isolated cell replacing dev `compile-src`
  single-file `gulp.src` → `esbuild.transform()` → `gulp.dest` with native
  multi-threaded `esbuild.build({ bundle: false, outdir, outbase })` plus
  concurrent non-TS asset copy.

Run `diagnostic=verify_opt` (clean mode, `opt != none`, non-timing) before formal
A/B timing to run back-to-back Stock vs Candidate builds, assert SHA-256 output
equivalence across all `out/` files (`*_opt_diff.json`), and (when `draft_a` is
included) run positive and negative type-error propagation checks for
`monaco-typecheck`.

### Timing and verification

- `clean` removes generated client, extension, media, TypeScript build info and Copilot
  outputs (including the shared `extensions/out` web compiler output and the generated
  Copilot TypeScript plugin) **before** timing. Installed
  dependencies, the OS file cache and package download caches are not cold.
- `incremental` first performs an untimed, verified clean compile **each loop**.
  It appends the same exported constant to `src/vs/base/common/strings.ts`, measures
  `npm run compile` retaining the seed outputs, then removes only the appended bytes
  and verifies Git status and the emitted change. This is a warm edit-and-reinvoke
  workload, not watch mode: upstream Gulp still cleans some targets itself.
- Only `npm run compile` is timed. npm is offline, Node/tsx persistent compile caches
  are disabled, and a Node preload records process starts and rejects TCP connections.
  This check covers Node sockets and build-log download markers, **not** arbitrary
  native network syscalls. Keep diagnostics identical across configurations.

`*_results.csv` retains HOBL's key/value metrics for the last successful loop.
Use `*_iterations.tsv` for per-loop status, exit code, timings (seconds), UTC start,
log prefix and errors. Each prefix has separate run/build logs, dependency and output
audits, and Node network logs. macOS also keeps raw `/usr/bin/time -p` output.
Incremental runs retain the seed separately. First-loop `*_files.json.gz` snapshots
map relative paths to `[size, mtimeMs, ctimeMs]` (directories: `null`), excluding `.git`
and not following symlinks. Verification and snapshot collection are outside the timer.
The dependency report compares tracked locks to npm's hidden installed-tree locks
and checks actual package versions. Missing platform packages, VS Code's postinstall
removal of optional `@parcel/watcher-*` prebuilds and the extraneous, versionless
keytar mock placeholder are recorded separately. Copilot's postinstall re-copies
platform SDK assets into its installed `@github/copilot` package; this is a prep
dependency, not a compiler cache. Do not delete that package between loops.

## Offline runner tests

From the HOBL root, run `python -B scenarios/windows/vscode/tests/test_vscode.py -v`
with Python 3.12+, Git, Node, zsh and (on Windows) PowerShell 7. On Windows without
zsh set `$env:VSCODE_TEST_SHELL='C:\Program Files\Git\bin\bash.exe'` for a shell
compatibility run; exercise zsh on the Mac DUT too. The tests use isolated fixtures
in the current directory, no DUT, package downloads or VS Code checkout.
