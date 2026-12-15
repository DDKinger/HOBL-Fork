#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

LOG_DIR="/Users/Shared/hobl_data"
METRICS_FILE="$LOG_DIR/mac_net_aspire_results.csv"
LOG_FILE="$LOG_DIR/mac_net_aspire_run.log"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VBCS_TAG_FILE="/Users/Shared/hobl_bin/mac_net_aspire_vbcs_tag"

BINLOG_ENABLED=0
MAX_CPU_COUNT=0
BUILD_ENV=""
SHUTDOWN_BUILD_SERVERS=0
VBCS_SHARDS=0
CPU_BENCH=0
ROSLYN_LOG=0
SRVOPS_BENCH=0
CPU_ACCOUNT_LOOP=0
ILLINK_ANALYZERS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --binlog) BINLOG_ENABLED=1 ;;
        --max-cpu-count) MAX_CPU_COUNT="$2"; shift ;;
        --build-env) BUILD_ENV="$2"; shift ;;
        --shutdown-build-servers) SHUTDOWN_BUILD_SERVERS=1 ;;
        --vbcs-shards) VBCS_SHARDS="$2"; shift ;;
        --cpu-bench) CPU_BENCH=1 ;;
        --roslyn-log) ROSLYN_LOG=1 ;;
        --srvops-bench) SRVOPS_BENCH=1 ;;
        --cpu-account-loop) CPU_ACCOUNT_LOOP="$2"; shift ;;
        # ILLink Roslyn analyzers (trim, AOT, single file): off = not run, new = swapped for a build with the upstream fixes.
        --illink-analyzers) ILLINK_ANALYZERS="$2"; shift ;;
    esac
    shift
done

