// Copyright (c) Microsoft. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for full license information.

// Run from the dedicated VS Code checkout, outside the measured command.
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { stripVTControlCharacters } = require('node:util');
const { gzipSync } = require('node:zlib');
const assert = require('node:assert/strict');

const revision = 'df53daabb18cd157bdb08c7f01c34df936cf12f4';
const [action, prefix, mode, arch, npmVersion, extraPhase] = process.argv.slice(2);
const git = (...args) => execFileSync('git', args, { encoding: 'utf8', maxBuffer: 16 << 20 }).trimEnd();
const sha256 = value => createHash('sha256').update(value).digest('hex');
const read = file => fs.readFileSync(file, 'utf8');
const save = (name, value) => fs.writeFileSync(`${prefix}_${name}.json`, JSON.stringify(value, null, 2));
const editFile = 'src/vs/base/common/strings.ts';
const edit = '\nexport const hoblBenchmarkEdit = "hobl-fixed-edit";\n';
const plugin = 'extensions/copilot/node_modules/@vscode/copilot-typescript-server-plugin';
const codicon = 'src/vs/base/browser/ui/codicons/codicon/codicon.ttf';
const entries = [
    'out/main.js', 'out/vs/base/common/strings.js', 'extensions/git/out/main.js', 'extensions/out/webServer.js',
    'extensions/copilot/dist/extension.js', 'extensions/copilot/dist/web.js',
    'extensions/copilot/.vscode/extensions/test-extension/dist/simulation-extension.js',
    `${plugin}/dist/main.js`, codicon,
];

function checkSource() {
    const head = git('rev-parse', 'HEAD');
    const status = git('status', '--porcelain', '--untracked-files=no');
    console.log(`git HEAD=${head} tracked status=${status || 'clean'}`);
    assert.equal(head, revision, 'Expected VS Code 1.132.0');
    assert.equal(status, '', 'Tracked checkout is dirty');
}

function nativeTools() {
    const platform = `${process.platform}-${process.arch}`;
    const packages = [
        `node_modules/@typescript/typescript-${platform}`,
        `build/node_modules/@esbuild/${platform}`,
        `extensions/copilot/node_modules/@esbuild/${platform}`,
    ];
    for (const dir of packages) {
        const pkg = JSON.parse(read(`${dir}/package.json`));
        const binary = fs.readdirSync(dir, { recursive: true })
            .find(file => /^(tsc|tsgo|esbuild)(\.exe)?$/.test(path.basename(file)));
        assert(binary, `Missing native executable in ${dir}`);
        const header = Buffer.alloc(4096);
        const fd = fs.openSync(`${dir}/${binary}`, 'r');
        try { fs.readSync(fd, header); } finally { fs.closeSync(fd); }
        // The pinned npm platform packages contain thin PE / Mach-O binaries.
        if (process.platform === 'win32') {
            assert.equal(header.readUInt16LE(0), 0x5a4d);
            assert.equal(header.readUInt16LE(header.readUInt32LE(0x3c) + 4), process.arch === 'arm64' ? 0xaa64 : 0x8664);
        } else {
            assert.equal(header.readUInt32LE(0), 0xfeedfacf);
            assert.equal(header.readUInt32LE(4), process.arch === 'arm64' ? 0x100000c : 0x1000007);
        }
        console.log(`native ${dir}/${binary} ${pkg.version} ${process.arch}`);
    }
}

// Full metadata for the first iteration catches writes *inside* dependency
// trees, including paths Git collapses to node_modules/. Never follow symlinks.
function inventory(label) {
    if (!/^.*_1_(clean|incremental)_/.test(path.basename(prefix))) return;
    const files = {};
    function walk(base) {
        for (const entry of fs.readdirSync(base || '.', { withFileTypes: true })) {
            if (entry.name === '.git') continue;
            const file = base ? `${base}/${entry.name}` : entry.name;
            if (entry.isDirectory()) {
                files[`${file}/`] = null;
                walk(file);
            } else {
                const info = fs.lstatSync(file);
                files[file] = [info.size, info.mtimeMs, info.ctimeMs];
            }
        }
    }
    walk('');
    console.log(`inventory ${label}: ${Object.keys(files).length} paths`);
    fs.writeFileSync(`${prefix}_${label}_files.json.gz`, gzipSync(JSON.stringify(files), { level: 1 }));
}

