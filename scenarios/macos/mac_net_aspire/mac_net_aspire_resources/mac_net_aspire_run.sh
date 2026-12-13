#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

LOG_DIR="/Users/Shared/hobl_data"
METRICS_FILE="$LOG_DIR/mac_net_aspire_results.csv"
LOG_FILE="$LOG_DIR/mac_net_aspire_run.log"

BINLOG_ENABLED=0
MAX_CPU_COUNT=0
BUILD_ENV=""
SHUTDOWN_BUILD_SERVERS=0
VBCS_SHARDS=0
CPU_BENCH=0
ROSLYN_LOG=0
SRVOPS_BENCH=0
CPU_ACCOUNT_LOOP=0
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
    VBCS_TAG_FILE="/Users/Shared/hobl_bin/mac_net_aspire_vbcs_tag"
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
if [ "$SHUTDOWN_BUILD_SERVERS" -eq 1 ]; then
    # MSBuild nodes and VBCSCompiler outlive a build; restart them so they start with this run's environment.
    log "-- Shutting down MSBuild nodes and compiler servers"
    ./dotnet.sh build-server shutdown >> "$LOG_FILE" 2>&1
    # build-server shutdown only reaches the compiler server on the default pipe name; stop servers left by
    # --vbcs-shards runs, which use their own pipe names.
    if pgrep -f 'VBCSCompiler.dll' > /dev/null 2>&1; then
        log "   Stopping $(pgrep -f 'VBCSCompiler.dll' | wc -l | tr -d ' ') remaining VBCSCompiler process(es)"
        pkill -f 'VBCSCompiler.dll'
        sleep 1
    fi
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
