#!/bin/zsh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

LOG_DIR=/Users/Shared/hobl_data
BIN_DIR=/Users/Shared/hobl_bin
HELPERS="$BIN_DIR/vscode_benchmark"
LOOP=${1:-1}
MODE=${2:-clean}
DIAG=${3:-none}
OPT=${4:-none}
case "$LOOP" in ''|*[!0-9]*|0) exit 1 ;; esac
case "$MODE" in clean|incremental) ;; *) exit 1 ;; esac
case "$DIAG" in none|cpu|outputs|verify_opt) ;; *) exit 1 ;; esac
case "$OPT" in none|draft_a|step1|draft_a+step1|draft_a_tsgo|draft_a_tsgo+step1|step2|draft_a+step2) ;; *) exit 1 ;; esac
PREFIX="$LOG_DIR/mac_vscode_${LOOP}_${MODE}_$$"
LOG_FILE="${PREFIX}_run.log"
BUILD_LOG="${PREFIX}_build.log"
TIME_LOG="${PREFIX}_time.log"
METRICS="$LOG_DIR/mac_vscode_results.csv"
ITERATIONS="$LOG_DIR/mac_vscode_iterations.tsv"
TIMESTAMP=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || exit 1
EDITED=0
OPT_APPLIED=0
DETAIL=""
REAL="" USER_S="" SYS_S="" CPU=""

log() {
    printf '%s\n' "$1"
    printf '%s\n' "$1" >> "$LOG_FILE" || exit 1
}

fail() {
    DETAIL=$1
    log "ERROR: $DETAIL"
    exit "${2:-1}"
}

benchmark() {
    local action=$1 extra=${2:-}
    if [ -n "$extra" ]; then
        "$NODE" "$HELPERS/benchmark.cjs" "$action" "$PREFIX" "$MODE" "$ARCH" "$NPM_VERSION" "$extra" >> "$LOG_FILE" 2>&1
    else
        "$NODE" "$HELPERS/benchmark.cjs" "$action" "$PREFIX" "$MODE" "$ARCH" "$NPM_VERSION" >> "$LOG_FILE" 2>&1
    fi
}

opt_patch() {
    "$NODE" "$HELPERS/opt_patches.cjs" "$@" >> "$LOG_FILE" 2>&1
}

finish() {
    local rc=$? result=fail
    trap - EXIT
    if [ "$EDITED" = 1 ] && ! benchmark restore; then
        DETAIL="$DETAIL; source restore failed"
        rc=1
    fi
    if [ "$OPT_APPLIED" = 1 ] && ! opt_patch restore; then
        DETAIL="$DETAIL; opt restore failed"
        rc=1
    fi
    if [ "$rc" = 0 ]; then result=pass; fi
    if [ ! -e "$ITERATIONS" ]; then
        printf 'loop\tmode\tstatus\texit_code\twall_s\tuser_s\tsys_s\tcputime_s\ttimestamp_utc\tlog_prefix\terror\topt\n' > "$ITERATIONS" || exit 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$LOOP" "$MODE" "$result" "$rc" "$REAL" "$USER_S" "$SYS_S" "$CPU" "$TIMESTAMP" "$PREFIX" "$DETAIL" "$OPT" >> "$ITERATIONS" || exit 1
    exit "$rc"
}
trap finish EXIT
trap 'fail "Interrupted"' HUP INT TERM

