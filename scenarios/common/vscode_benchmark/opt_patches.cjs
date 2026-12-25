// Copyright (c) Microsoft. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for full license information.

// Reversible optimization patches and byte-exact output verification for VS Code 1.132.0.
// Always runs outside the measured compile window.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { stripTypeScriptTypes } = require('node:module');
const assert = require('node:assert/strict');

const VALID_OPTS = new Set([
    'none', 'draft_a', 'step1', 'draft_a+step1',
    'draft_a_tsgo', 'draft_a_tsgo+step1',
    'step2', 'draft_a+step2',
]);
const JOURNAL = path.join('.git', 'hobl_vscode_opt.json');
const MONACO_NEG_FILE = 'src/vs/base/common/strings.ts';
const MONACO_NEG_SNIPPET = '\nconst __hoblMonacoNegTest: number = "hobl-expected-type-error";\n';
const MONACO_TSBUILDINFO = path.join('.build', 'tsconfig.monaco.typecheck.tsbuildinfo');

const sha256 = value => createHash('sha256').update(value).digest('hex');
const git = (...args) => execFileSync('git', args, { encoding: 'utf8', maxBuffer: 16 << 20 }).trimEnd();

function replaceExact(content, oldText, newText, label) {
    const idx = content.indexOf(oldText);
    assert(idx !== -1, `Patch anchor not found: ${label}`);
    assert.equal(content.indexOf(oldText, idx + 1), -1, `Patch anchor not unique: ${label}`);
    return content.slice(0, idx) + newText + content.slice(idx + oldText.length);
}

function patchDraftA(src) {
    let out = replaceExact(
        src,
        "import * as fs from 'fs';\nimport { createReporter } from './lib/reporter.ts';",
        "import * as fs from 'fs';\nimport { createRequire } from 'node:module';\nimport { createReporter } from './lib/reporter.ts';",
        'gulpfile.editor.ts:import-createRequire'
    );
    out = replaceExact(
        out,
`function createTscCompileTask(watch: boolean) {
\treturn () => {
\t\treturn new Promise((resolve, reject) => {
\t\t\tconst args = ['./node_modules/.bin/tsc6', '-p', './src/tsconfig.monaco.json', '--noEmit'];
\t\t\tif (watch) {
\t\t\t\targs.push('-w');
\t\t\t}
\t\t\tconst child = cp.spawn(\`node\`, args, {
\t\t\t\tcwd: path.join(import.meta.dirname, '..'),
\t\t\t\t// stdio: [null, 'pipe', 'inherit']
\t\t\t});`,
`const _hoblRequire = createRequire(import.meta.url);
const _hoblTs6PkgPath = _hoblRequire.resolve('typescript/package.json');
const _hoblTs6Pkg = JSON.parse(fs.readFileSync(_hoblTs6PkgPath, 'utf8')) as { bin?: string | Record<string, string> };
const _hoblTs6BinRel = typeof _hoblTs6Pkg.bin === 'string'
\t? _hoblTs6Pkg.bin
\t: (_hoblTs6Pkg.bin?.tsc6 ?? _hoblTs6Pkg.bin?.tsc ?? 'bin/tsc6');
const _hoblTs6TscPath = path.join(path.dirname(_hoblTs6PkgPath), _hoblTs6BinRel);

function createTscCompileTask(watch: boolean) {
\treturn () => {
\t\treturn new Promise<void>((resolve, reject) => {
\t\t\tconst args = [_hoblTs6TscPath, '-p', './src/tsconfig.monaco.json', '--noEmit'];
\t\t\tif (watch) {
\t\t\t\targs.push('-w');
\t\t\t}
\t\t\tconst child = cp.spawn(process.execPath, args, {
\t\t\t\tcwd: path.join(import.meta.dirname, '..'),
\t\t\t\tstdio: ['ignore', 'pipe', 'pipe']
\t\t\t});
\t\t\tconst diagnostics: string[] = [];`,
        'gulpfile.editor.ts:spawn-ts6'
    );
    out = replaceExact(
        out,
`\t\t\t\t} else if (str.indexOf('Compilation complete') >= 0) {
\t\t\t\t\t// @ts-ignore
\t\t\t\t\treport.end();

\t\t\t\t} else if (str) {
\t\t\t\t\tconst match = /(.*\\(\\d+,\\d+\\): )(.*: )(.*)/.exec(str);
\t\t\t\t\tif (match) {
\t\t\t\t\t\t// trying to massage the message so that it matches the gulp-tsb error messages
\t\t\t\t\t\t// e.g. src/vs/base/common/strings.ts(663,5): error TS2322: Type '1234' is not assignable to type 'string'.
\t\t\t\t\t\tconst fullpath = path.join(root, match[1]);
\t\t\t\t\t\tconst message = match[3];
\t\t\t\t\t\treporter(fullpath + message);
\t\t\t\t\t} else {
\t\t\t\t\t\treporter(str);
\t\t\t\t\t}
\t\t\t\t}
\t\t\t});
\t\t\tchild.on('exit', resolve);
\t\t\tchild.on('error', reject);`,
`\t\t\t\t} else if (str.indexOf('Compilation complete') >= 0) {
\t\t\t\t\treport?.end();

\t\t\t\t} else if (str) {
\t\t\t\t\tconst match = /(.*\\(\\d+,\\d+\\): )(.*: )(.*)/.exec(str);
\t\t\t\t\tif (match) {
\t\t\t\t\t\t// trying to massage the message so that it matches the gulp-tsb error messages
\t\t\t\t\t\t// e.g. src/vs/base/common/strings.ts(663,5): error TS2322: Type '1234' is not assignable to type 'string'.
\t\t\t\t\t\tconst fullpath = path.join(root, match[1]);
\t\t\t\t\t\tconst message = match[3];
\t\t\t\t\t\tconst formatted = fullpath + message;
\t\t\t\t\t\tdiagnostics.push(formatted);
\t\t\t\t\t\treporter(formatted);
\t\t\t\t\t} else {
\t\t\t\t\t\tdiagnostics.push(str);
\t\t\t\t\t\treporter(str);
\t\t\t\t\t}
\t\t\t\t}
\t\t\t});
\t\t\tchild.stderr.on('data', data => {
\t\t\t\tconst str = String(data).replace(magic, '').trim();
\t\t\t\tif (str) {
\t\t\t\t\tdiagnostics.push(str);
\t\t\t\t\treporter(str);
\t\t\t\t}
\t\t\t});
\t\t\tchild.on('close', (code, signal) => {
\t\t\t\tif (code === 0) {
\t\t\t\t\tresolve();
\t\t\t\t} else {
\t\t\t\t\tconst summary = diagnostics.slice(0, 20).join('\\n');
\t\t\t\t\treject(new Error(\`monaco-typecheck failed (code=\${code ?? 'null'}, signal=\${signal ?? 'none'})\${summary ? ': ' + summary : ''}\`));
\t\t\t\t}
\t\t\t});
\t\t\tchild.on('error', reject);`,
        'gulpfile.editor.ts:stderr-and-close'
    );
    return out;
}

