#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

# mac_net_aspire illink_analyzers (same experiment as net_aspire:illink_analyzers on Windows): the ILLink Roslyn analyzers,
# i.e. the trim, AOT and single-file analyzers in ILLink.RoslynAnalyzer.dll (next to ILLink.CodeFixProvider.dll in
# analyzers/dotnet/cs of the Microsoft.NET.ILLink.Tasks package, which the SDK references implicitly in IsAotCompatible,
# IsTrimmable and PublishAot projects, one version per target framework: SDK 11.0.100 uses 11.0.0 for net11.0 and 10.0.15
# for net10.0).
#   off: illink_analyzers_off.targets (CustomAfterDirectoryBuildTargets) removes them from the Analyzer items of every
#        project, so no compilation loads or runs them; restore and everything else stay unchanged.
#   new: after the restore, both files of every Microsoft.NET.ILLink.Tasks package in the build's assets files are replaced
#        in the NuGet global packages folder by illink_analyzer/ (an official .NET 12 build containing dotnet/runtime#134732
#        and #134594, see illink_analyzer/PROVENANCE.txt; IL only, the same files as on Windows). Each original is backed
#        up and "<target><TAB><original sha256><TAB><backup>" is recorded in the state file before it is replaced, so the
#        next run without --illink-analyzers new and mac_net_aspire_teardown.sh restore it (hash-checked; the package's
#        .nupkg, which NuGet keeps in the package folder, is the fallback source).
# Compiler servers keep analyzer assemblies loaded, so the build servers are restarted whenever the files change.
#
# Sourced by mac_net_aspire_run.sh and mac_net_aspire_teardown.sh (run by zsh; also works in bash), which define log() and
# illink_restart_build_servers() and call illink_init. The functions report through log() and their return status and pass
# results in ILLINK_* variables, so callers never capture log output. Lists are newline-separated.

ILLINK_TAB="$(printf '\t')"
ILLINK_NL='
'
# Evidence project: IsAotCompatible via src/Components/Directory.Build.props, built for net10.0 and net11.0.
ILLINK_PROBE_PROJECT="src/Components/Aspire.Npgsql/Aspire.Npgsql.csproj"

# illink_init <hobl_bin> <resources folder> <Aspire checkout>
illink_init() {
    ILLINK_STATE_FILE="$1/mac_net_aspire_illink_analyzer.txt"
    ILLINK_BACKUP_DIR="$1/mac_net_aspire_illink_analyzer"
    # Prefix of scratch files (an analyzer extracted from a .nupkg, the probe's ResolvePackageAssets caches).
    ILLINK_TMP="$1/mac_net_aspire_illink_tmp"
    ILLINK_NEW_DIR="$2/illink_analyzer"
    ILLINK_OFF_TARGETS="$2/illink_analyzers_off.targets"
    ILLINK_ASPIRE_DIR="$3"
}

# Uppercase hex SHA256 of a file (as Get-FileHash and PROVENANCE.txt print it); fails if it cannot be read.
illink_sha256() {
    local _h=""
    [ -f "$1" ] || return 1
    if command -v shasum > /dev/null 2>&1; then
        _h=$(shasum -a 256 < "$1" 2> /dev/null) || return 1
    elif command -v sha256sum > /dev/null 2>&1; then
        _h=$(sha256sum < "$1" 2> /dev/null) || return 1
    else
        _h=$(openssl dgst -sha256 -r < "$1" 2> /dev/null) || return 1
    fi
    _h=${_h%% *}
    [ -n "$_h" ] || return 1
    printf '%s\n' "$_h" | tr 'abcdef' 'ABCDEF'
}