function dependencies() {
    const locks = git('ls-files', '-z', '*package-lock.json').split('\0').filter(Boolean);
    const inventory = {};
    for (const file of locks) {
        const base = path.dirname(file);
        const text = read(file).replace(/\r\n/g, '\n');
        const lock = JSON.parse(text).packages;
        const item = inventory[file] = { sha256: sha256(text) };
        const installed = path.join(base, 'node_modules', '.package-lock.json');
        if (!lock || !fs.existsSync(installed)) continue;
        const packages = JSON.parse(read(installed)).packages;
        item.installed = Object.keys(packages).length;
        item.missing = Object.keys(lock).filter(key => key && !packages[key]);
        item.extra = Object.keys(packages).filter(key => !lock[key]);
        item.drift = [];
        item.pruned = [];
        const watcher = `node_modules/@parcel/watcher-${process.platform}-${process.arch}`;
        if (lock[watcher]) item.watcherPrebuildPresent = fs.existsSync(path.join(base, watcher, 'package.json'));
        for (const [key, pkg] of Object.entries(packages)) {
            if (pkg.link) continue;
            const manifest = path.join(base, key, 'package.json');
            const actual = fs.existsSync(manifest) ? JSON.parse(read(manifest)).version : null;
            // VS Code's postinstall removes optional @parcel/watcher prebuilds
            // after npm writes its hidden lock. keytar is a local linked mock
            // whose lock also contains a versionless, extraneous placeholder.
            if (actual === null && ((key === watcher && lock[key]?.optional && lock[key].version === pkg.version) ||
                (key === 'node_modules/packageMocks/keytar' && lock[key]?.extraneous && !pkg.version))) {
                item.pruned.push(key);
                continue;
            }
            if (pkg.version !== actual || (lock[key] && lock[key].version !== actual)) {
                item.drift.push({ key, locked: lock[key]?.version, installed: pkg.version, actual });
            }
        }
    }
    const header = read('node_modules/@vscode/spdlog/deps/spdlog/include/spdlog/fmt/bundled/core.h');
    const spdlog = {
        version: JSON.parse(read('node_modules/@vscode/spdlog/package.json')).version,
        sha256: sha256(header),
        defines: header.match(/^#\s*define FMT_CONSTEVAL[^\r\n]*/gm),
    };
    const installed = Object.values(inventory).filter(item => item.installed !== undefined);
    const lockHash = sha256(Object.entries(inventory).map(([file, item]) => `${file}:${item.sha256}`).join('\n'));
    console.log(`locks=${locks.length} sha256=${lockHash} installed trees=${installed.length} spdlog=${JSON.stringify(spdlog)}`);
    save('dependencies', { lockHash, spdlog, inventory });
    for (const file of ['package-lock.json', 'build/package-lock.json', 'extensions/copilot/package-lock.json']) {
        assert(inventory[file]?.installed, `Missing installed dependencies for ${file}`);
    }
    if (process.platform === 'darwin') {
        assert(spdlog.defines?.some(line => /constexpr/.test(line)), 'Missing spdlog compatibility patch');
    }
    assert(!installed.some(item => item.drift.length), 'Installed package versions differ; see dependencies audit');
}

// Ignore directories are collapsed by Git. Look inside installed trees only for
// generated outputs, not dependency-owned dist/out folders or shipped build info.
function artifacts() {
    const ignored = git('ls-files', '--others', '--ignored', '--exclude-standard', '--directory', '-z')
        .split('\0').filter(Boolean).map(file => file.replace(/\/$/, ''));
    // typescript-language-features/web emits to ../../out, not its own out/.
    const targets = new Set(['out', '.build', 'extensions/out', codicon, plugin]);
    for (const file of ignored) {
        if (/(^|\/)node_modules$/.test(file)) {
            targets.add(`${file}/.cache`);
            targets.add(`${file}/.vite`);
        } else if (/(^|\/)(\.cache|\.tmp|\.build)$|\.tsbuildinfo$/.test(file) ||
            /^(?:\.vscode\/)?extensions\/.*\/(?:out|dist|[\w-]+-out|media\/[\w.-]+\.(?:js|ttf|css))$/.test(file)) {
            targets.add(file);
        }
    }
    return { ignored, targets: [...targets].filter(file => fs.lstatSync(file, { throwIfNoEntry: false })) };
}

function prepare() {
    console.log(`node=${process.execPath} ${process.version} process.arch=${process.arch} native=${arch} npm=${npmVersion}`);
    assert.equal(process.version, 'v24.18.0');
    assert.equal(npmVersion, '11.16.0');
    assert(['arm64', 'x64'].includes(arch) && process.arch === arch, 'Non-native Node architecture');
    checkSource();
    dependencies();
    nativeTools();
    const before = artifacts();
    save('before', before);
    for (const file of before.targets) {
        // Never follow a junction/symlink into a shared dependency store.
        const parent = path.dirname(file);
        assert.equal(path.relative(fs.realpathSync(parent), path.resolve(parent)), '', `Linked parent: ${file}`);
        fs.rmSync(file, { recursive: true, force: true });
    }
    const cleaned = artifacts();
    save('clean', cleaned);
    assert.deepEqual(cleaned.targets, [], 'Cleanup left build artifacts');
    for (const file of entries) assert(!fs.existsSync(file), `Stale entry: ${file}`);
    checkSource();
    inventory('clean');
    console.log(`Removed ${before.targets.length} artifact paths; clean-output precondition verified`);
}

function verify(seed, phaseOverride) {
    const phase = phaseOverride || (seed ? 'seed' : 'build');
    const log = stripVTControlCharacters(read(`${prefix}_${phase}.log`));
    const network = read(`${prefix}_${phase}_network.log`);
    const nodes = network.match(/^node .*$/gm) || [];
    assert(nodes.length > 0 && !network.includes('blocked'), 'Network guard missing or blocked TCP');
    assert(nodes.every(line => line.includes(` ${process.arch} ${process.version} `)), 'Mixed Node toolchains');
    assert(!/\b(?:downloading|downloaded|fetching|http fetch)\b|https?:\/\//i.test(log), 'Download marker in build log');
    assert(log.includes('npm-run-all2 -lp compile-client compile-copilot') &&
        log.includes("Finished 'compile'") && /Finished compile-src .* with 0 errors/.test(log) &&
        log.includes('node .esbuild.mts --dev'), 'Incomplete task graph');
    const tasks = [...log.matchAll(/\[compile-client\s*\].*Starting (.+) \.\.\./g)].map(m => m[1]).sort();
    const copilot = (log.match(/\[compile-copilot\].*Done in/g) || []).length;
    console.log(`${phase}: client tasks=${tasks.length} sha256=${sha256(tasks.join('\n'))} Copilot bundles=${copilot} monitored Node starts=${nodes.length} TCP/downloads=0`);
    assert.equal(tasks.length, 96);
    assert.equal(copilot, 7);
    const counts = {};
    const after = artifacts();
    inventory(phase);
    if (process.env.HOBL_OUTPUT_HASHES === '1') {
        const hashes = {};
        for (const entry of fs.readdirSync('out', { recursive: true, withFileTypes: true })) {
            if (!entry.isFile()) continue;
            const file = path.join(entry.parentPath, entry.name);
            hashes[file] = [fs.statSync(file, { bigint: true }).mtimeNs.toString(), sha256(fs.readFileSync(file))];
        }
        save(`${phase}_hashes`, hashes);
    }
    for (const file of after.targets) {
        counts[file] = fs.statSync(file).isDirectory()
            ? fs.readdirSync(file, { recursive: true, withFileTypes: true }).filter(item => item.isFile()).length : 1;
    }
    save(phase, { tasks, copilot, counts, ignored: after.ignored });
    console.log(`${phase}: out=${counts.out} git=${counts['extensions/git/out']} Copilot=${counts['extensions/copilot/dist']} files`);
    assert(counts.out > 1000 && counts['extensions/git/out'] > 10 && counts['extensions/copilot/dist'] > 10,
        'Incomplete output trees');
    for (const file of entries) {
        const info = fs.lstatSync(file);
        assert(info.isFile() && info.size > 0, `Missing or empty ${file}`);
    }
    assert.equal(read('out/vs/base/common/strings.js').includes('hobl-fixed-edit'), !seed && mode === 'incremental',
        'Stale build: unexpected edit marker');
    checkSource();
    console.log(`${phase}: ${entries.length} fresh entries verified`);
}

switch (action) {
    case 'prepare':
        prepare();
        break;
    case 'edit':
        verify(true);
        fs.appendFileSync(editFile, edit);
        console.log(`Applied fixed edit to ${editFile}`);
        break;
    case 'restore': {
        const contents = read(editFile);
        assert(contents.endsWith(edit), 'Unexpected edit; refusing to overwrite source');
        fs.truncateSync(editFile, Buffer.byteLength(contents) - Buffer.byteLength(edit));
        checkSource();
        console.log(`Restored ${editFile}`);
        break;
    }
    case 'verify':
        verify(false, extraPhase);
        break;
    default:
        throw new Error(`Unknown benchmark action: ${action}`);
}
