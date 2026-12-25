#!/bin/sh
# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root.
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
phase=$1
workload=$2
scenario=$3
work_root=$4
data_dir=$5
toolchain=${6:-1.100.0}
jobs=${7:-0}
sample=${8:-1}
python_exe=${9:-}
repository=${10:-}
timing_mode=wall
loops=1
if [ "$python_exe" = "--timing-mode" ]; then
    timing_mode=${10}
    [ "${11}" = "--loops" ] || exit 2
    loops=${12}
    python_exe=
    repository=
fi
case "$scenario" in
    mac_rust_analyzer_build) ;;
    *) printf ' ERROR - Invalid scenario name.\n' >&2; exit 1 ;;
esac
if [ "$workload" != "rust_analyzer_build" ]; then
    printf ' ERROR - Invalid workload name.\n' >&2
    exit 1
fi
if [ "$(uname -s)" != Darwin ]; then
    printf ' ERROR - This launcher requires macOS; use invoke.ps1 on Windows.\n' >&2
    exit 1
fi
venv="$script_dir/.venvs/$scenario"
if [ ! -x "$venv/bin/python" ]; then
    case "$phase" in
        kill|teardown) exit 0 ;;
        prep) ;;
        *) printf ' ERROR - Scenario Python environment missing; re-run prep.\n' >&2; exit 1 ;;
    esac
fi

native_arch=$(uname -m)
# A translated shell may report x86_64 on Apple Silicon.
if [ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || :)" = 1 ]; then
    native_arch=arm64
fi
check_python() {
    "$1" -I -B -c 'import platform, sys, tomllib, venv
sys.exit(0 if sys.version_info >= (3, 11) and platform.machine() == sys.argv[1] else 1)' "$native_arch"
}

find_python() {
    # SimpleRemote runs non-login sh: do not rely on shell startup files or change pyenv defaults.
    root=${PYENV_ROOT:-${HOME:+$HOME/.pyenv}}
    for manager in "${root:+$root/bin/pyenv}" "$(command -v pyenv || :)" \
                   /opt/homebrew/bin/pyenv /usr/local/bin/pyenv; do
        [ -x "$manager" ] || continue
        candidate=$(PYENV_VERSION=3.12.10 "$manager" which python 2>/dev/null) || continue
        if [ -x "$candidate" ] && check_python "$candidate" >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    for candidate in "${root:+$root/versions/3.12.10/bin/python3}" "${root:+$root/shims/python3}" \
                     "${root:+$root/bin/python3}" "$(command -v python3 || :)" \
                     /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
        if [ -x "$candidate" ] && check_python "$candidate" >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if [ ! -x "$venv/bin/python" ]; then
    if [ -n "$python_exe" ]; then
        if ! check_python "$python_exe"; then
            printf ' ERROR - Explicit Python must be native %s Python >=3.11 with tomllib and venv.\n' "$native_arch" >&2
            exit 1
        fi
    elif ! python_exe=$(find_python); then
        printf ' ERROR - No native %s Python >=3.11 with tomllib and venv found via pyenv, PATH or Homebrew.\n' "$native_arch" >&2
        exit 1
    fi
    printf 'Python: %s\n' "$python_exe"
    "$python_exe" -I -B -m venv --without-pip "$venv"
fi
if ! check_python "$venv/bin/python"; then
    printf ' ERROR - Scenario venv needs native %s Python >=3.11 with tomllib and venv.\n' "$native_arch" >&2
    exit 1
fi
set -- "$script_dir/build.py" "$phase" --workload "$workload" --scenario "$scenario" \
    --work-root "$work_root" --data-dir "$data_dir" --toolchain "$toolchain" \
    --jobs "$jobs" --sample "$sample" --timing-mode "$timing_mode" --loops "$loops"
if [ -n "$repository" ]; then
    set -- "$@" --repository "$repository"
fi
exec "$venv/bin/python" "$@"