# Sets ILLINK_FILE_VERSION and ILLINK_PRODUCT_VERSION of a .NET assembly ("?" if not found) as FileVersionInfo reports them
# on Windows (macOS has no tool that reads PE version resources): the FileVersion and ProductVersion strings of the version
# resource, which are UTF-16 and are read with the NUL bytes removed; the product version of a .NET build ends in
# +<commit>.
illink_versions() {
    local _s=""
    _s=$(LC_ALL=C tr -d '\000' < "$1" 2> /dev/null | LC_ALL=C grep -a -o -E \
        'FileVersion[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|ProductVersion[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?\+[0-9a-f]{40}')
    ILLINK_FILE_VERSION=$(printf '%s\n' "$_s" | sed -n 's/^FileVersion//p' | head -n 1)
    ILLINK_PRODUCT_VERSION=$(printf '%s\n' "$_s" | sed -n 's/^ProductVersion//p' | head -n 1)
    ILLINK_FILE_VERSION=${ILLINK_FILE_VERSION:-?}
    ILLINK_PRODUCT_VERSION=${ILLINK_PRODUCT_VERSION:-?}
}

# Replaces $2 by a copy of $1 through a rename, so that a process that still has the old file mapped keeps its content.
illink_replace_file() {
    if cp -f "$1" "$2.hobl-tmp" && mv -f "$2.hobl-tmp" "$2"; then
        return 0
    fi
    rm -f "$2.hobl-tmp"
    return 1
}

# True if NuGet still has the package folder $1 installed (after a cleared cache, the next restore extracts the original).
illink_package_installed() {
    [ -f "$1/.nupkg.metadata" ] && return 0
    [ -n "$(find "$1" -maxdepth 1 -type f -name '*.nupkg.sha512' 2> /dev/null)" ]
}

# Extracts the package's own copy of the analyzer file $1 (<package>/analyzers/dotnet/cs/<file>) from the
# <id>.<version>.nupkg that NuGet keeps in the package folder, to $2. Fails if there is no single .nupkg or no such entry.
illink_extract_original() {
    local _pkg="${1%/*/*/*/*}" _nupkg="" _n="" _rc=0
    _n=$(find "$_pkg" -maxdepth 1 -type f -name '*.nupkg' 2> /dev/null | wc -l | tr -d ' ')
    [ "$_n" = "1" ] || return 1
    _nupkg=$(find "$_pkg" -maxdepth 1 -type f -name '*.nupkg' 2> /dev/null)
    rm -f "$2"
    if command -v unzip > /dev/null 2>&1; then
        unzip -p "$_nupkg" "analyzers/dotnet/cs/${1##*/}" > "$2" 2> /dev/null
        _rc=$?
    else
        tar -xOf "$_nupkg" "analyzers/dotnet/cs/${1##*/}" > "$2" 2> /dev/null
        _rc=$?
    fi
    if [ "$_rc" -ne 0 ] || [ ! -s "$2" ]; then
        rm -f "$2"
        return 1
    fi
    return 0
}

# SHA256 of the package's own copy of the analyzer file $1; fails if there is none.
illink_package_original_hash() {
    local _rc=0
    illink_extract_original "$1" "$ILLINK_TMP.extract" || return 1
    illink_sha256 "$ILLINK_TMP.extract"
    _rc=$?
    rm -f "$ILLINK_TMP.extract"
    return $_rc
}

# The original SHA256 recorded in the state file for the target $1 (empty if none).
illink_state_hash() {
    [ -f "$ILLINK_STATE_FILE" ] || return 0
    ILLINK_KEY="$1" awk -F '\t' '$1 == ENVIRON["ILLINK_KEY"] { print $2; exit }' "$ILLINK_STATE_FILE"
}

# True if every target recorded in the state file is one of the targets $1.
illink_state_within() {
    local _t="" _h="" _b=""
    [ -f "$ILLINK_STATE_FILE" ] || return 0
    while IFS="$ILLINK_TAB" read -r _t _h _b <&3; do
        [ -n "$_t" ] || continue
        printf '%s' "$1" | grep -Fxq -- "$_t" || return 1
    done 3< "$ILLINK_STATE_FILE"
    return 0
}