# Create log directory if it doesn't exist
if [ ! -d "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR"
fi

log() {
    echo "$1"
    echo "$1" >> "$LOG_FILE"
}

# Helper function for error checking
check_status() {
    if [ $? -ne 0 ]; then
        log " ERROR - $1 failed"
        exit 1
    fi
    log "✓ $1 successful"
}

# Helper function to verify command exists
check_command() {
    if command -v "$1" >/dev/null 2>&1; then
        log "✓ $1 is available"
        return 0
    else
        log " ERROR - $1 is not available"
        return 1
    fi
}

# Helper function to parse time output and calculate cputime
# Args: $1 = time log file, $2 = phase name prefix (e.g., "build" or "test")
# Sets: <prefix>_real, <prefix>_user, <prefix>_sys, <prefix>_cputime
#
# Time metrics explained:
#   Real - Wall clock time from start to finish of the call. This is all elapsed time
#          including time slices used by other processes and time the process spends
#          blocked (for example if it is waiting for I/O to complete).
#
#   User - The amount of CPU time spent in user-mode code (outside the kernel) within
#          the process. This is only actual CPU time used in executing the process.
#          Other processes and time the process spends blocked do not count towards
#          this figure.
#
#   Sys  - The amount of CPU time spent in the kernel within the process. This means
#          executing CPU time spent in system calls within the kernel, as opposed to
#          library code, which is still running in user-space. Like 'user', this is
#          only CPU time used by the process.
#
#   User+Sys (cputime) - How much actual CPU time your process used. Note that this is
#          across all CPUs, so if the process has multiple threads on a multi-processor
#          system, it could potentially exceed the wall clock time reported by 'Real'.
#          These figures include the 'User' and 'Sys' time of all child processes when
#          they could have been collected (e.g., by wait(2) or waitpid(2)).
#
parse_time_output() {
    local time_file="$1"
    local prefix="$2"
    
    if [ ! -f "$time_file" ]; then
        log " ERROR - Time log file not found: $time_file"
        return 1
    fi
    
    # Parse the -p format output (real, user, sys on separate lines)
    local real_val=$(grep "^real" "$time_file" | awk '{print $2}')
    local user_val=$(grep "^user" "$time_file" | awk '{print $2}')
    local sys_val=$(grep "^sys" "$time_file" | awk '{print $2}')
    
    # Calculate cputime = user + sys
    local cputime=$(echo "$user_val + $sys_val" | bc)
    
    # Export values using eval for dynamic variable names
    eval "${prefix}_real=$real_val"
    eval "${prefix}_user=$user_val"
    eval "${prefix}_sys=$sys_val"
    eval "${prefix}_cputime=$cputime"
    
    log "✓ Parsed $prefix phase: real=${real_val}s, user=${user_val}s, sys=${sys_val}s, cputime=${cputime}s"
}

# Stops the MSBuild nodes and compiler servers (run from the Aspire directory).
shutdown_build_servers() {
    log "-- Shutting down MSBuild nodes and compiler servers"
    ./dotnet.sh build-server shutdown >> "$LOG_FILE" 2>&1
    # build-server shutdown only reaches the compiler server on the default pipe name; stop servers left by
    # --vbcs-shards runs, which use their own pipe names.
    if pgrep -f 'VBCSCompiler.dll' > /dev/null 2>&1; then
        log "   Stopping $(pgrep -f 'VBCSCompiler.dll' | wc -l | tr -d ' ') remaining VBCSCompiler process(es)"
        pkill -f 'VBCSCompiler.dll'
        sleep 1
    fi
}

# Called by the illink_analyzers.sh functions whenever they change analyzer files: compiler servers keep analyzer
# assemblies loaded. With --vbcs-shards, the compilations that follow go to new shard servers under a new pipe-name tag:
# build-server shutdown does not reach shard servers, and the pkill above may not see them (SDK 11 starts the compiler
# server through its apphost Roslyn/bincore/VBCSCompiler, whose command line has no VBCSCompiler.dll).
illink_restart_build_servers() {
    local old_tag="" new_tag=""
    shutdown_build_servers
    if [ "$VBCS_SHARDS" -gt 1 ]; then
        old_tag=$(cat "$VBCS_TAG_FILE" 2> /dev/null)
        new_tag=$(date +%s)
        while [ "$new_tag" = "$old_tag" ]; do
            sleep 1
            new_tag=$(date +%s)
        done
        echo "$new_tag" > "$VBCS_TAG_FILE"
        export NET_ASPIRE_VBCS_TAG="$new_tag-"
        log "   Compiler server shards: new pipe names net-aspire-vbcs-${NET_ASPIRE_VBCS_TAG}N"
    fi
}

echo "-- mac_net_aspire_run.sh started $(date)" > "$LOG_FILE"
log "-- net_aspire run started"

# Source profile
if [ -f ~/.zprofile ]; then
    source ~/.zprofile
    check_status "Loading profile"
else
    echo " ERROR - ~/.zprofile not found"
    exit 1
fi

# Set BIN_DIR to aspire repo
BIN_DIR="/Users/Shared/hobl_bin/aspire_v17"

log "-- Changing directory to: $BIN_DIR"

# Change to aspire directory
if [ ! -d "$BIN_DIR" ]; then
    log " ERROR - Aspire directory not found: $BIN_DIR"
    log "Please run mac_net_aspire_prep.sh first"
    exit 1
fi
log "✓ Aspire directory exists"

cd $BIN_DIR || {
    log " ERROR - Failed to change to $BIN_DIR"
    exit 1
}
log "✓ Current directory: $(pwd)"

# Verify the repo's dotnet wrapper exists. It runs the repo-local SDK pinned by
# global.json, so clean/restore/build match the Windows `dotnet ... Aspire.slnx` steps.
if [ ! -f "dotnet.sh" ]; then
    log " ERROR - dotnet.sh not found in $BIN_DIR"
    exit 1
fi
log "✓ dotnet.sh found"

# ILLink analyzers (--illink-analyzers, experiment; functions shared with mac_net_aspire_teardown.sh). Every run without
# --illink-analyzers new puts back the original files that an earlier run replaced (no-op when none were recorded).
case "$ILLINK_ANALYZERS" in
    ""|off|new) ;;
    *)
        log " ERROR - --illink-analyzers must be off or new, got: $ILLINK_ANALYZERS"
        exit 1
        ;;
esac
if [ ! -f "$SCRIPT_DIR/illink_analyzers.sh" ]; then
    log " ERROR - $SCRIPT_DIR/illink_analyzers.sh not found"
    exit 1
