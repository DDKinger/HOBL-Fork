# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Run the real scenario entry points against a disposable, offline mini checkout."""
import csv
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import unittest
import uuid

SCENARIOS = Path(__file__).resolve().parents[3]
WIN = SCENARIOS / 'windows/vscode/vscode_resources/vscode_run.ps1'
MAC = SCENARIOS / 'macos/mac_vscode/mac_vscode_resources/mac_vscode_run.sh'
HELPERS = SCENARIOS / 'common/vscode_benchmark'
REV = 'df53daabb18cd157bdb08c7f01c34df936cf12f4'
EDIT = 'src/vs/base/common/strings.ts'

COMPILER = r"""
const fs = require('node:fs'), path = require('node:path');
const fault = process.env.FAULT;
if (fs.existsSync('extensions/out/old.js')) process.exit(24);
if (fault === 'network') {
    try { require('node:net').connect(1234, '127.0.0.1'); } catch {}
}
const source = fs.readFileSync('src/vs/base/common/strings.ts', 'utf8');
const edited = source.includes('hobl-fixed-edit');
if (fault === 'compile' && edited) process.exit(23);
function output(name, text = 'compiled') {
    fs.mkdirSync(path.dirname(name), { recursive: true });
    fs.writeFileSync(name, text);
}
for (const dir of ['out', 'extensions/git/out', 'extensions/copilot/dist']) {
    for (let i=0; i<11; ++i) output(`${dir}/${i}.js`);
}
for (const name of [
    'extensions/git/out/main.js', 'extensions/out/webServer.js', 'extensions/copilot/dist/extension.js', 'extensions/copilot/dist/web.js',
    'extensions/copilot/.vscode/extensions/test-extension/dist/simulation-extension.js',
    'extensions/copilot/node_modules/@vscode/copilot-typescript-server-plugin/dist/main.js',
    'src/vs/base/browser/ui/codicons/codicon/codicon.ttf',
]) output(name);
if (fault !== 'missing') output('out/main.js');
if (fault !== 'stale' || !edited) output('out/vs/base/common/strings.js', source);
if (fault === 'metrics') fs.mkdirSync(process.env.FIXTURE_METRICS);
console.log("npm-run-all2 -lp compile-client compile-copilot\nFinished 'compile'\nFinished compile-src test with 0 errors\nnode .esbuild.mts --dev");
for (let i=0; i<96; ++i) console.log(`[compile-client ] Starting task-${i} ...`);
for (let i=0; i<7; ++i) console.log('[compile-copilot] Done in 0ms');
"""


def put(file, data):
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(data, encoding='utf-8', newline='\n')
    file.chmod(0o755)


