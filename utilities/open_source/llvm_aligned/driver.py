# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""DUT-side LLVM recipe. Loop zero configures outside HOBL measurement."""
import argparse
import csv
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import time


TAG = 'llvmorg-21.1.8'
REVISION = '2078da43e25a4623cab2d0d60decddf709aaea28'
WINDOWS = sys.platform == 'win32'
MODULE = 'llvm' if WINDOWS else 'mac_llvm'
ROOT = Path(__file__).resolve().parents[2] / 'llvm-a64-21.1.8'
SOURCE = ROOT / 'src'
BUILD = ROOT / 'build'
OPTIONS = {
    'CMAKE_BUILD_TYPE': 'Release',
    'LLVM_ENABLE_PROJECTS': 'clang;lld',
    'LLVM_TARGETS_TO_BUILD': 'AArch64',
    'LLVM_ENABLE_LTO': 'OFF',
}


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def layout(profile):
    if profile:
        return BUILD.with_name('build-profile'), f'{MODULE}_profile'
    return BUILD, MODULE


def configure(data, cc, cxx, ninja, directory, label, linker):
    ROOT.mkdir(exist_ok=True)
    if not SOURCE.exists():
        subprocess.run(['git', '-c', 'core.longpaths=true', 'clone', '--depth', '1', '--branch', TAG, '--config', 'core.autocrlf=false',
                        'https://github.com/llvm/llvm-project.git', SOURCE], check=True)
    if output('git', '-C', SOURCE, 'rev-parse', 'HEAD') != REVISION or output('git', '-C', SOURCE, 'status', '--porcelain'):
        raise RuntimeError(f'Expected clean {TAG} in {SOURCE}; refusing to replace it.')
    extra = [f'-DCMAKE_LINKER:FILEPATH={linker}'] if linker else []
    with (data / f'{label}_configure.log').open('wb') as log:
        subprocess.run(['cmake', '--fresh', '-G', 'Ninja', '-S', SOURCE / 'llvm', '-B', directory, *extra,
                        f'-DCMAKE_MAKE_PROGRAM={ninja}', f'-DCMAKE_C_COMPILER={cc}', f'-DCMAKE_CXX_COMPILER={cxx}',
                        f'-DPython3_EXECUTABLE={sys.executable}', *[f'-D{k}={v}' for k, v in OPTIONS.items()]],
                       check=True, stdout=log, stderr=subprocess.STDOUT)


def check_cache(cc, cxx, ninja, directory, linker):
    cache = {}
    for line in (directory / 'CMakeCache.txt').read_text(encoding='utf-8').splitlines():
        if line and not line.startswith(('#', '//')) and '=' in line:
            key, value = line.split('=', 1)
            cache[key.split(':', 1)[0]] = value
    for key, value in OPTIONS.items():
        if cache.get(key) != value:
            raise RuntimeError(f'Unexpected {key}: {cache.get(key)}')
    if linker and Path(cache['CMAKE_LINKER']) != linker:
        raise RuntimeError('Diagnostic build must use the selected lld-link.')
    for key, path in [('CMAKE_C_COMPILER', cc), ('CMAKE_CXX_COMPILER', cxx), ('CMAKE_MAKE_PROGRAM', ninja),
                      ('CMAKE_HOME_DIRECTORY', SOURCE / 'llvm')]:
        if Path(cache[key]) != Path(path):
            raise RuntimeError(f'Unexpected {key}: {cache[key]}')


def profile_build(command, directory, data, prefix, log):
    # Ninja appends across invocations, including after -t clean. Only reset the diagnostic tree.
    history = directory / '.ninja_log'
    history.unlink(missing_ok=True)
    env = dict(os.environ, NINJA_STATUS='[%f/%t] ')
    if WINDOWS:
        # lld-link reads LINK; cmake -E vs_link_* suppresses successful output without VERBOSE.
        env['LINK'] = (env.get('LINK', '') + ' /time').strip()
        env['VERBOSE'] = '1'
    subprocess.run(command, check=True, stdout=log, stderr=subprocess.STDOUT, env=env)
    with history.open('rb') as stream:
        if not stream.readline().startswith(b'# ninja log v') or len(stream.readline().split(b'\t')) != 5:
            raise RuntimeError('Invalid or empty diagnostic .ninja_log.')
    shutil.copyfile(history, data / f'{prefix}.ninja_log')