fi
. "$SCRIPT_DIR/illink_analyzers.sh"
illink_init "/Users/Shared/hobl_bin" "$SCRIPT_DIR" "$BIN_DIR"
if [ "$ILLINK_ANALYZERS" != "new" ] && ! illink_restore; then
    log " ERROR - Could not restore the original ILLink analyzer files recorded in $ILLINK_STATE_FILE"
    exit 1
fi

# ============================================================================
# Optional: CPU benchmark instead of clean/restore/build (experiment)
# ============================================================================
if [ "$CPU_BENCH" -eq 1 ]; then
    # Same IL and .NET runtime as on Windows; the roslyn kernel compiles in memory with the repo SDK's Roslyn.
    BENCH_DLL="$(cd "$(dirname "$0")" && pwd)/cpu_bench/CpuBench.dll"
    DOTNET_LOCAL="$BIN_DIR/.dotnet/dotnet"
    if [ ! -f "$BENCH_DLL" ] || [ ! -x "$DOTNET_LOCAL" ]; then
        log " ERROR - CPU benchmark or repo-local dotnet not found: $BENCH_DLL $DOTNET_LOCAL"
        exit 1
    fi
    ROSLYN_DIR="$BIN_DIR/.dotnet/sdk/$("$DOTNET_LOCAL" --version)/Roslyn/bincore"
    log "-- CPU benchmark: $DOTNET_LOCAL $BENCH_DLL --roslyn $ROSLYN_DIR"
    BENCH_LOG="$LOG_DIR/mac_net_aspire_cpubench.log"
    "$DOTNET_LOCAL" "$BENCH_DLL" --roslyn "$ROSLYN_DIR" --csv "$METRICS_FILE" > "$BENCH_LOG" 2>&1
    BENCH_EXIT=$?
    while IFS= read -r line; do log "$line"; done < "$BENCH_LOG"
    if [ "$BENCH_EXIT" -ne 0 ]; then
        log " ERROR - CPU benchmark failed with exit code $BENCH_EXIT"
        exit 1
    fi
    exit 0
fi

# Increase Playwright browser download timeout (default is too short for slow CDN)
export PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT=300000
log "-- Set PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT=300000 (5 minutes)"

# ============================================================================
# Optional: build environment and build server restart (experiment)
# ============================================================================
if [ -n "$BUILD_ENV" ]; then
    OLD_IFS="$IFS"; IFS=','
    for pair in $BUILD_ENV; do
        export "$pair"
        log "-- Build environment: $pair"
    done
    IFS="$OLD_IFS"
fi
if [ "$VBCS_SHARDS" -gt 1 ]; then
    SHARD_TARGETS="$(cd "$(dirname "$0")" && pwd)/vbcs_shards.targets"
    if [ ! -f "$SHARD_TARGETS" ]; then
        log " ERROR - Compiler server shard targets not found: $SHARD_TARGETS"
        exit 1
    fi
    # vbcs_shards.targets sets SharedCompilationId (the compiler server pipe name) from a stable hash of the
    # project name, so compilations are spread over this many VBCSCompiler processes.
    export CustomAfterMicrosoftCommonTargets="$SHARD_TARGETS"
    export NET_ASPIRE_VBCS_SHARDS="$VBCS_SHARDS"
    # build-server shutdown cannot reach shard servers and process listing does not see them under the HOBL agent,
    # so the first loop of a run picks a new pipe-name tag: each run starts its own shard servers with this run's
    # environment, like the default server after build-server shutdown. Later loops reuse the tag.
    if [ "$SHUTDOWN_BUILD_SERVERS" -eq 1 ] || [ ! -f "$VBCS_TAG_FILE" ]; then
        date +%s > "$VBCS_TAG_FILE"
    fi
    export NET_ASPIRE_VBCS_TAG="$(cat "$VBCS_TAG_FILE")-"
    log "-- Compiler server shards: $VBCS_SHARDS, pipe names net-aspire-vbcs-${NET_ASPIRE_VBCS_TAG}N (CustomAfterMicrosoftCommonTargets=$SHARD_TARGETS)"