function patchTsconfigUtils(src) {
    return replaceExact(
        src,
        '\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, ts.sys, dirname(configFilePath), {});',
        '\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, { ...ts.sys, readDirectory: () => [] }, dirname(configFilePath), {});',
        'tsconfigUtils.ts:skip-readDirectory'
    );
}

function patchTsbIndex(src) {
    let out = replaceExact(
        src,
`\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, ts.sys, dirname(projectPath), existingOptions);
\tif (cmdLine.errors.length > 0) {
\t\tcmdLine.errors.forEach(printDiagnostic);
\t\treturn createNullCompiler();
\t}`,
`\tconst skipFileScan = Boolean(config.transpileOnly && config.transpileWithEsbuild);
\tconst parseHost: ts.ParseConfigHost = skipFileScan ? { ...ts.sys, readDirectory: () => [] } : ts.sys;
\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, parseHost, dirname(projectPath), existingOptions);
\tconst configErrors = skipFileScan ? cmdLine.errors.filter(d => d.code !== 18003) : cmdLine.errors;
\tif (configErrors.length > 0) {
\t\tconfigErrors.forEach(printDiagnostic);
\t\treturn createNullCompiler();
\t}`,
        'tsb/index.ts:skip-file-scan'
    );
    out = replaceExact(
        out,
`\tresult.src = (opts?: { cwd?: string; base?: string }) => {
\t\tlet _pos = 0;
\t\tconst _fileNames = cmdLine.fileNames.slice(0);`,
`\tresult.src = (opts?: { cwd?: string; base?: string }) => {
\t\tlet _pos = 0;
\t\tconst _fileNames = skipFileScan
\t\t\t? ts.parseJsonConfigFileContent(parsed.config, ts.sys, dirname(projectPath), existingOptions).fileNames.slice(0)
\t\t\t: cmdLine.fileNames.slice(0);`,
        'tsb/index.ts:lazy-src-fallback'
    );
    return out;
}

function patchTsbTranspiler(src) {
    return replaceExact(
        src,
`\t\t\tconst outBase = this._cmdLine.options.outDir ?? file.base;
\t\t\tconst outPath = this._outputFileNames.getOutputFileName(file.path);`,
`\t\t\tconst outBase = this._cmdLine.options.outDir ?? file.base;
\t\t\tconst rootDir = this._cmdLine.options.rootDir;
\t\t\tconst outPath = (this._cmdLine.fileNames.length === 0 && rootDir)
\t\t\t\t? path.join(outBase, path.relative(rootDir, file.path)
\t\t\t\t\t.replace(/\\.d\\.ts$/, '.js')
\t\t\t\t\t.replace(/\\.tsx?$/, '.js')
\t\t\t\t\t.replace(/\\.mts$/, '.mjs')
\t\t\t\t\t.replace(/\\.cts$/, '.cjs'))
\t\t\t\t: this._outputFileNames.getOutputFileName(file.path);`,
        'tsb/transpiler.ts:fast-output-path'
    );
}