# JSON helpers for the awk programs below. NuGet writes project.assets.json and MSBuild writes -getItem/-getProperty output
# indented, one property per line; the programs track the nesting depth by counting brackets outside of strings, so the
# indentation does not matter. (macOS has no jq, and python3 may be missing or only the Xcode installer stub.)
ILLINK_AWK_JSON='
function hexval(h,    i, v) {
    v = 0
    for (i = 1; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1
    return v
}
function utf8(c) {
    if (c < 128) return sprintf("%c", c)
    if (c < 2048) return sprintf("%c%c", 192 + int(c / 64), 128 + c % 64)
    if (c < 65536) return sprintf("%c%c%c", 224 + int(c / 4096), 128 + int(c / 64) % 64, 128 + c % 64)
    return sprintf("%c%c%c%c", 240 + int(c / 262144), 128 + int(c / 4096) % 64, 128 + int(c / 64) % 64, 128 + c % 64)
}
function unescape(s,    out, i, n, c, code, lo) {
    if (index(s, "\\") == 0) return s
    out = ""
    n = length(s)
    for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c != "\\") { out = out c; continue }
        i++
        c = substr(s, i, 1)
        if (c == "u") {
            code = hexval(tolower(substr(s, i + 1, 4)))
            i += 4
            if (code >= 55296 && code < 56320 && substr(s, i + 1, 2) == "\\u") {
                lo = hexval(tolower(substr(s, i + 3, 4)))
                if (lo >= 56320 && lo < 57344) { code = 65536 + (code - 55296) * 1024 + (lo - 56320); i += 6 }
            }
            out = out utf8(code)
        } else if (c == "n") out = out "\n"
        else if (c == "t") out = out "\t"
        else if (c == "r") out = out "\r"
        else if (c == "b") out = out "\b"
        else if (c == "f") out = out "\f"
        else out = out c
    }
    return out
}
# Sets KEY and VALUE (unescaped; VALUE empty unless a string) if the line starts with a property name, else KEY = "".
function property(line,    rest) {
    KEY = ""
    VALUE = ""
    if (!match(line, /^[ \t]*"([^"\\]|\\.)*"[ \t]*:/)) return
    KEY = substr(line, RSTART, RLENGTH)
    rest = substr(line, RSTART + RLENGTH)
    sub(/^[ \t]*"/, "", KEY)
    sub(/"[ \t]*:$/, "", KEY)
    KEY = unescape(KEY)
    if (match(rest, /^[ \t]*"([^"\\]|\\.)*"/)) {
        VALUE = substr(rest, RSTART, RLENGTH)
        sub(/^[ \t]*"/, "", VALUE)
        sub(/"$/, "", VALUE)
        VALUE = unescape(VALUE)
    }
}
# The nesting depth after the line, given the depth before it.
function newdepth(line, d,    s) {
    if (!index(line, "{") && !index(line, "}") && !index(line, "[") && !index(line, "]")) return d
    s = line
    if (index(s, "\"")) gsub(/"([^"\\]|\\.)*"/, "", s)
    d += gsub(/[{[]/, "", s)
    d -= gsub(/[]}]/, "", s)
    return d
}
'

# Reads one project.assets.json: prints "F<TAB><folder>" per packageFolders entry, then for each
# Microsoft.NET.ILLink.Tasks/<version> library "L<TAB><library>" followed by "C<TAB><folder>/<library path>" per folder in
# order, or "E<TAB><problem>".
illink_parse_assets() {
    LC_ALL=C awk "$ILLINK_AWK_JSON"'
        {
            property($0)
            if (KEY != "") {
                if (depth == 1) section = KEY
                else if (depth == 2 && section == "libraries") {
                    cur = 0
                    if (tolower(KEY) ~ /^microsoft\.net\.illink\.tasks\//) { nl++; lib[nl] = KEY; libpath[nl] = ""; cur = nl }
                } else if (depth == 3 && section == "libraries" && cur > 0 && KEY == "path") libpath[cur] = VALUE
                else if (depth == 2 && section == "packageFolders") { nf++; folder[nf] = KEY }
            }
            depth = newdepth($0, depth)
        }
        END {
            for (j = 1; j <= nf; j++) print "F\t" folder[j]
            if (depth != 0) { print "E\tunbalanced brackets (not a complete JSON file)"; exit }
            if (nl > 0 && nf == 0) { print "E\tno packageFolders"; exit }
            for (i = 1; i <= nl; i++) {
                if (libpath[i] == "") { print "E\tno path for library " lib[i]; exit }
                print "L\t" lib[i]
                for (j = 1; j <= nf; j++) {
                    f = folder[j]
                    sub(/\/+$/, "", f)
                    print "C\t" f "/" libpath[i]
                }
            }
        }' "$1"
}

# Package folders of every Microsoft.NET.ILLink.Tasks version in the project.assets.json files of the obj folder $1 (Arcade
# puts each project's assets file in artifacts/obj/<project>/), located as ResolvePackageAssets locates them: the library's
# path under the first of the file's packageFolders that has it. Sets ILLINK_ASSETS_COUNT (assets files) and
# ILLINK_PACKAGE_DIRS (sorted, unique); returns 1 (logged) if a file cannot be read or a package is not found.
illink_find_package_dirs() {
    local _files="" _f="" _parsed="" _kind="" _v="" _lib="" _ok=1 _nlib=0 _folders="" _dirs=""
    ILLINK_PACKAGE_DIRS=""
    ILLINK_ASSETS_COUNT=$(find "$1" -maxdepth 2 -type f -name project.assets.json 2> /dev/null | wc -l | tr -d ' ')
    # Only the files that mention the package are parsed.
    _files=$(find "$1" -maxdepth 2 -type f -name project.assets.json -exec grep -l -i -e '"microsoft\.net\.illink\.tasks/' {} + 2> /dev/null)
    while IFS= read -r _f <&3; do
        [ -n "$_f" ] || continue
        if ! _parsed=$(illink_parse_assets "$_f"); then
            log " ERROR - Could not read $_f"
            return 1
        fi
        _lib=""
        _ok=1
        _nlib=0
        _folders=""
        while IFS="$ILLINK_TAB" read -r _kind _v <&4; do
            case "$_kind" in
                E)
                    log " ERROR - $_f: $_v"
                    return 1
                    ;;
                F)
                    _folders="${_folders:+$_folders; }$_v"
                    ;;
                L)
                    if [ "$_ok" -eq 0 ]; then
                        log " ERROR - $_lib of $_f is not in its packageFolders ($_folders)"
                        return 1
                    fi
                    _lib="$_v"
                    _ok=0
                    _nlib=$((_nlib + 1))
                    ;;
                C)
                    if [ "$_ok" -eq 0 ] && [ -f "$_v/analyzers/dotnet/cs/ILLink.RoslynAnalyzer.dll" ]; then
                        _ok=1
                        _dirs="$_dirs$(cd "$_v" && pwd)$ILLINK_NL"
                    fi
                    ;;
            esac
        done 4<<EOF