parse_time_output() {
    local parsed
    parsed=$(LC_ALL=C awk '
        NF != 2 || $1 !~ /^(real|user|sys)$/ || $2 !~ /^[0-9]+([.][0-9]+)?$/ || seen[$1]++ { bad=1 }
        { val[$1]=$2 }
        END {
            if (bad || NR != 3 || val["real"]+0 <= 0) exit 1
            printf "%s %s %s %.2f\n", val["real"], val["user"], val["sys"], val["user"]+val["sys"]
        }' "$TIME_LOG") || return 1
    read -r REAL USER_S SYS_S CPU <<< "$parsed" || return 1
    [ -n "$REAL" ] && [ -n "$USER_S" ] && [ -n "$SYS_S" ] && [ -n "$CPU" ]
}

log "loop=$LOOP mode=$MODE opt=$OPT timestamp=$TIMESTAMP"
if [ "$DIAG" = verify_opt ] && { [ "$OPT" = none ] || [ "$MODE" != clean ]; }; then
    fail "diagnostic=verify_opt requires clean mode and opt != none"
fi
if [ "$DIAG" = outputs ]; then
    export HOBL_OUTPUT_HASHES=1
fi
: > "$BUILD_LOG" || fail "Cannot create build log"
rm -f "$METRICS" || fail "Cannot clear previous metrics"
source "$HOME/.zprofile" || fail "Cannot load profile"
export PATH="/usr/local/bin:$PATH"
NODE=$(command -v node) || fail "Node not found"
NPM=$(command -v npm) || fail "npm not found"
NPM_VERSION=$("$NPM" --version) || fail "npm --version failed"
ARCH=$(uname -m) || fail "Cannot detect native architecture"
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then ARCH=arm64; fi
if [ "$ARCH" = x86_64 ]; then ARCH=x64; fi
log "node=$NODE npm=$NPM version=$NPM_VERSION native=$ARCH"
[ "$NODE" = /usr/local/bin/node ] && [ "$NPM" = /usr/local/bin/npm ] || fail "Expected the official Node.js package"
cd "$BIN_DIR/vscode" || fail "Missing VS Code checkout"
opt_patch restore || fail "Opt restore before prepare failed; see $LOG_FILE"
benchmark prepare || fail "Benchmark prepare failed; see $LOG_FILE"
export npm_config_offline=true npm_config_update_notifier=false NODE_DISABLE_COMPILE_CACHE=1 TSX_DISABLE_CACHE=1
unset NODE_OPTIONS
if [ "$DIAG" = verify_opt ]; then
    log "VERIFY_OPT: running stock reference compile before opt=$OPT"
    HOBL_NETWORK_LOG="${PREFIX}_stock_network.log" NODE_OPTIONS="--require=$HELPERS/offline.cjs" \
        "$NPM" run compile > "${PREFIX}_stock.log" 2>&1 || fail "Stock reference compile failed" "$?"
    benchmark verify stock || fail "Stock reference verification failed; see $LOG_FILE"
    opt_patch hash_out "${PREFIX}_stock_hashes.json" || fail "Stock output hashing failed"
    benchmark prepare || fail "Clean between stock and opt failed; see $LOG_FILE"
fi
if [ "$OPT" != none ]; then
    opt_patch apply "$OPT" "$PREFIX" || fail "Opt patch apply failed; see $LOG_FILE"
    OPT_APPLIED=1
fi
if [ "$MODE" = incremental ]; then
    HOBL_NETWORK_LOG="${PREFIX}_seed_network.log" NODE_OPTIONS="--require=$HELPERS/offline.cjs" \
        "$NPM" run compile > "${PREFIX}_seed.log" 2>&1 || fail "Untimed seed failed" "$?"
    benchmark edit || fail "Seed verification or edit failed"
    EDITED=1
fi

profile_cmd=()
if [ "$DIAG" = cpu ]; then
    log "DIAGNOSTIC ONLY: process-tree CPU sampling"
    profile_cmd=(/usr/bin/python3 "$BIN_DIR/mac_vscode_resources/sample.py" "${PREFIX}_cpu.csv")
fi
LC_ALL=C HOBL_NETWORK_LOG="${PREFIX}_build_network.log" NODE_OPTIONS="--require=$HELPERS/offline.cjs" \
    "${profile_cmd[@]}" /usr/bin/time -p -o "$TIME_LOG" "$NPM" run compile > "$BUILD_LOG" 2>&1
BUILD_RC=$?
parse_time_output || fail "Invalid /usr/bin/time output"
log "Build exit=$BUILD_RC real=$REAL user=$USER_S sys=$SYS_S cputime=$CPU"
if [ "$EDITED" = 1 ]; then
    benchmark restore || fail "Source restore failed"
    EDITED=0
fi
if [ "$OPT_APPLIED" = 1 ]; then
    opt_patch restore || fail "Opt restore failed"
    OPT_APPLIED=0
fi
[ "$BUILD_RC" = 0 ] || fail "npm run compile failed" "$BUILD_RC"
benchmark verify || fail "Build verification failed; see $LOG_FILE"
if [ "$DIAG" = verify_opt ]; then
    opt_patch hash_out "${PREFIX}_opt_hashes.json" || fail "Opt output hashing failed"
    opt_patch compare_hashes "${PREFIX}_stock_hashes.json" "${PREFIX}_opt_hashes.json" "${PREFIX}_opt_diff.json" "$OPT" \
        || fail "Opt output comparison failed; see $LOG_FILE"
    case "$OPT" in
        *draft_a*)
            opt_patch verify_monaco "$PREFIX" "$OPT" || fail "Draft A Monaco verification failed; see $LOG_FILE"
            ;;
    esac
elif [ "$DIAG" = cpu ] && [ "$LOOP" = 1 ]; then
    "$NODE" ./node_modules/.bin/tsc6 -p ./src/tsconfig.monaco.json --noEmit > "${PREFIX}_monaco.log" 2>&1
    log "Separate Monaco command exit=$?"
fi
printf 'scenario_runtime,%s\nbuild_real,%s\nbuild_user,%s\nbuild_sys,%s\nbuild_cputime,%s\n' \
    "$REAL" "$REAL" "$USER_S" "$SYS_S" "$CPU" > "$METRICS" || fail "Cannot write metrics"
exit 0