function patchMonacoApi(src) {
    let out = replaceExact(
        src,
        "import fs from 'fs';\nimport path from 'path';",
        "import fs from 'fs';\nimport path from 'path';\nimport threads from 'node:worker_threads';",
        'monaco-api.ts:import-worker-threads'
    );
    out = replaceExact(
        out,
`\tprivate _sourceFileCache: { [moduleId: string]: CacheEntry | null };
\tprivate readonly _fsProvider: FSProvider;`,
`\tprivate _sourceFileCache: { [moduleId: string]: CacheEntry | null };
\tprivate readonly _fsProvider: FSProvider;
\tprivate _emitService?: { readonly service: ts.LanguageService; setContent(content: string): void };`,
        'monaco-api.ts:add-emitService-field'
    );
    out = replaceExact(
        out,
`\t\tconst fileContents = this._fsProvider.readFileSync(moduleId, fileName).toString();
\t\tconst fileMap: IFileMap = new Map([
\t\t\t['file.ts', fileContents]
\t\t]);
\t\tconst service = this.ts.createLanguageService(new TypeScriptLanguageServiceHost(this.ts, fileMap, {}));
\t\tconst text = service.getEmitOutput('file.ts', true, true).outputFiles[0].text;
\t\treturn new CacheEntry(
\t\t\tthis.ts.createSourceFile(fileName, text, this.ts.ScriptTarget.ES5),
\t\t\tmtime
\t\t);`,
`\t\tconst fileContents = this._fsProvider.readFileSync(moduleId, fileName).toString();
\t\tif (!this._emitService) {
\t\t\tconst fileMap: IFileMap = new Map([['file.ts', '']]);
\t\t\tlet version = 0;
\t\t\tconst host = new class extends TypeScriptLanguageServiceHost {
\t\t\t\toverride getScriptVersion(f: string): string {
\t\t\t\t\treturn fileMap.has(path.normalize(f)) ? String(version) : '1';
\t\t\t\t}
\t\t\t\toverride getProjectVersion(): string {
\t\t\t\t\treturn String(version);
\t\t\t\t}
\t\t\t}(this.ts, fileMap, {});
\t\t\tconst service = this.ts.createLanguageService(host);
\t\t\tthis._emitService = {
\t\t\t\tservice,
\t\t\t\tsetContent(content: string) {
\t\t\t\t\tfileMap.set('file.ts', content);
\t\t\t\t\tversion++;
\t\t\t\t}
\t\t\t};
\t\t}
\t\tthis._emitService.setContent(fileContents);
\t\tconst text = this._emitService.service.getEmitOutput('file.ts', true, true).outputFiles[0].text;
\t\treturn new CacheEntry(
\t\t\tthis.ts.createSourceFile(fileName, text, this.ts.ScriptTarget.ES5),
\t\t\tmtime
\t\t);`,
        'monaco-api.ts:reuse-language-service'
    );
    out = replaceExact(
        out,
`export function execute(): IMonacoDeclarationResult {
\tconst r = run3(new DeclarationResolver(new FSProvider()));
\tif (!r) {
\t\tthrow new Error(\`monaco.d.ts generation error - Cannot continue\`);
\t}
\treturn r;
}`,
`export function execute(): IMonacoDeclarationResult {
\tconst r = run3(new DeclarationResolver(new FSProvider()));
\tif (!r) {
\t\tthrow new Error(\`monaco.d.ts generation error - Cannot continue\`);
\t}
\treturn r;
}

if (!threads.isMainThread && (threads.workerData as { hoblMonacoCheck?: boolean } | undefined)?.hoblMonacoCheck) {
\ttry {
\t\tconst startTime = Date.now();
\t\tconst result = execute();
\t\tif (!result.isTheSame) {
\t\t\tfs.writeFileSync(result.filePath, result.content);
\t\t\tfs.writeFileSync(path.join(SRC, 'vs/editor/common/standalone/standaloneEnums.ts'), result.enums);
\t\t\tfancyLog(ansiColors.cyan('[monaco.d.ts]'), \`monaco.d.ts is changed - total time took \${Date.now() - startTime} ms\`);
\t\t\tthreads.parentPort!.postMessage({ ok: false, error: 'monaco.d.ts is no longer up to date. Please run gulp watch and commit the new file.' });
\t\t} else {
\t\t\tthreads.parentPort!.postMessage({ ok: true });
\t\t}
\t} catch (err) {
\t\tthreads.parentPort!.postMessage({ ok: false, error: err instanceof Error ? err.message : String(err) });
\t}
}`,
        'monaco-api.ts:worker-entrypoint'
    );
    return out;
}

