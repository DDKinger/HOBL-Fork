#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

CPU_ACCOUNT_PID=""

cleanup_cpu_account() {
    if [ -n "$CPU_ACCOUNT_PID" ]; then
        kill "$CPU_ACCOUNT_PID" 2>/dev/null || :
        wait "$CPU_ACCOUNT_PID" 2>/dev/null || :
        CPU_ACCOUNT_PID=""
    fi
}

start_cpu_account() {
    local dll dotnet_local waited
    dll="$SCRIPT_DIR/cpu_account/cpu-account.dll"
    dotnet_local="$BIN_DIR/.dotnet/dotnet"
    CPU_PREFIX="$LOG_DIR/cpu_account/loop$LOOP"
    if [ ! -x "$dotnet_local" ] || [ "$(illink_hash "$dll")" != 407694854e1c749b1e37a372d751706ba3582ecaf1b2f67a8c3eef5f8fc7e7a2 ]; then
        log " ERROR - Missing repository runtime or unexpected CPU sampler"
        return 1
    fi
    mkdir -p "$LOG_DIR/cpu_account" || return 1
    if [ -e "$CPU_PREFIX.ready" ] || [ -e "$CPU_PREFIX.stop" ] || [ -e "$CPU_PREFIX.json" ]; then
        log " ERROR - Existing CPU sample or control file at $CPU_PREFIX"
        return 1
    fi
    "$dotnet_local" "$dll" run "$CPU_PREFIX" --stop-file "$CPU_PREFIX.stop" --ready-file "$CPU_PREFIX.ready" \
        --parent-pid "$$" --loop "$LOOP" </dev/null > "$CPU_PREFIX.log" 2>&1 &
    CPU_ACCOUNT_PID=$!
    waited=0
    while [ ! -f "$CPU_PREFIX.ready" ] && [ "$waited" -lt 600 ] && kill -0 "$CPU_ACCOUNT_PID" 2>/dev/null; do
        sleep 0.1
        waited=$((waited + 1))
    done
    if [ ! -f "$CPU_PREFIX.ready" ] || ! kill -0 "$CPU_ACCOUNT_PID" 2>/dev/null; then
        log " ERROR - CPU sampler did not start; see $CPU_PREFIX.log"
        return 1
    fi
}

stop_cpu_account() {
    local waited rc
    : > "$CPU_PREFIX.stop" || return 1
    waited=0
    while kill -0 "$CPU_ACCOUNT_PID" 2>/dev/null && [ "$waited" -lt 1200 ]; do
        sleep 0.1
        waited=$((waited + 1))
    done
    if [ "$waited" -ge 1200 ]; then
        log " ERROR - CPU sampler timed out: $CPU_PREFIX"
        return 1
    fi
    rc=0
    wait "$CPU_ACCOUNT_PID" || rc=$?
    CPU_ACCOUNT_PID=""
    rm -f "$CPU_PREFIX.ready" "$CPU_PREFIX.stop" || return 1
    if [ "$rc" -ne 0 ] || [ ! -s "$CPU_PREFIX.json" ] ||
       ! grep -Eq "^[[:space:]]*\"loop\": $LOOP," "$CPU_PREFIX.json" ||
       ! grep -q '"stop_reason": "stop file"' "$CPU_PREFIX.json"; then
        log " ERROR - Incomplete CPU sample; see $CPU_PREFIX.log"
        return 1
    fi
    log "-- CPU sample: $CPU_PREFIX.json"
    log "$(head -n 1 "$CPU_PREFIX.log")"
}
