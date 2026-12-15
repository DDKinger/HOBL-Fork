#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

# Run by mac_net_aspire.py tearDown after every run, before the clean: puts back state that mac_net_aspire_run.sh keeps on
# the DUT between the loops of a run. Always exits 0; what it cannot put back stays recorded for the next run.

LOG_DIR="/Users/Shared/hobl_data"
LOG_FILE="$LOG_DIR/mac_net_aspire_teardown.log"
BIN_DIR="/Users/Shared/hobl_bin/aspire_v17"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

mkdir -p "$LOG_DIR"

log() {
    echo "$1"
    echo "$1" >> "$LOG_FILE"
}

echo "-- mac_net_aspire_teardown.sh started $(date)" > "$LOG_FILE"

# Called by illink_restore before it changes analyzer files: compiler servers keep analyzer assemblies loaded. Shard servers
# of --vbcs-shards runs are not reached by build-server shutdown, and the pkill below may not see them (SDK 11 starts the
# compiler server through its apphost, without VBCSCompiler.dll on the command line); the first loop of the next run uses
# a new pipe-name tag, so they get no more compilations.
illink_restart_build_servers() {
    log "-- Shutting down MSBuild nodes and compiler servers"
    if [ -f "$BIN_DIR/dotnet.sh" ]; then
        (cd "$BIN_DIR" && ./dotnet.sh build-server shutdown) >> "$LOG_FILE" 2>&1
    fi
    if pgrep -f 'VBCSCompiler.dll' > /dev/null 2>&1; then
        log "   Stopping $(pgrep -f 'VBCSCompiler.dll' | wc -l | tr -d ' ') remaining VBCSCompiler process(es)"
        pkill -f 'VBCSCompiler.dll'
        sleep 1
    fi
}

# Safety net: restore the ILLink analyzer files that a mac_net_aspire_run.sh --illink-analyzers new run replaced in the
# NuGet global packages folder (hash-checked; the package's .nupkg is the fallback source). No-op without a state file.
if [ -f "$SCRIPT_DIR/illink_analyzers.sh" ]; then
    . "$SCRIPT_DIR/illink_analyzers.sh"
    illink_init "/Users/Shared/hobl_bin" "$SCRIPT_DIR" "$BIN_DIR"
    if ! illink_restore; then
        log " ERROR - Could not restore the original ILLink analyzer files recorded in $ILLINK_STATE_FILE; the next run tries again"
    fi
else
    log " ERROR - $SCRIPT_DIR/illink_analyzers.sh not found"
fi

log "-- mac_net_aspire teardown completed"
exit 0