fi
if [ "$ROSLYN_LOG" -eq 1 ]; then
    # Roslyn's compiler-server client (Csc task) and the servers write timestamped per-request logs (server.<pid>.log) into
    # the existing directory named by RoslynCommandLineLogFile; the servers read it only at startup (restarted on loop 1).
    # HOBL's upload can read files that the servers still hold open on macOS, so the logs go straight to hobl_data.
    ROSLYN_LOG_DIR="$LOG_DIR/roslynlog"
    mkdir -p "$ROSLYN_LOG_DIR"
    export RoslynCommandLineLogFile="$ROSLYN_LOG_DIR"
    log "-- Roslyn compiler-server logging: RoslynCommandLineLogFile=$ROSLYN_LOG_DIR"
fi
if [ "$ILLINK_ANALYZERS" = "off" ]; then
    if [ ! -f "$ILLINK_OFF_TARGETS" ]; then
        log " ERROR - Targets file not found: $ILLINK_OFF_TARGETS"
        exit 1
    fi
    # illink_analyzers_off.targets removes the ILLink analyzers (trim, AOT, single file) from the Analyzer items of every
    # project; restore is unchanged. Imported after Directory.Build.targets in clean, restore, build and the evidence probe.
    # Nothing else in this scenario sets CustomAfterDirectoryBuildTargets; a value from --build-env is kept (MSBuild imports
    # each file of a semicolon-separated list).
    export CustomAfterDirectoryBuildTargets="${CustomAfterDirectoryBuildTargets:+$CustomAfterDirectoryBuildTargets;}$ILLINK_OFF_TARGETS"
    log "-- ILLink analyzers not run (illink_analyzers_off.targets)"
    log "-- CustomAfterDirectoryBuildTargets=$CustomAfterDirectoryBuildTargets"
fi
if [ "$SHUTDOWN_BUILD_SERVERS" -eq 1 ]; then
    # MSBuild nodes and VBCSCompiler outlive a build; restart them so they start with this run's environment.
    shutdown_build_servers
fi

# ============================================================================
# Clean phase (not timed)
# ============================================================================
log "-- net_aspire clean started"
./dotnet.sh clean Aspire.slnx
check_status "Cleaning .NET Aspire"
log "-- net_aspire clean ended"

# ============================================================================
# Restore phase (not timed)
# ============================================================================
log "-- net_aspire restore started"
./dotnet.sh restore Aspire.slnx
check_status "Restoring .NET Aspire"
log "-- net_aspire restore ended"

# ============================================================================
# Optional: ILLink analyzers after the restore (experiment)
# ============================================================================
if [ -n "$ILLINK_ANALYZERS" ]; then
    ILLINK_NEW_HASH=$(illink_sha256 "$ILLINK_NEW_DIR/ILLink.RoslynAnalyzer.dll")
    if [ "$ILLINK_ANALYZERS" = "new" ]; then
        # The packages that this restore resolved, from the packageFolders and library paths of its assets files.
        if ! illink_find_package_dirs "$BIN_DIR/artifacts/obj"; then
            log " ERROR - Could not read the Microsoft.NET.ILLink.Tasks packages of the build"
            exit 1
        fi
        if [ -z "$ILLINK_PACKAGE_DIRS" ]; then
            log " ERROR - No Microsoft.NET.ILLink.Tasks package in the $ILLINK_ASSETS_COUNT project.assets.json file(s) under $BIN_DIR/artifacts/obj"
            exit 1
        fi
        illink_apply "$ILLINK_PACKAGE_DIRS" || exit 1
        illink_versions "$ILLINK_NEW_DIR/ILLink.RoslynAnalyzer.dll"
        log "-- ILLink analyzers new: ILLink.RoslynAnalyzer.dll and ILLink.CodeFixProvider.dll of the $(printf '%s\n' "$ILLINK_PACKAGE_DIRS" | grep -c .) Microsoft.NET.ILLink.Tasks package(s) in $ILLINK_ASSETS_COUNT assets files are $ILLINK_PRODUCT_VERSION (ILLink.RoslynAnalyzer.dll sha256=$ILLINK_NEW_HASH): $(printf '%s\n' "$ILLINK_PACKAGE_DIRS" | awk 'length($0) { printf "%s%s", sep, $0; sep = "; " }')"
    fi
    # Evidence after the restore, with the build's environment: is an ILLink analyzer an Analyzer item, which file.
    illink_evidence "$ILLINK_PROBE_PROJECT" || exit 1
    if [ "$ILLINK_ANALYZERS" = "off" ] && [ -n "$ILLINK_EVIDENCE" ]; then
        log " ERROR - illink_analyzers=off: $ILLINK_PROBE_PROJECT still has the ILLink analyzer"
        exit 1
    fi
    if [ "$ILLINK_ANALYZERS" = "new" ]; then
        ILLINK_NOT_NEW=$(printf '%s' "$ILLINK_EVIDENCE" | ILLINK_KEY="$ILLINK_NEW_HASH" awk -F '\t' \
            '$2 != ENVIRON["ILLINK_KEY"] { printf "%s%s %s %s", sep, $1, $3, $2; sep = "; " }')
        if [ -z "$ILLINK_EVIDENCE" ] || [ -n "$ILLINK_NOT_NEW" ]; then
            log " ERROR - illink_analyzers=new: $ILLINK_PROBE_PROJECT does not use the new ILLink analyzer (sha256=$ILLINK_NEW_HASH) everywhere: $ILLINK_NOT_NEW"
            exit 1
        fi
    fi