$_parsed
EOF
        if [ "$_ok" -eq 0 ]; then
            log " ERROR - $_lib of $_f is not in its packageFolders ($_folders)"
            return 1
        fi
        if [ "$_nlib" -eq 0 ]; then
            log " ERROR - $_f mentions Microsoft.NET.ILLink.Tasks, but no such library could be read from it"
            return 1
        fi
    done 3<<EOF
$_files
EOF
    ILLINK_PACKAGE_DIRS=$(printf '%s' "$_dirs" | sort -u)
    return 0
}

# Restores the original analyzer files recorded in the state file (hash-checked) and restarts the build servers first.
# Returns 1 if any could not be restored; the state file then stays, so the next run or the teardown tries again.
illink_restore() {
    local _t="" _h="" _b="" _pkg="" _targets="" _n=0 _failed=0
    if [ ! -s "$ILLINK_STATE_FILE" ]; then
        rm -f "$ILLINK_STATE_FILE"
        return 0
    fi
    while IFS="$ILLINK_TAB" read -r _t _h _b <&3; do
        [ -n "$_t" ] || continue
        _n=$((_n + 1))
        _targets="${_targets:+$_targets; }$_t"
    done 3< "$ILLINK_STATE_FILE"
    if [ "$_n" -eq 0 ]; then
        rm -f "$ILLINK_STATE_FILE"
        return 0
    fi
    log "-- Restoring $_n original ILLink analyzer file(s) (restarting build servers): $_targets"
    illink_restart_build_servers
    while IFS="$ILLINK_TAB" read -r _t _h _b <&3; do
        [ -n "$_t" ] || continue
        [ "$(illink_sha256 "$_t")" = "$_h" ] && continue
        _pkg="${_t%/*/*/*/*}"
        if ! illink_package_installed "$_pkg"; then
            # The package was removed from the NuGet folder (e.g. a cleared cache); the next restore extracts the original.
            log "   Package no longer installed, nothing to restore: $_pkg"
            continue
        fi
        if [ "$(illink_sha256 "$_b")" = "$_h" ]; then
            if ! illink_replace_file "$_b" "$_t"; then
                log " ERROR - Failed to restore $_t : cannot copy $_b"
                _failed=1
                continue
            fi
        else
            log "   Backup missing or changed, extracting the original from the package's .nupkg: $_t"
            if ! illink_extract_original "$_t" "$ILLINK_TMP.extract" || ! illink_replace_file "$ILLINK_TMP.extract" "$_t"; then
                rm -f "$ILLINK_TMP.extract"
                log " ERROR - Failed to restore $_t : no backup and no such file in a .nupkg of $_pkg"
                _failed=1
                continue
            fi
            rm -f "$ILLINK_TMP.extract"
        fi
        if [ "$(illink_sha256 "$_t")" != "$_h" ]; then
            log " ERROR - Restored ILLink analyzer file does not match the original hash $_h: $_t"
            _failed=1
        fi
    done 3< "$ILLINK_STATE_FILE"
    [ "$_failed" -eq 0 ] || return 1
    rm -f "$ILLINK_STATE_FILE"
    rm -rf "$ILLINK_BACKUP_DIR"
    return 0
}