function patchCompilationStep1(src) {
    let out = replaceExact(
        src,
        "import os from 'os';",
        "import os from 'os';\nimport threads from 'node:worker_threads';",
        'compilation.ts:import-worker-threads'
    );
    out = replaceExact(
        out,
        '\t\t\t.pipe(util.loadSourcemaps())',
        '\t\t\t.pipe(util.$if(!transpileOnly, util.loadSourcemaps()))',
        'compilation.ts:skip-loadSourcemaps-transpileOnly'
    );
    out = replaceExact(
        out,
`\t\t// For dev builds we can transpile with esbuild for speed and type-check with tsgo (no emit).
\t\t// For \`build\`, keep the full tsb pipeline because the NLS step requires \`file.sourceMap\`.
\t\tconst compile = createCompile(src, { build, emitError: true, transpileOnly: build ? false : { esbuild: true }, preserveEnglish: !!options.preserveEnglish });
\t\tconst srcPipe = gulp.src(\`\${src}/**\`, { base: \`\${src}\` });
\t\tconst generator = new MonacoGenerator(false);
\t\tif (src === 'src') {
\t\t\tgenerator.execute();
\t\t}`,
`\t\tconst projectPath = path.join(import.meta.dirname, '../../', src, 'tsconfig.json');
\t\tconst typecheck = spawnTsgo(projectPath, { taskName: \`compile-\${path.basename(src)}\`, noEmit: true });

\t\tconst monacoCheck: Promise<void> = src === 'src'
\t\t\t? new Promise<void>((resolve, reject) => {
\t\t\t\tconst worker = new threads.Worker(new URL('./monaco-api.ts', import.meta.url), {
\t\t\t\t\tworkerData: { hoblMonacoCheck: true },
\t\t\t\t\texecArgv: process.execArgv.filter(arg => arg === '--experimental-strip-types')
\t\t\t\t});
\t\t\t\tlet settled = false;
\t\t\t\tworker.once('message', (msg: { ok: boolean; error?: string }) => {
\t\t\t\t\tsettled = true;
\t\t\t\t\tvoid worker.terminate();
\t\t\t\t\tif (msg.ok) { resolve(); } else { reject(new Error(msg.error || 'monaco.d.ts check failed')); }
\t\t\t\t});
\t\t\t\tworker.once('error', err => { if (!settled) { settled = true; reject(err); } });
\t\t\t\tworker.once('exit', code => {
\t\t\t\t\tif (!settled) { settled = true; reject(new Error(\`monaco.d.ts worker exited with code \${code}\`)); }
\t\t\t\t});
\t\t\t})
\t\t\t: Promise.resolve();

\t\t// For dev builds we can transpile with esbuild for speed and type-check with tsgo (no emit).
\t\t// For \`build\`, keep the full tsb pipeline because the NLS step requires \`file.sourceMap\`.
\t\tconst compile = createCompile(src, { build, emitError: true, transpileOnly: build ? false : { esbuild: true }, preserveEnglish: !!options.preserveEnglish });
\t\tconst srcPipe = gulp.src(\`\${src}/**\`, { base: \`\${src}\` });
\t\tconst generator = { stream: es.through() };`,
        'compilation.ts:early-tsgo-and-monaco-worker'
    );
    out = replaceExact(
        out,
`\t\tconst typecheck = spawnTsgo(compile.projectPath, { taskName: \`compile-\${path.basename(src)}\`, noEmit: true });

\t\tawait Promise.all([emit, typecheck]);`,
`\t\tawait Promise.all([emit, typecheck, monacoCheck]);`,
        'compilation.ts:await-all-three'
    );
    return out;
}