fi

# ============================================================================
# Build phase (timed)
# ============================================================================
set -- build Aspire.slnx --no-restore
if [ "$MAX_CPU_COUNT" -gt 0 ]; then
    set -- "$@" "-maxcpucount:$MAX_CPU_COUNT"
    log "-- MSBuild worker nodes limited to $MAX_CPU_COUNT"
fi
if [ "$BINLOG_ENABLED" -eq 1 ]; then
    BINLOG_FILE="$LOG_DIR/mac_net_aspire_build_$(date +%Y%m%d_%H%M%S)_$$.binlog"
    set -- "$@" "/bl:$BINLOG_FILE"
    log "-- Binary logging enabled (adds build overhead): $BINLOG_FILE"
fi

log "-- Build command: ./dotnet.sh $*"
CPU_ACCOUNT_PID=""
if [ "$CPU_ACCOUNT_LOOP" -gt 0 ]; then
    # CPU time of the whole machine during the timed build, by process role: cpu_account/cpu-account.dll (same IL as on
    # Windows) takes every process's CPU time (ps) at the start, once per second and at the end (MSBuild nodes and compiler
    # servers reused from earlier loops count from the start), and the system-wide busy time from host_statistics, which
    # also covers processes that start and exit between two polls. Writes $LOG_DIR/cpu_account/loop<N>.*.
    CPU_ACCOUNT_DLL="$(cd "$(dirname "$0")" && pwd)/cpu_account/cpu-account.dll"
    DOTNET_LOCAL="$BIN_DIR/.dotnet/dotnet"
    CPU_ACCOUNT_PREFIX="$LOG_DIR/cpu_account/loop$CPU_ACCOUNT_LOOP"
    CPU_ACCOUNT_STOP="/Users/Shared/hobl_bin/mac_net_aspire_cpu_account.stop"
    CPU_ACCOUNT_READY="/Users/Shared/hobl_bin/mac_net_aspire_cpu_account.ready"
    if [ ! -f "$CPU_ACCOUNT_DLL" ] || [ ! -x "$DOTNET_LOCAL" ]; then
        log " ERROR - CPU accounting needs $CPU_ACCOUNT_DLL and $DOTNET_LOCAL"
        exit 1
    fi
    mkdir -p "$LOG_DIR/cpu_account"
    rm -f "$CPU_ACCOUNT_STOP" "$CPU_ACCOUNT_READY"
    "$DOTNET_LOCAL" "$CPU_ACCOUNT_DLL" run "$CPU_ACCOUNT_PREFIX" --stop-file "$CPU_ACCOUNT_STOP" --ready-file "$CPU_ACCOUNT_READY" \
        --parent-pid $$ --loop "$CPU_ACCOUNT_LOOP" < /dev/null > "$CPU_ACCOUNT_PREFIX.log" 2>&1 &
    CPU_ACCOUNT_PID=$!
    WAITED=0
    while [ ! -f "$CPU_ACCOUNT_READY" ] && [ "$WAITED" -lt 600 ] && kill -0 "$CPU_ACCOUNT_PID" 2>/dev/null; do
        sleep 0.1
        WAITED=$((WAITED + 1))
    done
    if [ ! -f "$CPU_ACCOUNT_READY" ]; then
        log " ERROR - CPU accounting did not start:"
        while IFS= read -r line; do log "   $line"; done < "$CPU_ACCOUNT_PREFIX.log"
        kill "$CPU_ACCOUNT_PID" 2>/dev/null
        exit 1
    fi
    log "-- cpu_account: loop $CPU_ACCOUNT_LOOP, CPU time by process role during the build (pid $CPU_ACCOUNT_PID)"