# Replaces the analyzer files in the package folders $1 by illink_analyzer/ (no-op where already done). Returns 1 on
# failure, after putting back what it replaced.
illink_apply() {
    local _d="" _name="" _t="" _h="" _rec="" _orig="" _new="" _kind="" _targets="" _pending="" _n=0 _index=0 _backup=""
    for _name in ILLink.RoslynAnalyzer.dll ILLink.CodeFixProvider.dll; do
        if [ ! -f "$ILLINK_NEW_DIR/$_name" ]; then
            log " ERROR - New ILLink analyzer file not found: $ILLINK_NEW_DIR/$_name"
            return 1
        fi
    done
    while IFS= read -r _d <&3; do
        [ -n "$_d" ] || continue
        for _name in ILLink.RoslynAnalyzer.dll ILLink.CodeFixProvider.dll; do
            _targets="$_targets$_d/analyzers/dotnet/cs/$_name$ILLINK_NL"
        done
    done 3<<EOF
$1
EOF
    if ! illink_state_within "$_targets"; then
        # Recorded by an earlier run for package folders that this build does not use (other NuGet folder or SDK).
        log "-- ILLink analyzer files replaced by an earlier run are not used by this build; restoring them first"
        illink_restore || return 1
    fi
    while IFS= read -r _t <&3; do
        [ -n "$_t" ] || continue
        if [ ! -f "$_t" ]; then
            log " ERROR - ILLink analyzer file not found: $_t"
            return 1
        fi
        _h=$(illink_sha256 "$_t")
        _rec=$(illink_state_hash "$_t")
        _new=$(illink_sha256 "$ILLINK_NEW_DIR/${_t##*/}")
        if [ "$_h" = "$_new" ]; then
            [ -n "$_rec" ] && continue
            # Replaced but not recorded (state file lost): record the package's own copy as the original.
            if ! _orig=$(illink_package_original_hash "$_t"); then
                log " ERROR - $_t is already the new file, but neither the state file nor the package's .nupkg has the original"
                return 1
            fi
            _pending="$_pending$_t$ILLINK_TAB$_orig${ILLINK_TAB}package$ILLINK_NL"
            continue
        fi
        if [ -n "$_rec" ]; then
            if [ "$_h" != "$_rec" ]; then
                log " ERROR - $_t changed since mac_net_aspire replaced it (neither the original nor the new file); not replacing it"
                return 1
            fi
            # Put back outside of mac_net_aspire (e.g. the package was extracted again): replace it again.
            _pending="$_pending$_t$ILLINK_TAB$_h${ILLINK_TAB}recorded$ILLINK_NL"
            continue
        fi
        _orig=$(illink_package_original_hash "$_t")
        if [ -n "$_orig" ] && [ "$_orig" != "$_h" ]; then
            log " ERROR - $_t differs from the package's own copy (changed outside mac_net_aspire?); not replacing it"
            return 1
        fi
        _pending="$_pending$_t$ILLINK_TAB$_h${ILLINK_TAB}file$ILLINK_NL"
    done 3<<EOF
$_targets
EOF
    [ -n "$_pending" ] || return 0
    _n=$(printf '%s' "$_pending" | grep -c .)
    log "-- Replacing $_n ILLink analyzer file(s) by $ILLINK_NEW_DIR (restarting build servers)"
    illink_restart_build_servers
    if ! mkdir -p "$ILLINK_BACKUP_DIR"; then
        log " ERROR - Failed to create $ILLINK_BACKUP_DIR"
        return 1
    fi
    # Record before replacing so an interrupted run can still be restored.
    _index=$(grep -c . "$ILLINK_STATE_FILE" 2> /dev/null)
    _index=${_index:-0}
    while IFS="$ILLINK_TAB" read -r _t _h _kind <&3; do
        [ -n "$_t" ] || continue
        [ "$_kind" = "recorded" ] && continue
        _index=$((_index + 1))
        _d="${_t%/*/*/*/*}"
        _backup="$ILLINK_BACKUP_DIR/${_index}_${_d##*/}_${_t##*/}"
        if [ "$_kind" = "package" ]; then
            illink_extract_original "$_t" "$_backup"
        else
            cp -f "$_t" "$_backup"
        fi
        if [ "$(illink_sha256 "$_backup")" != "$_h" ]; then
            log " ERROR - Failed to back up $_t : the backup $_backup does not match $_h"
            return 1
        fi
        printf '%s\t%s\t%s\n' "$_t" "$_h" "$_backup" >> "$ILLINK_STATE_FILE"
    done 3<<EOF
$_pending
EOF
    while IFS="$ILLINK_TAB" read -r _t _h _kind <&3; do
        [ -n "$_t" ] || continue
        if ! illink_replace_file "$ILLINK_NEW_DIR/${_t##*/}" "$_t"; then
            log " ERROR - Failed to replace $_t"
            illink_restore
            return 1
        fi
    done 3<<EOF
$_pending
EOF
    return 0
}