function patchCompilationStep2(src) {
    let out = patchCompilationStep1(src);
    out = replaceExact(
        out,
        "import threads from 'node:worker_threads';",
        "import threads from 'node:worker_threads';\nimport { pathToFileURL } from 'node:url';\nimport esbuild from 'esbuild';\nimport { getTargetStringFromTsConfig } from './tsconfigUtils.ts';",
        'compilation.ts:step2-imports'
    );
    out = replaceExact(
        out,
`\t\t// For dev builds we can transpile with esbuild for speed and type-check with tsgo (no emit).
\t\t// For \`build\`, keep the full tsb pipeline because the NLS step requires \`file.sourceMap\`.
\t\tconst compile = createCompile(src, { build, emitError: true, transpileOnly: build ? false : { esbuild: true }, preserveEnglish: !!options.preserveEnglish });
\t\tconst srcPipe = gulp.src(\`\${src}/**\`, { base: \`\${src}\` });
\t\tconst generator = { stream: es.through() };`,
`\t\tif (!build) {
\t\t\tconst emit = _hoblBatchEmitDev(src, out, projectPath);
\t\t\tawait Promise.all([emit, typecheck, monacoCheck]);
\t\t\treturn;
\t\t}
\t\t// For \`build\`, keep the full tsb pipeline because the NLS step requires \`file.sourceMap\`.
\t\tconst compile = createCompile(src, { build, emitError: true, transpileOnly: false, preserveEnglish: !!options.preserveEnglish });
\t\tconst srcPipe = gulp.src(\`\${src}/**\`, { base: \`\${src}\` });
\t\tconst generator = { stream: es.through() };`,
        'compilation.ts:step2-dev-branch'
    );
    out = replaceExact(
        out,
        '\ttask.taskName = `compile-${path.basename(src)}`;\n\treturn task;\n}',
`\ttask.taskName = \`compile-\${path.basename(src)}\`;
\treturn task;
}

const _hoblUtf8Bom = Buffer.from([0xef, 0xbb, 0xbf]);

async function _hoblBatchEmitDev(src: string, out: string, projectPath: string): Promise<void> {
\tconst endStream = reporter.end(true);
\tconst srcRoot = path.resolve(src);
\tconst outRoot = path.resolve(out);
\tconst tsFiles: string[] = [];
\tconst assetFiles: string[] = [];
\tconst dirsToMake = new Set<string>();

\tfunction walk(dir: string): void {
\t\tfor (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
\t\t\tif (entry.name.startsWith('.')) {
\t\t\t\tcontinue;
\t\t\t}
\t\t\tconst full = path.join(dir, entry.name);
\t\t\tif (entry.isDirectory()) {
\t\t\t\twalk(full);
\t\t\t} else if (entry.isFile()) {
\t\t\t\tif (full.endsWith('.ts')) {
\t\t\t\t\tif (!full.endsWith('.d.ts')) {
\t\t\t\t\t\ttsFiles.push(full);
\t\t\t\t\t}
\t\t\t\t} else {
\t\t\t\t\tassetFiles.push(full);
\t\t\t\t\tdirsToMake.add(path.dirname(path.join(outRoot, path.relative(srcRoot, full))));
\t\t\t\t}
\t\t\t}
\t\t}
\t}
\twalk(srcRoot);

\tconst parsed = ts.readConfigFile(projectPath, ts.sys.readFile);
\tif (parsed.error) {
\t\tthrow new Error(ts.flattenDiagnosticMessageText(parsed.error.messageText, '\\n'));
\t}
\tconst overrideOptions = { ...getTypeScriptCompilerOptions(src), inlineSources: false, inlineSourceMap: true };
\tconst cmdLine = ts.parseJsonConfigFileContent(parsed.config, { ...ts.sys, readDirectory: () => [] }, path.dirname(projectPath), overrideOptions);
\tconst target = getTargetStringFromTsConfig(projectPath);

\tconst esbuildJob = esbuild.build({
\t\tentryPoints: tsFiles,
\t\toutdir: outRoot,
\t\toutbase: srcRoot,
\t\tbundle: false,
\t\tformat: 'esm',
\t\tplatform: 'neutral',
\t\ttarget: [target],
\t\tsourcemap: 'inline',
\t\ttsconfigRaw: JSON.stringify({ compilerOptions: { ...cmdLine.options, module: undefined } }),
\t\tsupported: {
\t\t\t'class-static-blocks': false,
\t\t\t'dynamic-import': true,
\t\t\t'class-field': true
\t\t},
\t\tlogLevel: 'warning',
\t\tlogOverride: {
\t\t\t'unsupported-require-call': 'silent'
\t\t}
\t});

\tconst copyJob = (async () => {
\t\tfor (const d of dirsToMake) {
\t\t\tfs.mkdirSync(d, { recursive: true });
\t\t}
\t\tlet cursor = 0;
\t\tconst concurrency = Math.min(32, Math.max(1, assetFiles.length));
\t\tconst workers = Array.from({ length: concurrency }, async () => {
\t\t\twhile (cursor < assetFiles.length) {
\t\t\t\tconst srcPath = assetFiles[cursor++];
\t\t\t\tconst destPath = path.join(outRoot, path.relative(srcRoot, srcPath));
\t\t\t\tconst isUtf8Test = /(\\/|\\\\)test(\\/|\\\\).*utf8/.test(srcPath);
\t\t\t\tconst isRuntimeJs = srcPath.endsWith('.js') && !srcPath.includes('fixtures');
\t\t\t\tlet buf: Buffer = await fs.promises.readFile(srcPath);
\t\t\t\tconst hasBom = buf.length >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf;
\t\t\t\t// Match vinyl-fs gulp.src() default removeBOM:true followed by $if(isUtf8Test, bom()).
\t\t\t\tif (hasBom && !isUtf8Test) {
\t\t\t\t\tbuf = buf.subarray(3);
\t\t\t\t} else if (!hasBom && isUtf8Test) {
\t\t\t\t\tbuf = Buffer.concat([_hoblUtf8Bom, buf]);
\t\t\t\t}
\t\t\t\tif (isRuntimeJs) {
\t\t\t\t\tbuf = Buffer.concat([buf, Buffer.from(\`\\n//# sourceURL=\${pathToFileURL(srcPath)}\`)]);
\t\t\t\t}
\t\t\t\tawait fs.promises.writeFile(destPath, buf);
\t\t\t}
\t\t});
\t\tawait Promise.all(workers);
\t})();

\tawait Promise.all([esbuildJob, copyJob]);
\tawait new Promise<void>((resolve, reject) => {
\t\tendStream.on('error', reject);
\t\tendStream.on('end', () => resolve());
\t\tendStream.end();
\t});
}`,
        'compilation.ts:step2-batch-emit-impl'
    );
    return out;
}

function patchTsgoBuildInfo(src) {
    let out = replaceExact(
        src,
        "import * as path from 'path';",
        "import * as fs from 'fs';\nimport * as path from 'path';",
        'tsgo.ts:import-fs'
    );
    out = replaceExact(
        out,
        'export function spawnTsgo(projectPath: string, config: { taskName: string; noEmit?: boolean }, onComplete?: () => Promise<void> | void): Promise<void> {',
        'export function spawnTsgo(projectPath: string, config: { taskName: string; noEmit?: boolean; tsBuildInfoFile?: string }, onComplete?: () => Promise<void> | void): Promise<void> {',
        'tsgo.ts:config-tsBuildInfoFile'
    );
    out = replaceExact(
        out,
`\tif (config.noEmit) {
\t\targs.push('--noEmit');
\t} else {`,
`\tif (config.noEmit) {
\t\targs.push('--noEmit');
\t\tif (config.tsBuildInfoFile) {
\t\t\tfs.mkdirSync(path.dirname(config.tsBuildInfoFile), { recursive: true });
\t\t\targs.push('--tsBuildInfoFile', config.tsBuildInfoFile);
\t\t}
\t} else {`,
        'tsgo.ts:pass-tsBuildInfoFile'
    );
    out = replaceExact(
        out,
        "\t\tchild.on('exit', code => {",
        "\t\tchild.on('close', code => {",
        'tsgo.ts:wait-close-flush'
    );
    return out;
}

