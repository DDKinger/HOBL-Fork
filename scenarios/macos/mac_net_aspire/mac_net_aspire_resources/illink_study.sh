#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

illink_hash() {
    local digest
    digest=$(shasum -a 256 "$1") || return 1
    printf '%s\n' "${digest%% *}"
}

prepare_illink_row() {
    case "$ILLINK_MODE" in
        stock|new) ;;
        *) log " ERROR - Expected stock or new ILLink analyzers"; return 1 ;;
    esac
    case "$LOOP" in
        ''|0*|*[!0-9]*) log " ERROR - Invalid loop number"; return 1 ;;
    esac
    if [ -n "${CustomAfterDirectoryBuildTargets-}${NET_ASPIRE_ILLINK_DIR-}${SharedCompilationId-}${CustomAfterMicrosoftCommonTargets-}" ] ||
       [ -n "${CscToolPath-}${CscToolExe-}${RoslynCompilerType-}${RoslynCommandLineLogFile-}${ReportAnalyzer-}${UseSharedCompilation-}" ] ||
       [ -e "$BIN_DIR/../mac_net_aspire_illink_analyzer.txt" ]; then
        log " ERROR - Conflicting build override or pending legacy ILLink recovery"
        return 1
    fi
    if [ "$(git rev-parse HEAD)" != 23127cfd3d0233fb92c258e9cbbb441d6fa00364 ] || [ ! -f "$SCRIPT_DIR/illink_study.targets" ]; then
        log " ERROR - Unexpected Aspire revision or missing ILLink targets"
        return 1
    fi
    SERVER_HASH=$(illink_hash "$BIN_DIR/.dotnet/sdk/11.0.100/Roslyn/bincore/VBCSCompiler.dll") || return 1
    log "-- ILLink $ILLINK_MODE loop=$LOOP Aspire=23127cfd stock VBCSCompiler SHA256=$SERVER_HASH"
    if [ "$ILLINK_MODE" = new ]; then
        check_illink_file payload "$SCRIPT_DIR/illink_analyzer/ILLink.RoslynAnalyzer.dll" || return 1
        check_illink_file payload "$SCRIPT_DIR/illink_analyzer/ILLink.CodeFixProvider.dll" || return 1
    fi
    if [ "$LOOP" = 1 ]; then
        ./dotnet.sh build-server shutdown || return 1
        printf 'loop,illink_analyzers,build_real,compiler_sha256\n' > "$LOG_DIR/mac_net_aspire_illink.trace" || return 1
    fi
}

verify_illink_build() {
    local manifest tfm file
    manifest="$LOG_DIR/mac_net_aspire_illink_$LOOP.inputs"
    # Plan 22513 has 48 net10 and 39 net11 ILLink inputs, including Aspire.Npgsql on both.
    if ! awk -F '[|]' '
        /CS8032|CS8034|CS9057|AD0001/ { bad = 1 }
        /HOBL-ILLink[|]/ {
            if (NF != 6 || $2 != "11.0.100" || ($4 != "net10.0" && $4 != "net11.0")) bad = 1
            if ($5 > $6) { tmp = $5; $5 = $6; $6 = tmp }
            if ($5 !~ /\/ILLink[.]CodeFixProvider[.]dll$/ || $6 !~ /\/ILLink[.]RoslynAnalyzer[.]dll$/) bad = 1
            if ($3 == "Aspire.Npgsql") seen[$4] = 1
            pairs[$4 "|" $5] = pairs[$4 "|" $6] = 1
            count[$4]++
        }
        END {
            if (bad || !seen["net10.0"] || !seen["net11.0"] || count["net10.0"] != 48 || count["net11.0"] != 39) exit 1
            for (key in pairs) print key
        }
    ' "$BUILD_LOG" > "$manifest"; then
        log " ERROR - Missing, conflicting or incompatible ILLink compiler inputs"
        return 1
    fi
    while IFS='|' read -r tfm file; do
        check_illink_file "$tfm" "$file" || return 1
    done < "$manifest"
    log "-- Verified ILLink inputs: SDK=11.0.100 net10.0=48 net11.0=39"
}

check_illink_file() {
    local expected digest
    case "$ILLINK_MODE:$1:$2" in
        stock:net10.0:*/microsoft.net.illink.tasks/10.0.15/analyzers/dotnet/cs/ILLink.RoslynAnalyzer.dll) expected=43544da53a0966e3f5f78a5d8232f742f3bb7012fea4bdabb27d1fe7647eaa4c ;;
        stock:net10.0:*/microsoft.net.illink.tasks/10.0.15/analyzers/dotnet/cs/ILLink.CodeFixProvider.dll) expected=b8459f6687cbe0809cd2392ced125f0f03d7c8dd49be05bde4de34018216ebfc ;;
        stock:net11.0:*/microsoft.net.illink.tasks/11.0.0/analyzers/dotnet/cs/ILLink.RoslynAnalyzer.dll) expected=56ea642f3b0a675b26367b78d69424480f9205d201f9e05a34bedc19fb7f50e5 ;;
        stock:net11.0:*/microsoft.net.illink.tasks/11.0.0/analyzers/dotnet/cs/ILLink.CodeFixProvider.dll) expected=f31aa16d8f3a843f75d540241fe37904308842ef9d43c92026c3d9a26e52809f ;;
        new:*:"$SCRIPT_DIR/illink_analyzer/ILLink.RoslynAnalyzer.dll") expected=eeb28504b425aa435ecfb0b9486c487f9e8c38f7d7bfc730e06790797092da6e ;;
        new:*:"$SCRIPT_DIR/illink_analyzer/ILLink.CodeFixProvider.dll") expected=7fefe2006f60dd8df32cc5bc65f44d7b3c86fcf9bf31d428a3795ebe21b5d265 ;;
        *) log " ERROR - Unexpected ILLink input: $1 $2"; return 1 ;;
    esac
    digest=$(illink_hash "$2") || return 1
    if [ "$digest" != "$expected" ]; then
        log " ERROR - ILLink hash mismatch: $2"
        return 1
    fi
    log "-- Verified ILLink $1 $2 SHA256=$digest"
}