fi
log "-- net_aspire build started"
BUILD_START_UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# Redirect output to a per-phase log so it is preserved in the results share.
# Without redirection, stdout goes only to the RPC buffer and is lost on timeout.
BUILD_LOG="$LOG_DIR/mac_net_aspire_build.log"
log "-- Build output: $BUILD_LOG"
/usr/bin/time -p -o "$LOG_DIR/mac_net_aspire_build_time.log" ./dotnet.sh "$@" > "$BUILD_LOG" 2>&1
BUILD_EXIT=$?
if [ -n "$CPU_ACCOUNT_PID" ]; then
    # The tool takes its last snapshot and exits within about 0.1 s of the stop file; give up after 120 s.
    touch "$CPU_ACCOUNT_STOP"
    WAITED=0
    while kill -0 "$CPU_ACCOUNT_PID" 2>/dev/null && [ "$WAITED" -lt 1200 ]; do
        sleep 0.1
        WAITED=$((WAITED + 1))
    done
    if [ "$WAITED" -ge 1200 ]; then
        kill "$CPU_ACCOUNT_PID" 2>/dev/null
    fi
    rm -f "$CPU_ACCOUNT_STOP" "$CPU_ACCOUNT_READY"
    log "-- cpu_account: loop $CPU_ACCOUNT_LOOP results in $CPU_ACCOUNT_PREFIX.json, .csv, _processes.csv, _samples.csv"
    while IFS= read -r line; do log "   $line"; done < "$CPU_ACCOUNT_PREFIX.log"
fi
[ "$BUILD_EXIT" -eq 0 ]
check_status "Building .NET Aspire"
if [ -n "$CPU_ACCOUNT_PID" ] && [ ! -f "$CPU_ACCOUNT_PREFIX.json" ]; then
    log " ERROR - CPU accounting wrote no results"
    exit 1
fi
if [ "$ILLINK_ANALYZERS" = "off" ]; then
    # illink_analyzers_off.targets prints one line per project build (project and target framework) whose ILLink
    # analyzers it removed.
    ILLINK_REMOVED=$(grep -c 'HOBL illink_analyzers=off: ' "$BUILD_LOG")
    ILLINK_REMOVED_LATE=$(grep -c 'HOBL illink_analyzers=off: .*removed before CoreCompile' "$BUILD_LOG")
    log "-- ILLink analyzers off: removed in ${ILLINK_REMOVED:-0} project build(s) of this build (${ILLINK_REMOVED_LATE:-0} of them only before CoreCompile)"
    if [ "${ILLINK_REMOVED:-0}" -eq 0 ]; then
        log " ERROR - illink_analyzers=off: illink_analyzers_off.targets removed no ILLink analyzer in this build"
        exit 1
    fi