function patchDraftATsgo(src) {
    let out = replaceExact(
        src,
        "import * as fs from 'fs';\nimport { createReporter } from './lib/reporter.ts';",
        "import * as fs from 'fs';\nimport { createReporter } from './lib/reporter.ts';\nimport { spawnTsgo } from './lib/tsgo.ts';",
        'gulpfile.editor.ts:import-spawnTsgo'
    );
    out = replaceExact(
        out,
        "export const monacoTypecheckTask = task.define('monaco-typecheck', createTscCompileTask(false));",
`export const monacoTypecheckTask = task.define('monaco-typecheck', () =>
\tspawnTsgo(path.join(root, 'src', 'tsconfig.monaco.json'), {
\t\ttaskName: 'monaco-typecheck',
\t\tnoEmit: true,
\t\ttsBuildInfoFile: path.join(root, '.build', 'tsconfig.monaco.typecheck.tsbuildinfo'),
\t})
);`,
        'gulpfile.editor.ts:monaco-spawnTsgo'
    );
    return out;
}

function getPatchSpecs(opt) {
    assert(VALID_OPTS.has(opt), `Unsupported opt value: ${opt}`);
    const parts = new Set(opt.split('+'));
    const specs = [];
    if (parts.has('draft_a')) {
        specs.push({ file: 'build/gulpfile.editor.ts', transform: patchDraftA, name: 'draft_a:gulpfile.editor.ts' });
    } else if (parts.has('draft_a_tsgo')) {
        specs.push(
            { file: 'build/lib/tsgo.ts', transform: patchTsgoBuildInfo, name: 'draft_a_tsgo:tsgo.ts' },
            { file: 'build/gulpfile.editor.ts', transform: patchDraftATsgo, name: 'draft_a_tsgo:gulpfile.editor.ts' }
        );
    }
    if (parts.has('step2')) {
        specs.push(
            { file: 'build/lib/tsconfigUtils.ts', transform: patchTsconfigUtils, name: 'step1:tsconfigUtils.ts' },
            { file: 'build/lib/tsb/index.ts', transform: patchTsbIndex, name: 'step1:tsb/index.ts' },
            { file: 'build/lib/tsb/transpiler.ts', transform: patchTsbTranspiler, name: 'step1:tsb/transpiler.ts' },
            { file: 'build/lib/monaco-api.ts', transform: patchMonacoApi, name: 'step1:monaco-api.ts' },
            { file: 'build/lib/compilation.ts', transform: patchCompilationStep2, name: 'step2:compilation.ts' }
        );
    } else if (parts.has('step1')) {
        specs.push(
            { file: 'build/lib/tsconfigUtils.ts', transform: patchTsconfigUtils, name: 'step1:tsconfigUtils.ts' },
            { file: 'build/lib/tsb/index.ts', transform: patchTsbIndex, name: 'step1:tsb/index.ts' },
            { file: 'build/lib/tsb/transpiler.ts', transform: patchTsbTranspiler, name: 'step1:tsb/transpiler.ts' },
            { file: 'build/lib/monaco-api.ts', transform: patchMonacoApi, name: 'step1:monaco-api.ts' },
            { file: 'build/lib/compilation.ts', transform: patchCompilationStep1, name: 'step1:compilation.ts' }
        );
    }
    return specs;
}

function restore() {
    if (!fs.existsSync(JOURNAL)) {
        return;
    }
    const record = JSON.parse(fs.readFileSync(JOURNAL, 'utf8'));
    assert(record && Array.isArray(record.files) && record.files.length > 0, 'Corrupt opt patch journal');
    for (const item of record.files) {
        if (typeof item.originalBase64 === 'string') {
            fs.writeFileSync(item.file, Buffer.from(item.originalBase64, 'base64'));
        } else {
            git('checkout', '--', item.file);
        }
        const current = sha256(fs.readFileSync(item.file));
        assert.equal(current, item.originalSha256, `Restore hash mismatch for ${item.file}`);
    }
    fs.rmSync(JOURNAL, { force: true });
    const status = git('status', '--porcelain', '--untracked-files=no');
    assert.equal(status, '', `Checkout still dirty after opt restore: ${status}`);
    console.log(`opt restore verified: ${record.opt} (${record.files.length} files restored cleanly)`);
}

