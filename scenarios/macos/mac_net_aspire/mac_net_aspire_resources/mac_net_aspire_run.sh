#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

LOG_DIR="/Users/Shared/hobl_data"
METRICS_FILE="$LOG_DIR/mac_net_aspire_results.csv"
LOG_FILE="$LOG_DIR/mac_net_aspire_run.log"

BINLOG_ENABLED=0
CPU_ACCOUNT=0
ILLINK_TRACE="$LOG_DIR/mac_net_aspire_illink.trace"
ILLINK_MODE=""
LOOP=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --binlog) BINLOG_ENABLED=1 ;;
        --cpu-account) CPU_ACCOUNT=1 ;;
        --illink-analyzers) ILLINK_MODE="${2:?Missing analyzer choice}"; shift ;;
        --loop) LOOP="${2:?Missing loop number}"; shift ;;
        *) echo " ERROR - Unexpected argument: $1"; exit 1 ;;
    esac
    shift
done
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd) || exit 1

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
    for value in "$real_val" "$user_val" "$sys_val"; do
        if ! printf '%s\n' "$value" | awk 'NR != 1 || !/^[0-9]+([.][0-9]+)?$/ { exit 1 }'; then
            log " ERROR - Invalid time measurement: $time_file"
            return 1
        fi
    done
    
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
    . "$HOME/.zprofile"
    check_status "Loading profile"
else
    echo " ERROR - ~/.zprofile not found"
    exit 1
fi

# Set BIN_DIR to aspire repo
BIN_DIR="/Users/Shared/hobl_bin/aspire"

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

# Verify build script exists
if [ ! -f "dotnet.sh" ]; then
    log " ERROR - dotnet.sh not found in $BIN_DIR"
    exit 1
fi
log "✓ dotnet.sh found"

if [ "$CPU_ACCOUNT" = 1 ]; then
    ILLINK_TRACE="$LOG_DIR/mac_net_aspire_illink_profile.trace"
    . "$SCRIPT_DIR/cpu_account.sh" || exit 1
fi
if [ -n "$ILLINK_MODE$LOOP" ] || [ "$CPU_ACCOUNT" = 1 ]; then
    . "$SCRIPT_DIR/illink_study.sh" || exit 1
    prepare_illink_row || exit 1
fi

# Increase Playwright browser download timeout (default is too short for slow CDN)
export PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT=300000
log "-- Set PLAYWRIGHT_DOWNLOAD_CONNECTION_TIMEOUT=300000 (5 minutes)"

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

if [ -n "$ILLINK_MODE" ]; then
    export CustomAfterDirectoryBuildTargets="$SCRIPT_DIR/illink_study.targets"
    if [ "$ILLINK_MODE" = new ]; then
        export NET_ASPIRE_ILLINK_DIR="$SCRIPT_DIR/illink_analyzer"
    fi
fi

# ============================================================================
# Build phase (timed)
# ============================================================================
set -- build Aspire.slnx --no-restore
if [ "$BINLOG_ENABLED" -eq 1 ]; then
    BINLOG_FILE="$LOG_DIR/mac_net_aspire_build_$(date +%Y%m%d_%H%M%S)_$$.binlog"
    if [ "$CPU_ACCOUNT" = 1 ]; then
        BINLOG_FILE="$LOG_DIR/mac_net_aspire_build_loop$LOOP.binlog"
        if [ -e "$BINLOG_FILE" ]; then
            log " ERROR - Refusing to overwrite $BINLOG_FILE"
            exit 1
        fi
    fi
    set -- "$@" "/bl:$BINLOG_FILE"
    log "-- Binary logging enabled (adds build overhead): $BINLOG_FILE"
fi

log "-- Build command: ./dotnet.sh $*"
log "-- net_aspire build started"

# Redirect output to a per-phase log so it is preserved in the results share.
# Without redirection, stdout goes only to the RPC buffer and is lost on timeout.
BUILD_LOG="$LOG_DIR/mac_net_aspire_build.log"
log "-- Build output: $BUILD_LOG"
if [ "$CPU_ACCOUNT" = 1 ]; then
    trap 'cleanup_cpu_account' EXIT
    trap 'exit 1' HUP INT TERM
    start_cpu_account || exit 1
fi
/usr/bin/time -p -o "$LOG_DIR/mac_net_aspire_build_time.log" ./dotnet.sh "$@" > "$BUILD_LOG" 2>&1
BUILD_EXIT=$?
if [ "$CPU_ACCOUNT" = 1 ]; then
    stop_cpu_account || exit 1
    trap - EXIT HUP INT TERM
    if [ "$BINLOG_ENABLED" = 1 ] && [ ! -s "$BINLOG_FILE" ]; then
        log " ERROR - Missing or empty binlog: $BINLOG_FILE"
        exit 1
    fi
fi
[ "$BUILD_EXIT" -eq 0 ]
check_status "Building .NET Aspire"

if [ -n "$ILLINK_MODE" ]; then
    verify_illink_build || exit 1
fi

# Parse build phase timing
parse_time_output "$LOG_DIR/mac_net_aspire_build_time.log" "build" || exit 1

log "-- net_aspire build ended"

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
check_status "Writing build metrics"

if [ -n "$ILLINK_MODE" ]; then
    printf '%s,%s,%s,%s\n' "$LOOP" "$ILLINK_MODE" "$build_real" "$SERVER_HASH" >> "$ILLINK_TRACE" || exit 1
fi

log "✓ Metrics saved to: $METRICS_FILE"

exit 0