def build(data, ninja, jobs, loop, profile=False):
    directory, label = layout(profile)
    prefix = f'{label}_loop_{loop:03d}'
    command = [ninja, '-C', directory]
    binaries = [directory / 'bin' / (tool + ('.exe' if WINDOWS else '')) for tool in ('clang', 'lld')]
    with (data / f'{prefix}_clean.log').open('wb') as log:
        subprocess.run(command + ['-t', 'clean'], check=True, stdout=log, stderr=subprocess.STDOUT)
    if any(binary.exists() for binary in binaries):
        raise RuntimeError('Ninja clean left previous binaries in place.')

    build_log = data / f'{prefix}_build.log'
    with build_log.open('wb') as log:
        if profile:
            profile_build(command + ['-j', str(jobs)], directory, data, prefix, log)
        else:
            started = datetime.now(timezone.utc).isoformat()
            start = time.perf_counter()
            subprocess.run(command + ['-j', str(jobs)], check=True, stdout=log, stderr=subprocess.STDOUT)
            seconds = time.perf_counter() - start

    if not all(binary.is_file() for binary in binaries) or 'clang version 21.1.8' not in output(binaries[0], '--version'):
        raise RuntimeError('Missing or unexpected LLVM build outputs.')
    if profile:
        if WINDOWS:
            with build_log.open('rb') as stream:
                if not any(b'Total Linking Time:' in line for line in stream):
                    raise RuntimeError('Missing lld-link /time output in diagnostic log.')
        print(f'{prefix}: diagnostics only; no benchmark timing published.')
        return
    with (data / f'{MODULE}_loops.csv').open('a', newline='', encoding='utf-8') as stream:
        writer = csv.writer(stream)
        if stream.tell() == 0:
            writer.writerow(['loop', 'jobs', 'start_utc', 'build_time'])
        writer.writerow([loop, jobs, started, f'{seconds:.6f}'])
    # Keep the scalar HOBL summary separate from the per-loop series.
    metrics = f'scenario_runtime,{seconds:.6f}\nbuild_time,{seconds:.6f}\n'
    (data / f'{MODULE}_results.csv').write_text(metrics, encoding='utf-8')
    print(f'=== LLVM Build Metrics Summary (loop {loop}, -j{jobs}) ===\nscenario_runtime: {seconds:.6f}s')


def main(jobs, loop, data, clang_cl=None, compiler_hash=None, profile=False):
    if jobs < 1 or loop < 0:
        raise ValueError('Invalid job count or loop index.')
    directory, label = layout(profile)
    linker = None
    if WINDOWS:
        cc = cxx = clang_cl
        sdk = os.environ['WindowsSDKVersion']
        if profile:
            linker = Path(clang_cl).with_name('lld-link.exe')
            if not linker.is_file():
                raise RuntimeError('Profiling requires lld-link next to clang-cl.')
    elif sys.platform == 'darwin' and platform.machine() == 'arm64':
        os.environ['PATH'] = '/opt/homebrew/bin:' + os.environ['PATH']
        cc, cxx = (output('xcrun', '--find', name) for name in ('clang', 'clang++'))
        sdk = output('xcrun', '--show-sdk-version')
    else:
        raise RuntimeError('Expected native Windows ARM64 or Apple Silicon.')
    ninja = shutil.which('ninja')
    if not ninja:
        raise RuntimeError('Preinstalled Ninja required.')
    data.mkdir(parents=True, exist_ok=True)
    if loop == 0:
        configure(data, cc, cxx, ninja, directory, label, linker)
    check_cache(cc, cxx, ninja, directory, linker)
    identity = dict(revision=output('git', '-C', SOURCE, 'rev-parse', 'HEAD'), jobs=jobs,
                    source=str(SOURCE), build=str(directory), options=OPTIONS, cc=cc, cxx=cxx,
                    compiler=output(cxx, '--version'), clang_cl_sha256=compiler_hash, sdk=sdk,
                    cmake=output('cmake', '--version').splitlines()[0], ninja=ninja,
                    ninja_version=output(ninja, '--version'), python=sys.executable,
                    python_version=platform.python_version(), os=platform.platform())
    if identity['revision'] != REVISION or (not WINDOWS and 'Apple clang' not in identity['compiler']):
        raise RuntimeError('Unexpected LLVM source revision or compiler.')
    if profile:
        identity.update(diagnostic_only=True, linker=str(linker) if linker else None,
                        linker_version=output(linker, '--version') if linker else None)
    manifest = directory / 'aligned.json'
    if loop == 0:
        manifest.write_text(json.dumps(identity, indent=2), encoding='utf-8')
        shutil.copyfile(manifest, data / f'{label}_aligned.json')
    else:
        if json.loads(manifest.read_text(encoding='utf-8')) != identity:
            raise RuntimeError('LLVM configuration changed since prep.')
        build(data, ninja, jobs, loop, profile)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('jobs', type=int)
    parser.add_argument('loop', type=int)
    parser.add_argument('data', type=Path)
    parser.add_argument('clang_cl', nargs='?')
    parser.add_argument('compiler_hash', nargs='?')
    parser.add_argument('--profile', action='store_true')
    main(**vars(parser.parse_args()))