function apply(opt, prefix, skipSyntaxCheck = false) {
    assert(VALID_OPTS.has(opt), `Unsupported opt value: ${opt}`);
    if (opt === 'none') {
        return;
    }
    assert(!fs.existsSync(JOURNAL), 'Pending opt patch journal exists; call restore first');
    const status = git('status', '--porcelain', '--untracked-files=no');
    assert.equal(status, '', `Refusing to apply opt=${opt} on dirty tracked checkout`);

    const specs = getPatchSpecs(opt);
    const prepared = specs.map(spec => {
        const rawBuf = fs.readFileSync(spec.file);
        const rawText = rawBuf.toString('utf8');
        const usesCrlf = rawText.includes('\r\n');
        const normalized = usesCrlf ? rawText.replace(/\r\n/g, '\n') : rawText;
        const patchedNorm = spec.transform(normalized);
        assert.notEqual(patchedNorm, normalized, `Patch produced no changes: ${spec.name}`);
        const patchedText = usesCrlf ? patchedNorm.replace(/\n/g, '\r\n') : patchedNorm;
        const patchedBuf = Buffer.from(patchedText, 'utf8');
        return {
            file: spec.file,
            name: spec.name,
            originalSha256: sha256(rawBuf),
            originalBase64: rawBuf.toString('base64'),
            patchedSha256: sha256(patchedBuf),
            patchedBuf,
        };
    });

    // Write-ahead journal with exact original bytes before modifying any tracked file.
    const journalData = {
        opt,
        appliedAt: new Date().toISOString(),
        files: prepared.map(({ file, name, originalSha256, originalBase64, patchedSha256 }) => ({
            file, name, originalSha256, originalBase64, patchedSha256
        })),
    };
    const reportData = {
        opt,
        appliedAt: journalData.appliedAt,
        files: prepared.map(({ file, name, originalSha256, patchedSha256 }) => ({
            file, name, originalSha256, patchedSha256
        })),
    };
    fs.writeFileSync(JOURNAL, JSON.stringify(journalData));

    try {
        for (const item of prepared) {
            fs.writeFileSync(item.file, item.patchedBuf);
            if (!skipSyntaxCheck) {
                let stripped;
                try {
                    stripped = stripTypeScriptTypes(item.patchedBuf.toString('utf8'), { mode: 'strip' });
                } catch (stripErr) {
                    throw new Error(`TypeScript strip check failed for ${item.file}: ${stripErr.message}`);
                }
                const check = spawnSync(process.execPath, ['--input-type=module', '--check'], {
                    input: stripped,
                    encoding: 'utf8',
                });
                if (check.status !== 0) {
                    throw new Error(`Syntax check failed for ${item.file}: ${(check.stderr || check.stdout || '').trim()}`);
                }
            }
        }
        if (prefix) {
            fs.writeFileSync(`${prefix}_opt.json`, JSON.stringify(reportData, null, 2));
        }
        console.log(`opt applied: ${opt} (${prepared.map(p => p.name).join(', ')})`);
    } catch (err) {
        try { restore(); } catch (restoreErr) { console.error('Rollback failed:', restoreErr.message); }
        throw err;
    }
}