# Counts the files recorded in the state file (ILLINK_REPLACED) and those of them that are no longer the new file
# (ILLINK_CHANGED).
illink_check_replaced() {
    local _t="" _h="" _b=""
    ILLINK_REPLACED=0
    ILLINK_CHANGED=0
    [ -f "$ILLINK_STATE_FILE" ] || return 0
    while IFS="$ILLINK_TAB" read -r _t _h _b <&3; do
        [ -n "$_t" ] || continue
        ILLINK_REPLACED=$((ILLINK_REPLACED + 1))
        if [ "$(illink_sha256 "$_t")" != "$(illink_sha256 "$ILLINK_NEW_DIR/${_t##*/}")" ]; then
            ILLINK_CHANGED=$((ILLINK_CHANGED + 1))
        fi
    done 3< "$ILLINK_STATE_FILE"
    return 0
}

# Target frameworks from ./dotnet.sh msbuild -getProperty:TargetFrameworks -getProperty:TargetFramework (JSON), in order.
illink_parse_tfms() {
    LC_ALL=C awk "$ILLINK_AWK_JSON"'
        {
            property($0)
            if (KEY != "TargetFrameworks" && KEY != "TargetFramework") next
            n = split(VALUE, parts, ";")
            for (i = 1; i <= n; i++) {
                t = parts[i]
                sub(/^[ \t]+/, "", t)
                sub(/[ \t]+$/, "", t)
                if (t != "" && !(t in seen)) { seen[t] = 1; print t }
            }
        }'
}

# Analyzer items from ./dotnet.sh msbuild -getItem:Analyzer (JSON): "count<TAB><items>" (missing if the output has no
# Items), and "illink<TAB><NuGetPackageVersion or -><TAB><FullPath>" per ILLink.RoslynAnalyzer item.
illink_parse_items() {
    LC_ALL=C awk "$ILLINK_AWK_JSON"'
        {
            property($0)
            if (KEY != "") {
                if (depth == 1) { s1 = KEY; s2 = ""; if (KEY == "Items") items = 1 }
                else if (depth == 2) s2 = KEY
                else if (depth == 4 && s1 == "Items" && s2 == "Analyzer") {
                    if (KEY == "Filename") fn = VALUE
                    else if (KEY == "NuGetPackageVersion") ver = VALUE
                    else if (KEY == "FullPath") full = VALUE
                    else if (KEY == "Identity") ident = VALUE
                }
            }
            old = depth
            depth = newdepth($0, depth)
            if (s1 == "Items" && s2 == "Analyzer") {
                if (old == 3 && depth > 3) { fn = ""; ver = ""; full = ""; ident = "" }
                if (old > 3 && depth == 3) {
                    n++
                    if (fn == "ILLink.RoslynAnalyzer") print "illink\t" (ver != "" ? ver : "-") "\t" (full != "" ? full : ident)
                }
            }
        }
        END { if (items) print "count\t" n + 0 }'
}

# Evidence: the Analyzer items that the compiler gets for the project $1 (relative to the Aspire checkout) in each of its
# target frameworks, after the restore: ./dotnet.sh msbuild -t:ResolveLockFileAnalyzers -getItem:Analyzer with the build's
# environment (a static evaluation has no NuGet analyzers). The ResolvePackageAssets cache that this writes goes to a
# scratch file, so that the timed build does the same work as without the probe. Logs one line per target framework and
# sets ILLINK_EVIDENCE to one "<target framework><TAB><sha256><TAB><path>" line per ILLink analyzer item; returns 1 (logged)
# if the probe failed.
illink_evidence() {
    local _out="" _rc=0 _tfms="" _tfm="" _cache="" _items="" _count="" _kind="" _ver="" _p="" _h="" _found=0
    ILLINK_EVIDENCE=""
    _out=$(cd "$ILLINK_ASPIRE_DIR" && ./dotnet.sh msbuild "$1" -nologo -getProperty:TargetFrameworks -getProperty:TargetFramework 2>&1 < /dev/null)
    _tfms=$(printf '%s\n' "$_out" | illink_parse_tfms)
    if [ -z "$_tfms" ]; then
        log " ERROR - ILLink analyzer evidence: could not evaluate $1 : $_out"
        return 1
    fi
    while IFS= read -r _tfm <&3; do
        [ -n "$_tfm" ] || continue
        _cache="$ILLINK_TMP.$_tfm.assets.cache"
        _out=$(cd "$ILLINK_ASPIRE_DIR" && ./dotnet.sh msbuild "$1" -nologo "-p:TargetFramework=$_tfm" "-p:ProjectAssetsCacheFile=$_cache" \
            -t:ResolveLockFileAnalyzers -getItem:Analyzer 2>&1 < /dev/null 3<&-)
        _rc=$?
        rm -f "$_cache"
        _items=$(printf '%s\n' "$_out" | illink_parse_items)
        _count=$(printf '%s\n' "$_items" | awk -F '\t' '$1 == "count" { print $2 }')
        if [ "$_rc" -ne 0 ] || [ -z "$_count" ]; then
            log " ERROR - ILLink analyzer evidence: ./dotnet.sh msbuild $1 ($_tfm) -t:ResolveLockFileAnalyzers -getItem:Analyzer failed: $_out"
            return 1
        fi
        _found=0
        while IFS="$ILLINK_TAB" read -r _kind _ver _p <&4; do
            [ "$_kind" = "illink" ] || continue
            _found=$((_found + 1))
            _h=$(illink_sha256 "$_p") || _h="missing"
            illink_versions "$_p"
            log "-- ILLink analyzer evidence: $1 ($_tfm): present: $_p (package $_ver; file version $ILLINK_FILE_VERSION, $ILLINK_PRODUCT_VERSION; sha256=$_h)"
            ILLINK_EVIDENCE="$ILLINK_EVIDENCE$_tfm$ILLINK_TAB$_h$ILLINK_TAB$_p$ILLINK_NL"
        done 4<<EOF
$_items
EOF
        if [ "$_found" -eq 0 ]; then
            log "-- ILLink analyzer evidence: $1 ($_tfm): no ILLink analyzer among $_count Analyzer item(s)"
        fi
    done 3<<EOF
$_tfms
EOF
    return 0
}
