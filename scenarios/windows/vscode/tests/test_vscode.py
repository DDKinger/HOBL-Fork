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

    def setup_opt_sources(self):
        """Seed minimal VS Code 1.132.0 anchor snippets matching all opt_patches.cjs transforms."""
        put(self.src / 'package.json', '{"type":"module"}\n')
        put(self.src / 'node_modules/typescript/package.json', '{"name":"@typescript/typescript6","bin":{"tsc6":"bin/tsc6"}}\n')
        put(self.src / 'node_modules/typescript/bin/tsc6', (
            "const fs = require('node:fs');\n"
            "const src = fs.readFileSync('src/vs/base/common/strings.ts', 'utf8');\n"
            "if (src.includes('__hoblMonacoNegTest')) { console.error('src/vs/base/common/strings.ts(2,1): error TS2322: bad type'); process.exit(2); }\n"
            "console.log('tsc6 ok');\n"
        ))
        put(self.src / 'node_modules/@typescript/native/package.json', '{"name":"typescript","version":"7.0.2","bin":{"tsc":"bin/tsc"}}\n')
        put(self.src / 'node_modules/@typescript/native/bin/tsc', (
            "const fs = require('node:fs');\n"
            "const idx = process.argv.indexOf('--tsBuildInfoFile');\n"
            "const p = idx === -1 ? '' : process.argv[idx + 1].replace(/\\\\/g, '/');\n"
            "if (!p.endsWith('/.build/tsconfig.monaco.typecheck.tsbuildinfo')) {\n"
            "  console.error('expected .build/tsconfig.monaco.typecheck.tsbuildinfo, got: ' + p); process.exit(3);\n"
            "}\n"
            "fs.writeFileSync(process.argv[idx + 1], '{}');\n"
            "const src = fs.readFileSync('src/vs/base/common/strings.ts', 'utf8');\n"
            "if (src.includes('__hoblMonacoNegTest')) { console.log('src/vs/base/common/strings.ts(2,1): error TS2322: bad type'); process.exit(2); }\n"
            "console.log('tsgo ok');\n"
        ))
        put(self.src / 'build/lib/tsgo.ts', (
            "import * as cp from 'node:child_process';\n"
            "import { createRequire } from 'node:module';\n"
            "import * as path from 'path';\n"
            "const root = path.dirname(path.dirname(import.meta.dirname));\n"
            "const ts7TscPath = path.join(path.dirname(createRequire(import.meta.url).resolve('@typescript/native/package.json')), 'bin', 'tsc');\n"
            "export function spawnTsgo(projectPath: string, config: { taskName: string; noEmit?: boolean }, onComplete?: () => Promise<void> | void): Promise<void> {\n"
            "\tconst args = [ts7TscPath, '--project', projectPath, '--pretty', 'false', '--incremental'];\n"
            "\tif (config.noEmit) {\n"
            "\t\targs.push('--noEmit');\n"
            "\t} else {\n"
            "\t\targs.push('--sourceMap', '--inlineSources');\n"
            "\t}\n"
            "\tconst child = cp.spawn(process.execPath, args, { cwd: root, stdio: ['ignore', 'pipe', 'pipe'] });\n"
            "\tlet out = '';\n"
            "\tchild.stdout?.on('data', d => { out += String(d); });\n"
            "\tchild.stderr?.on('data', d => { out += String(d); });\n"
            "\treturn new Promise<void>((resolve, reject) => {\n"
            "\t\tchild.on('exit', code => {\n"
            "\t\t\tif (out.trim()) console.log(out.trim());\n"
            "\t\t\tif (code === 0) { Promise.resolve(onComplete?.()).then(() => resolve(), reject); }\n"
            "\t\t\telse { reject(new Error(`tsgo exited with code ${code ?? 'unknown'}`)); }\n"
            "\t\t});\n"
            "\t\tchild.on('error', reject);\n"
            "\t});\n"
            "}\n"
        ))
        put(self.src / 'build/lib/reporter.ts', (
            "export function createReporter(_id?: string) {\n"
            "\tconst r: any = (_m: string) => {};\n"
            "\tr.end = () => ({ end() {} });\n"
            "\treturn r;\n"
            "}\n"
        ))
        put(self.src / 'build/gulpfile.editor.ts', (
            "import path from 'node:path';\n"
            "import * as cp from 'node:child_process';\n"
            "import * as fs from 'fs';\n"
            "import { createReporter } from './lib/reporter.ts';\n"
            "const root = path.dirname(import.meta.dirname);\n"
            "const task = { define: (_name: string, fn: any) => fn };\n"
            "function createTscCompileTask(watch: boolean) {\n"
            "\treturn () => {\n"
            "\t\treturn new Promise((resolve, reject) => {\n"
            "\t\t\tconst args = ['./node_modules/.bin/tsc6', '-p', './src/tsconfig.monaco.json', '--noEmit'];\n"
            "\t\t\tif (watch) {\n"
            "\t\t\t\targs.push('-w');\n"
            "\t\t\t}\n"
            "\t\t\tconst child = cp.spawn(`node`, args, {\n"
            "\t\t\t\tcwd: path.join(import.meta.dirname, '..'),\n"
            "\t\t\t\t// stdio: [null, 'pipe', 'inherit']\n"
            "\t\t\t});\n"
            "\t\t\tconst errors: string[] = [];\n"
            "\t\t\tconst reporter = createReporter('monaco');\n"
            "\t\t\tlet report: any;\n"
            "\t\t\tconst magic = /[\\u001b\\u009b][[()#;?]*(?:[0-9]{1,4}(?:;[0-9]{0,4})*)?[0-9A-ORZcf-nqry=><]/g;\n"
            "\t\t\tchild.stdout.on('data', data => {\n"
            "\t\t\t\tlet str = String(data).replace(magic, '').trim();\n"
            "\t\t\t\tif (str.indexOf('Starting compilation') >= 0) {\n"
            "\t\t\t\t\terrors.length = 0;\n"
            "\t\t\t\t\treport = reporter.end(false);\n"
            "\t\t\t\t} else if (str.indexOf('Compilation complete') >= 0) {\n"
            "\t\t\t\t\t// @ts-ignore\n"
            "\t\t\t\t\treport.end();\n\n"
            "\t\t\t\t} else if (str) {\n"
            "\t\t\t\t\tconst match = /(.*\\(\\d+,\\d+\\): )(.*: )(.*)/.exec(str);\n"
            "\t\t\t\t\tif (match) {\n"
            "\t\t\t\t\t\t// trying to massage the message so that it matches the gulp-tsb error messages\n"
            "\t\t\t\t\t\t// e.g. src/vs/base/common/strings.ts(663,5): error TS2322: Type '1234' is not assignable to type 'string'.\n"
            "\t\t\t\t\t\tconst fullpath = path.join(root, match[1]);\n"
            "\t\t\t\t\t\tconst message = match[3];\n"
            "\t\t\t\t\t\treporter(fullpath + message);\n"
            "\t\t\t\t\t} else {\n"
            "\t\t\t\t\t\treporter(str);\n"
            "\t\t\t\t\t}\n"
            "\t\t\t\t}\n"
            "\t\t\t});\n"
            "\t\t\tchild.on('exit', resolve);\n"
            "\t\t\tchild.on('error', reject);\n"
            "\t\t});\n"
            "\t};\n"
            "}\n"
            "export const monacoTypecheckTask = task.define('monaco-typecheck', createTscCompileTask(false));\n"
        ))
        put(self.src / 'build/lib/tsconfigUtils.ts', (
            "export function getTargetStringFromTsConfig(configFilePath: string): string {\n"
            "\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, ts.sys, dirname(configFilePath), {});\n"
            "\treturn String(cmdLine.options.target);\n"
            "}\n"
        ))
        put(self.src / 'build/lib/tsb/index.ts', (
            "export function create(projectPath: string, existingOptions: any, config: any) {\n"
            "\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, ts.sys, dirname(projectPath), existingOptions);\n"
            "\tif (cmdLine.errors.length > 0) {\n"
            "\t\tcmdLine.errors.forEach(printDiagnostic);\n"
            "\t\treturn createNullCompiler();\n"
            "\t}\n"
            "\tconst result: any = () => {};\n"
            "\tresult.src = (opts?: { cwd?: string; base?: string }) => {\n"
            "\t\tlet _pos = 0;\n"
            "\t\tconst _fileNames = cmdLine.fileNames.slice(0);\n"
            "\t\treturn _fileNames[_pos];\n"
            "\t};\n"
            "\treturn result;\n"
            "}\n"
        ))
        put(self.src / 'build/lib/tsb/transpiler.ts', (
            "class ESBuildTranspiler {\n"
            "\ttranspile(file: any) {\n"
            "\t\t\tconst outBase = this._cmdLine.options.outDir ?? file.base;\n"
            "\t\t\tconst outPath = this._outputFileNames.getOutputFileName(file.path);\n"
            "\t\t\treturn [outBase, outPath];\n"
            "\t}\n"
            "}\n"
        ))
        put(self.src / 'build/lib/monaco-api.ts', (
            "import fs from 'fs';\n"
            "import path from 'path';\n"
            "export class DeclarationResolver {\n"
            "\tprivate _sourceFileCache: { [moduleId: string]: CacheEntry | null };\n"
            "\tprivate readonly _fsProvider: FSProvider;\n"
            "\tprivate _getDeclarationSourceFile(moduleId: string): any {\n"
            "\t\tconst fileContents = this._fsProvider.readFileSync(moduleId, fileName).toString();\n"
            "\t\tconst fileMap: IFileMap = new Map([\n"
            "\t\t\t['file.ts', fileContents]\n"
            "\t\t]);\n"
            "\t\tconst service = this.ts.createLanguageService(new TypeScriptLanguageServiceHost(this.ts, fileMap, {}));\n"
            "\t\tconst text = service.getEmitOutput('file.ts', true, true).outputFiles[0].text;\n"
            "\t\treturn new CacheEntry(\n"
            "\t\t\tthis.ts.createSourceFile(fileName, text, this.ts.ScriptTarget.ES5),\n"
            "\t\t\tmtime\n"
            "\t\t);\n"
            "\t}\n"
            "}\n"
            "export function execute(): IMonacoDeclarationResult {\n"
            "\tconst r = run3(new DeclarationResolver(new FSProvider()));\n"
            "\tif (!r) {\n"
            "\t\tthrow new Error(`monaco.d.ts generation error - Cannot continue`);\n"
            "\t}\n"
            "\treturn r;\n"
            "}\n"
        ))
        put(self.src / 'build/lib/compilation.ts', (
            "import os from 'os';\n"
            "export function createCompile(src: string, { transpileOnly }: any) {\n"
            "\treturn input\n"
            "\t\t\t.pipe(util.loadSourcemaps());\n"
            "}\n"
            "export function compileTask(src: string, out: string, build: boolean, options: any = {}) {\n"
            "\tconst task = async () => {\n"
            "\t\t// For dev builds we can transpile with esbuild for speed and type-check with tsgo (no emit).\n"
            "\t\t// For `build`, keep the full tsb pipeline because the NLS step requires `file.sourceMap`.\n"
            "\t\tconst compile = createCompile(src, { build, emitError: true, transpileOnly: build ? false : { esbuild: true }, preserveEnglish: !!options.preserveEnglish });\n"
            "\t\tconst srcPipe = gulp.src(`${src}/**`, { base: `${src}` });\n"
            "\t\tconst generator = new MonacoGenerator(false);\n"
            "\t\tif (src === 'src') {\n"
            "\t\t\tgenerator.execute();\n"
            "\t\t}\n"
            "\t\tconst emit = util.streamToPromise(srcPipe.pipe(generator.stream).pipe(compile()).pipe(gulp.dest(out)));\n"
            "\t\tconst typecheck = spawnTsgo(compile.projectPath, { taskName: `compile-${path.basename(src)}`, noEmit: true });\n\n"
            "\t\tawait Promise.all([emit, typecheck]);\n"
            "\t};\n"
            "\ttask.taskName = `compile-${path.basename(src)}`;\n"
            "\treturn task;\n"
            "}\n"
        ))
        command('git', 'add', '.', cwd=self.src)
        command('git', '-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
                'commit', '-qm', 'add opt fixture sources', cwd=self.src)
        self.head = command('git', 'rev-parse', 'HEAD', cwd=self.src)

    def test_opt_patches_unit(self):
        self.fixture(False)
        self.setup_opt_sources()
        opt_js = str(self.helpers / 'opt_patches.cjs')
        for opt in ('draft_a', 'step1', 'draft_a+step1', 'draft_a_tsgo', 'draft_a_tsgo+step1', 'step2', 'draft_a+step2'):
            res = subprocess.run(['node', opt_js, 'apply', opt, str(self.data / opt)], cwd=self.src, text=True, capture_output=True)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertTrue((self.src / '.git/hobl_vscode_opt.json').exists())
            self.assertTrue((self.data / f'{opt}_opt.json').exists())
            res2 = subprocess.run(['node', opt_js, 'restore'], cwd=self.src, text=True, capture_output=True)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertFalse((self.src / '.git/hobl_vscode_opt.json').exists())
            self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')
        # Unknown opt must fail
        bad = subprocess.run(['node', opt_js, 'apply', 'bogus'], cwd=self.src, text=True, capture_output=True)
        self.assertNotEqual(bad.returncode, 0)
        # Drifted anchor must fail and leave checkout clean
        orig_tcu = (self.src / 'build/lib/tsconfigUtils.ts').read_text()
        put(self.src / 'build/lib/tsconfigUtils.ts', 'export const drifted = 1;\n')
        command('git', 'add', 'build/lib/tsconfigUtils.ts', cwd=self.src)
        command('git', '-c', 'user.name=Fixture', '-c', 'user.email=test@example.invalid',
                'commit', '-qm', 'drift', cwd=self.src)
        drifted = subprocess.run(['node', opt_js, 'apply', 'draft_a+step1'], cwd=self.src, text=True, capture_output=True)
        self.assertNotEqual(drifted.returncode, 0)
        self.assertFalse((self.src / '.git/hobl_vscode_opt.json').exists())
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')
        put(self.src / 'build/lib/tsconfigUtils.ts', orig_tcu)
        # Hash comparison: identical pass, 1-byte diff fails step1, sourcemap-only diff passes step2 but code diff fails step2
        put(self.src / 'out/a.js', 'export const x = 1;\n//# sourceMappingURL=data:application/json;base64,AAA\n')
        subprocess.check_call(['node', opt_js, 'hash_out', str(self.data / 'h_stock.json')], cwd=self.src)
        subprocess.check_call(['node', opt_js, 'hash_out', str(self.data / 'h_same.json')], cwd=self.src)
        subprocess.check_call(['node', opt_js, 'compare_hashes', str(self.data / 'h_stock.json'), str(self.data / 'h_same.json'), str(self.data / 'd1.json'), 'step1'], cwd=self.src)
        put(self.src / 'out/a.js', 'export const x = 1;\n//# sourceMappingURL=data:application/json;base64,BBB\n')
        subprocess.check_call(['node', opt_js, 'hash_out', str(self.data / 'h_sm.json')], cwd=self.src)
        r_s1 = subprocess.run(['node', opt_js, 'compare_hashes', str(self.data / 'h_stock.json'), str(self.data / 'h_sm.json'), str(self.data / 'd2.json'), 'step1'], cwd=self.src, capture_output=True, text=True)
        self.assertNotEqual(r_s1.returncode, 0)
        r_s2 = subprocess.run(['node', opt_js, 'compare_hashes', str(self.data / 'h_stock.json'), str(self.data / 'h_sm.json'), str(self.data / 'd3.json'), 'step2'], cwd=self.src, capture_output=True, text=True)
        self.assertEqual(r_s2.returncode, 0, r_s2.stdout + r_s2.stderr)
        put(self.src / 'out/a.js', 'export const x = 2;\n//# sourceMappingURL=data:application/json;base64,BBB\n')
        subprocess.check_call(['node', opt_js, 'hash_out', str(self.data / 'h_code.json')], cwd=self.src)
        r_s2_bad = subprocess.run(['node', opt_js, 'compare_hashes', str(self.data / 'h_stock.json'), str(self.data / 'h_code.json'), str(self.data / 'd4.json'), 'step2'], cwd=self.src, capture_output=True, text=True)
        self.assertNotEqual(r_s2_bad.returncode, 0)

    def exercise_opt_runner(self, mac):
        self.helper_source = (HELPERS / 'benchmark.cjs').read_text()
        self.fixture(mac)
        self.setup_opt_sources()
        # Extend fake npm to handle `npm run gulp monaco-typecheck`
        monaco_js = (
            "const fs = require('node:fs');\n"
            "const editor = fs.readFileSync('build/gulpfile.editor.ts', 'utf8');\n"
            "if (!editor.includes('_hoblTs6TscPath')) { console.error('SyntaxError'); process.exit(1); }\n"
            "const src = fs.readFileSync('src/vs/base/common/strings.ts', 'utf8');\n"
            "if (src.includes('__hoblMonacoNegTest')) { console.error('error TS2322: monaco-typecheck failed'); process.exit(2); }\n"
            "console.log('monaco-typecheck ok');\n"
        )
        put(self.tools / 'monaco.cjs', monaco_js)
        if mac:
            put(self.tools / 'npm', (
                '#!/bin/sh\n'
                'if [ "$1" = --version ]; then echo 11.16.0; exit 0; fi\n'
                f'if [ "$2" = gulp ] && [ "$3" = monaco-typecheck ]; then exec node "{self.tools.as_posix()}/monaco.cjs"; fi\n'
                f'exec node "{self.tools.as_posix()}/compile.cjs"\n'
            ))
        else:
            put(self.tools / 'npm.cmd', (
                '@echo off\n'
                'if "%1"=="--version" (\n'
                '  echo 11.16.0\n'
                '  exit /b 0\n'
                ')\n'
                'if "%2"=="gulp" if "%3"=="monaco-typecheck" goto :monaco\n'
                'node "%~dp0compile.cjs"\n'
                'exit /b %ERRORLEVEL%\n'
                ':monaco\n'
                'node "%~dp0monaco.cjs"\n'
                'exit /b %ERRORLEVEL%\n'
            ))
        script = self.helper_source.replace('counts.out > 1000', 'counts.out > 10').replace(REV, self.head).replace('v24.18.0', self.version)
        put(self.helpers / 'benchmark.cjs', script)

        def call_runner(loop, diag='none', opt='none', fault=''):
            args = ([self.shell, self.script.as_posix(), str(loop), 'clean', diag, opt] if mac else
                    ['pwsh', '-NoProfile', '-File', self.script, '-Loop', str(loop), '-Mode', 'clean', '-Diagnostic', diag, '-Opt', opt])
            return subprocess.run(args, env=dict(self.env, FAULT=fault), text=True, capture_output=True, timeout=60)

        # 1. Normal opt=draft_a+step1 timing loop
        r1 = call_runner(1, 'none', 'draft_a+step1')
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')
        self.assertFalse((self.src / '.git/hobl_vscode_opt.json').exists())

        # 2. verify_opt with draft_a+step1 (Stock vs Candidate SHA-256 + positive/negative tsc6 monaco check)
        r2 = call_runner(2, 'verify_opt', 'draft_a+step1')
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        diffs = list(self.data.glob('*_2_clean_*_opt_diff.json'))
        self.assertEqual(len(diffs), 1)
        diff_data = json.loads(diffs[0].read_text())
        self.assertEqual(diff_data['changedCount'], 0)
        self.assertEqual(diff_data['totalStock'], diff_data['identical'])
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')

        # 3. verify_opt with draft_a_tsgo+step1 (Stock vs Candidate SHA-256 + positive/negative tsgo monaco check + tsbuildinfo cleanup)
        r3 = call_runner(3, 'verify_opt', 'draft_a_tsgo+step1')
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        diffs3 = list(self.data.glob('*_3_clean_*_opt_diff.json'))
        self.assertEqual(len(diffs3), 1)
        diff3 = json.loads(diffs3[0].read_text())
        self.assertTrue(diff3['strictByteExact'])
        self.assertEqual(diff3['changedCount'], 0)
        self.assertEqual(diff3['extraCount'], 0)
        self.assertFalse((self.src / '.build/tsconfig.monaco.typecheck.tsbuildinfo').exists())
        self.assertFalse((self.src / 'src/tsconfig.monaco.typecheck.tsbuildinfo').exists())
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')

        # 4. Compile failure while opt=draft_a_tsgo+step1 applied MUST still restore checkout cleanly
        r4 = call_runner(4, 'none', 'draft_a_tsgo+step1', fault='missing')
        self.assertNotEqual(r4.returncode, 0)
        self.assertEqual(command('git', 'status', '--porcelain', '-uno', cwd=self.src), '')
        self.assertFalse((self.src / '.git/hobl_vscode_opt.json').exists())

        # 5. Invalid verify_opt + opt=none must fail
        r5 = call_runner(5, 'verify_opt', 'none')
        self.assertNotEqual(r5.returncode, 0)

        rows = list(csv.DictReader(self.iterations.read_text().splitlines(), delimiter='\t'))
        self.assertEqual([r['opt'] for r in rows], ['draft_a+step1', 'draft_a+step1', 'draft_a_tsgo+step1', 'draft_a_tsgo+step1', 'none'])
        self.assertEqual([r['status'] for r in rows], ['pass', 'pass', 'pass', 'fail', 'fail'])

    @unittest.skipUnless(os.name == 'nt', 'requires Windows PowerShell 7')
    def test_windows_opt_ab_and_verify(self):
        self.exercise_opt_runner(False)

    def test_mac_shell_opt_ab_and_verify(self):
        self.exercise_opt_runner(True)


if __name__ == '__main__':
    unittest.main()