function stripInlineSourceMap(buf) {
    const text = buf.toString('utf8');
    return text.replace(/\r?\n\/\/# sourceMappingURL=data:[^\r\n]*\r?\n?$/, '\n');
}

function hashOut(outJsonPath) {
    const hashes = {};
    assert(fs.existsSync('out') && fs.statSync('out').isDirectory(), 'Missing out/ directory for hashing');
    for (const entry of fs.readdirSync('out', { recursive: true, withFileTypes: true })) {
        if (!entry.isFile()) continue;
        const full = path.join(entry.parentPath, entry.name);
        const rel = path.relative('out', full).replace(/\\/g, '/');
        const buf = fs.readFileSync(full);
        const fullHash = sha256(buf);
        const codeHash = rel.endsWith('.js') ? sha256(stripInlineSourceMap(buf)) : fullHash;
        hashes[rel] = [buf.length, fullHash, codeHash];
    }
    const keys = Object.keys(hashes).sort();
    const ordered = {};
    for (const k of keys) ordered[k] = hashes[k];
    fs.writeFileSync(outJsonPath, JSON.stringify({ count: keys.length, files: ordered }));
    console.log(`hash_out: hashed ${keys.length} files into ${outJsonPath}`);
}

function compareHashes(stockJsonPath, optJsonPath, diffJsonPath, opt) {
    assert(VALID_OPTS.has(opt), `Unsupported opt value: ${opt}`);
    const stock = JSON.parse(fs.readFileSync(stockJsonPath, 'utf8')).files;
    const candidate = JSON.parse(fs.readFileSync(optJsonPath, 'utf8')).files;
    const stockKeys = Object.keys(stock);
    const optKeys = Object.keys(candidate);
    const missing = stockKeys.filter(k => !(k in candidate));
    const extra = optKeys.filter(k => !(k in stock));
    const changed = [];
    const codeChanged = [];
    let identical = 0;
    let codeIdentical = 0;

    for (const k of stockKeys) {
        if (!(k in candidate)) continue;
        const [sSize, sFull, sCode] = stock[k];
        const [oSize, oFull, oCode] = candidate[k];
        if (sFull === oFull) {
            identical++;
            codeIdentical++;
        } else {
            changed.push({ file: k, stockSize: sSize, optSize: oSize, stockSha256: sFull, optSha256: oFull });
            if (sCode === oCode) {
                codeIdentical++;
            } else {
                codeChanged.push({ file: k, stockSize: sSize, optSize: oSize });
            }
        }
    }

    const strictByteExact = !new Set(opt.split('+')).has('step2');
    const summary = {
        opt,
        strictByteExact,
        totalStock: stockKeys.length,
        totalOpt: optKeys.length,
        identical,
        codeIdentical,
        missingCount: missing.length,
        extraCount: extra.length,
        changedCount: changed.length,
        codeChangedCount: codeChanged.length,
        missing: missing.slice(0, 50),
        extra: extra.slice(0, 50),
        changed: changed.slice(0, 50),
        codeChanged: codeChanged.slice(0, 50),
    };
    fs.writeFileSync(diffJsonPath, JSON.stringify(summary, null, 2));
    console.log(
        `compare_hashes (${opt}): stock=${summary.totalStock} opt=${summary.totalOpt} ` +
        `byteIdentical=${identical} codeIdentical=${codeIdentical} ` +
        `missing=${missing.length} extra=${extra.length} changed=${changed.length} codeChanged=${codeChanged.length}`
    );

    assert.equal(missing.length, 0, `Missing ${missing.length} out/ files under opt=${opt}`);
    assert.equal(extra.length, 0, `Unexpected ${extra.length} extra out/ files under opt=${opt}`);
    assert.equal(stockKeys.length, optKeys.length, 'out/ file count mismatch');
    if (strictByteExact) {
        assert.equal(changed.length, 0, `Expected 100% byte-identical out/ for opt=${opt}, found ${changed.length} diffs`);
    } else {
        assert.equal(codeChanged.length, 0, `Expected 100% code-identical JS body for opt=${opt}, found ${codeChanged.length} diffs`);
    }
}

function verifyMonaco(prefix, optVariant = 'draft_a') {
    assert(!fs.existsSync(JOURNAL), 'verify_monaco expects clean checkout before applying monaco patch');
    const parts = new Set(String(optVariant || 'draft_a').split('+'));
    const monacoOpt = parts.has('draft_a_tsgo') ? 'draft_a_tsgo' : 'draft_a';
    // monacoTypecheckTask is exported by build/gulpfile.editor.ts and composed into `compile`,
    // rather than registered as a standalone top-level gulp CLI task. Import and await it directly.
    const runMonacoTask = logPath => {
        const inline = "import { monacoTypecheckTask } from './build/gulpfile.editor.ts'; await monacoTypecheckTask();";
        const res = spawnSync(
            process.execPath,
            ['--experimental-strip-types', '--input-type=module', '-e', inline],
            { encoding: 'utf8', maxBuffer: 16 << 20 }
        );
        const combined = `${res.stdout || ''}\n${res.stderr || ''}`;
        fs.writeFileSync(logPath, combined, 'utf8');
        return { status: res.status, combined };
    };

    let negApplied = false;
    try {
        apply(monacoOpt, '');
        const pos = runMonacoTask(`${prefix}_monaco_pos.log`);
        console.log(`verify_monaco (${monacoOpt}) positive exit=${pos.status}`);
        assert.equal(pos.status, 0, `${monacoOpt} positive monaco-typecheck failed (rc=${pos.status})`);
        assert(!/SyntaxError/i.test(pos.combined), `${monacoOpt} positive run still hit SyntaxError`);

        fs.appendFileSync(MONACO_NEG_FILE, MONACO_NEG_SNIPPET);
        negApplied = true;
        const neg = runMonacoTask(`${prefix}_monaco_neg.log`);
        console.log(`verify_monaco (${monacoOpt}) negative exit=${neg.status}`);
        assert.notEqual(neg.status, 0, `${monacoOpt} negative monaco-typecheck must fail non-zero on injected type error`);
        assert(/TS2322|monaco-typecheck failed|tsgo exited with code/i.test(neg.combined), `${monacoOpt} negative run missing expected diagnostic`);
    } finally {
        if (negApplied) {
            const cur = fs.readFileSync(MONACO_NEG_FILE, 'utf8');
            if (cur.endsWith(MONACO_NEG_SNIPPET)) {
                fs.truncateSync(MONACO_NEG_FILE, Buffer.byteLength(cur) - Buffer.byteLength(MONACO_NEG_SNIPPET));
            } else {
                git('checkout', '--', MONACO_NEG_FILE);
            }
        }
        fs.rmSync(MONACO_TSBUILDINFO, { force: true });
        restore();
    }
    const status = git('status', '--porcelain', '--untracked-files=no');
    assert.equal(status, '', `Dirty checkout after verify_monaco: ${status}`);
    console.log(`verify_monaco (${monacoOpt}) passed (positive exit=0, negative non-zero propagated, checkout clean)`);
}

if (require.main === module) {
    const [action, ...rest] = process.argv.slice(2);
    switch (action) {
        case 'apply':
            apply(rest[0], rest[1] || '', rest[2] === '--no-syntax-check');
            break;
        case 'restore':
            restore();
            break;
        case 'hash_out':
            hashOut(rest[0]);
            break;
        case 'compare_hashes':
            compareHashes(rest[0], rest[1], rest[2], rest[3]);
            break;
        case 'verify_monaco':
            verifyMonaco(rest[0], rest[1]);
            break;
        default:
            throw new Error(`Unknown opt_patches action: ${action}`);
    }
}

module.exports = { VALID_OPTS, getPatchSpecs, apply, restore, hashOut, compareHashes, verifyMonaco };