fi
if [ "$ILLINK_ANALYZERS" = "new" ]; then
    # The replaced files must still be in place, and no compilation may have failed to load them (CS8032, CS9057).
    illink_check_replaced
    ILLINK_LOAD_ERRORS=$(LC_ALL=C grep -E -c '(^|[^0-9A-Za-z])CS(8032|9057)([^0-9A-Za-z]|$).*ILLink' "$BUILD_LOG")
    log "-- ILLink analyzers new: $ILLINK_REPLACED file(s) replaced, $ILLINK_CHANGED changed during the build; CS8032/CS9057 for ILLink in the build log: ${ILLINK_LOAD_ERRORS:-0}"
    if [ "$ILLINK_REPLACED" -eq 0 ] || [ "$ILLINK_CHANGED" -gt 0 ] || [ "${ILLINK_LOAD_ERRORS:-0}" -gt 0 ]; then
        log " ERROR - illink_analyzers=new: the new ILLink analyzer was not in place or not loaded during the build"
        exit 1
    fi
fi

# Parse build phase timing
parse_time_output "$LOG_DIR/mac_net_aspire_build_time.log" "build"

log "-- net_aspire build ended"
log "-- VBCSCompiler processes after build: $(ps -axww -o command= 2>/dev/null | grep -c '[V]BCSCompiler')"

# ============================================================================
# Calculate scenario_runtime and save metrics
# ============================================================================
# Use real (wall clock) time for scenario_runtime as it represents actual elapsed time
scenario_runtime=$build_real

log ""
log "========================================"
log ".NET Aspire Metrics Summary"
log "========================================"
log "Build Phase: real=${build_real}s, user=${build_user}s, sys=${build_sys}s, cputime=${build_cputime}s"
log "scenario_runtime (total real time): ${scenario_runtime}s"
log "========================================"

# Write metrics CSV file (key,value format)
cat > "$METRICS_FILE" << EOF
scenario_runtime,$scenario_runtime
build_real,$build_real
build_user,$build_user
build_sys,$build_sys
build_cputime,$build_cputime
EOF

log "✓ Metrics saved to: $METRICS_FILE"

# ============================================================================
# Optional: replay of the build's compiler-server file-system operations (diagnostics)
# ============================================================================
if [ "$SRVOPS_BENCH" -eq 1 ]; then
    # srvops_bench/srvops-bench.dll (same IL as on Windows) takes the compilations of the build above from the Roslyn logs
    # (--since its start) and replays, per compilation, the file-system operations of the warm compiler server with the
    # same .NET calls in the same order; 1, 4 and 8 workers, 3 passes, also with one attribute query per reference.
    SRVOPS_DLL="$(cd "$(dirname "$0")" && pwd)/srvops_bench/srvops-bench.dll"
    DOTNET_LOCAL="$BIN_DIR/.dotnet/dotnet"
    SRVOPS_OUT="$LOG_DIR/srvops"
    if [ "$ROSLYN_LOG" -ne 1 ] || [ ! -f "$SRVOPS_DLL" ] || [ ! -x "$DOTNET_LOCAL" ]; then
        log " ERROR - srvops replay needs --roslyn-log, $SRVOPS_DLL and $DOTNET_LOCAL"
        exit 1
    fi
    log "-- srvops_bench: $DOTNET_LOCAL $SRVOPS_DLL replay $ROSLYN_LOG_DIR $SRVOPS_OUT --since $BUILD_START_UTC --all"
    SRVOPS_LOG="$LOG_DIR/mac_net_aspire_srvops.log"
    "$DOTNET_LOCAL" "$SRVOPS_DLL" replay "$ROSLYN_LOG_DIR" "$SRVOPS_OUT" --since "$BUILD_START_UTC" --all --metrics-csv "$METRICS_FILE" > "$SRVOPS_LOG" 2>&1
    SRVOPS_EXIT=$?
    while IFS= read -r line; do log "$line"; done < "$SRVOPS_LOG"
    if [ "$SRVOPS_EXIT" -ne 0 ] || [ ! -f "$SRVOPS_OUT/summary.md" ]; then
        log " ERROR - srvops replay failed with exit code $SRVOPS_EXIT"
        exit 1
    fi
    log "-- srvops_bench: replayed the build's compilations; results in $SRVOPS_OUT (summary.md, srvops-replay.json, ops.csv, requests.csv), srvops_* in $METRICS_FILE"
fi

exit 0