def command(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def writable_retry(func, file, exc):
    os.chmod(file, 0o700)
    func(file)


class RunnerTests(unittest.TestCase):
    def fixture(self, mac):
        self.root = Path.cwd() / ('.vscode-test-' + uuid.uuid4().hex[:8])
        self.addCleanup(shutil.rmtree, self.root, onexc=writable_retry)
        self.mac = mac
        self.data = self.root / 'hobl_data'
        self.data.mkdir(parents=True)
        self.bin = self.root / 'hobl_bin'
        self.src = (self.bin if mac else self.root) / 'vscode'
        self.tools = self.root / 'tools'
        self.helpers = self.bin / 'vscode_benchmark'
        self.name = 'mac_vscode' if mac else 'vscode'
        self.iterations = self.data / (self.name + '_iterations.tsv')
        self.metrics = self.data / (self.name + '_results.csv')
        self.env = dict(os.environ, HOME=str(self.root), USERPROFILE=str(self.root), FIXTURE_METRICS=str(self.metrics))
        put(self.src / EDIT, 'export const original = 1;\n')
        put(self.src / 'extensions/out/old.js', 'stale web output')
        put(self.src / '.gitignore', 'out/\nnode_modules/\ndist/\n*.tsbuildinfo\ncodicon.ttf\n')
        platform = command('node', '-p', 'process.platform + "-" + process.arch')
        packages = json.dumps({'packages': {
            'node_modules/demo': {'version': '1.0'},
            'node_modules/packageMocks/keytar': {'extraneous': True},
            'node_modules/@parcel/watcher-' + platform: {'optional': True, 'version': '2.5.6'},
        }})
        arm = platform.endswith('-arm64')
        header = (b'MZ' + bytes(58) + struct.pack('<I4sH', 64, b'PE\0\0', 0xaa64 if arm else 0x8664)
                  if os.name == 'nt' else struct.pack('<II', 0xfeedfacf, 0x100000c if arm else 0x1000007))
        for base in ('', 'build', 'extensions/copilot'):
            put(self.src / base / 'package-lock.json', packages)
            put(self.src / base / 'node_modules/.package-lock.json', packages)
            put(self.src / base / 'node_modules/demo/package.json', '{"version":"1.0"}')
            tool = self.src / base / 'node_modules' / (('@esbuild/' if base else '@typescript/typescript-') + platform)
            put(tool / 'package.json', '{"version":"1.0"}')
            (tool / ('esbuild' if base else 'tsc')).write_bytes(header)
        spdlog = self.src / 'node_modules/@vscode/spdlog'
        put(spdlog / 'package.json', '{"version":"1.0"}')
        put(spdlog / 'deps/spdlog/include/spdlog/fmt/bundled/core.h', '#  define FMT_CONSTEVAL constexpr')
        command('git', 'init', '-q', cwd=self.src)
        command('git', 'add', '.', cwd=self.src)
        command('git', '-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
                'commit', '-qm', 'fixture', cwd=self.src)
        self.head = command('git', 'rev-parse', 'HEAD', cwd=self.src)
        self.version = command('node', '--version')
        shutil.copytree(HELPERS, self.helpers)
        put(self.tools / 'compile.cjs', COMPILER)
        if mac:
            self.setup_shell()
        else:
            put(self.root / '.pyenv/pyenv-win/versions/3.12.10/python.exe', '')
            put(self.root / '.pyenv/pyenv-win/versions/3.12.10-arm/python.exe', '')
            put(self.tools / 'npm.cmd', '@echo off\nif "%1"=="--version" (echo 11.16.0& exit /b 0)\nnode "%~dp0compile.cjs"\n')
            self.script = self.bin / 'vscode_resources/vscode_run.ps1'
            script = WIN.read_text().replace('Split-Path -Qualifier $PSScriptRoot', "'%s'" % self.root)
            script = script.replace('$env:PATH = "$env:PYTHONHOME;', f'$env:PATH = "{self.tools};$env:PYTHONHOME;')
            script = script.replace(r'$env:ProgramFiles\nodejs\npm.cmd', str(self.tools / 'npm.cmd'))
            script = script.replace(r'$env:ProgramFiles\nodejs\node.exe', shutil.which('node'))
            put(self.script, script)

    def setup_shell(self):
        shell = os.environ.get('VSCODE_TEST_SHELL', 'zsh')
        self.shell = shutil.which(shell) or shell
        self.script = self.bin / 'mac_vscode_resources/mac_vscode_run.sh'
        root = self.root.as_posix()
        put(self.root / '.zprofile', ':')
        put(self.tools / 'node', '#!/bin/sh\nexec "' + Path(shutil.which('node')).as_posix() + '" "$@"\n')
        put(self.tools / 'npm', f'''#!/bin/sh
if [ "$1" = --version ]; then echo 11.16.0; exit 0; fi
exec node "{self.tools.as_posix()}/compile.cjs"
''')
        put(self.tools / 'timer', '''#!/bin/sh
out=$3; shift 3
"$@"; rc=$?
case "$FAULT" in
    empty) : > "$out" ;;
    corrupt) printf 'real 1.0\\nuser ?\\nsys 0.1\\n' > "$out" ;;
    *) printf 'real 1.0\\nuser 0.2\\nsys 0.1\\n' > "$out" ;;
esac
exit "$rc"
''')
        tools = self.tools.as_posix()
        script = MAC.read_text().replace('/Users/Shared', root).replace('/usr/local/bin', tools)
        script = script.replace('/usr/bin/time -p', tools + '/timer -p')
        if os.name == 'nt':
            # MSYS PATH entries use /c/..., whereas Node accepts C:/... in NODE_OPTIONS.
            msys = '/' + tools[0].lower() + tools[2:]
            script = script.replace(tools, msys)
            script = script.replace('$HELPERS/offline.cjs', self.helpers.as_posix() + '/offline.cjs')
        put(self.script, script)

    def run_loop(self, loop, fault='', mode='clean'):
        script = self.helper_source
        script = script.replace('counts.out > 1000', 'counts.out > 10')
        if fault != 'sha':
            script = script.replace(REV, self.head)
        script = script.replace('v24.18.0', 'v0.0.0' if fault == 'version' else self.version)
        if fault == 'cleanup':
            put(self.src / 'out/stale.js', 'old')
            script = script.replace('fs.rmSync(file,', 'if (file !== "out") fs.rmSync(file,')
        elif fault == 'dirty':
            put(self.src / EDIT, 'local change\n')
        elif fault == 'arch':
            script = script.replace('process.arch === arch', 'process.arch === "wrong-arch"')
        elif fault == 'dependency':
            put(self.src / 'node_modules/demo/package.json', '{"version":"2.0"}')
        put(self.helpers / 'benchmark.cjs', script)
        args = ([self.shell, self.script.as_posix(), str(loop), mode] if self.mac else
                ['pwsh', '-NoProfile', '-File', self.script, '-Loop', str(loop), '-Mode', mode])
        result = subprocess.run(args, env=dict(self.env, FAULT=fault), text=True, capture_output=True, timeout=60)
        logs = list(self.data.glob(f'*_{loop}_{mode}_*_run.log'))
        self.assertEqual(len(logs), 1, result.stdout + result.stderr)
        details = logs[0].read_text() + result.stderr
        if result.returncode and not fault:
            details += logs[0].with_name(logs[0].name.replace('_run.log', '_build.log')).read_text()[:1200]
        self.assertEqual(result.returncode == 0, not fault, details)
        if fault == 'dirty':
            self.assertEqual((self.src / EDIT).read_text(), 'local change\n')
            command('git', 'restore', '--', EDIT, cwd=self.src)
        elif fault == 'dependency':
            put(self.src / 'node_modules/demo/package.json', '{"version":"1.0"}')
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '', details)
        self.assertEqual(len(list(self.data.glob(f'*_{loop}_{mode}_*_build.log'))), 1)
        if fault != 'iteration':
            rows = list(csv.DictReader(self.iterations.read_text().splitlines(), delimiter='\t'))
            self.assertEqual(len(rows), loop, details)
            self.assertEqual(rows[-1]['status'], 'fail' if fault else 'pass', details)
            self.assertEqual(int(rows[-1]['exit_code']), result.returncode, details)
            if fault:
                self.assertTrue(rows[-1]['error'], details)
            else:
                self.assertIn('scenario_runtime,', self.metrics.read_text())
                if self.mac:
                    self.assertEqual(rows[-1]['cputime_s'], '0.30')
        return details

    def exercise(self, mac):
        self.helper_source = (HELPERS / 'benchmark.cjs').read_text()
        self.fixture(mac)
        faults = ['', '', '', 'cleanup', 'missing', 'version', 'sha', 'network', 'dirty', 'arch', 'dependency']
        if mac:
            faults.extend(['empty', 'corrupt'])
        for index, fault in enumerate(faults, 1):
            details = self.run_loop(index, fault)
            if fault:
                message = {
                    'cleanup': 'Cleanup left build artifacts', 'missing': 'main.js',
                    'version': 'v0.0.0', 'sha': 'Expected VS Code 1.132.0',
                    'network': 'Network guard missing or blocked TCP',
                    'dirty': 'Tracked checkout is dirty', 'arch': 'Non-native Node architecture',
                    'dependency': 'Installed package versions differ',
                    'empty': 'Invalid /usr/bin/time output', 'corrupt': 'Invalid /usr/bin/time output',
                }[fault]
                self.assertIn(message, details)
        for index, fault in enumerate(['', 'stale', 'compile'], len(faults) + 1):
            details = self.run_loop(index, fault, 'incremental')
            if fault == 'stale':
                self.assertIn('Stale build', details)
            elif fault == 'compile':
                self.assertIn('npm run compile failed', details)
        self.run_loop(index + 1, 'metrics')
        self.metrics.rmdir()
        self.iterations.rename(self.data / 'previous.tsv')
        self.iterations.mkdir()
        self.run_loop(index + 2, 'iteration')

    @unittest.skipUnless(os.name == 'nt', 'requires Windows PowerShell 7')
    def test_windows(self):
        self.exercise(False)

    def test_mac_shell(self):
        self.exercise(True)


if __name__ == '__main__':
    unittest.main()
