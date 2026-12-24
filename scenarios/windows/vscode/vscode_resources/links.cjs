// Robocopy /SJ /SL preserves absolute paths. Localize npm's checkout-internal junctions.
const fs = require('node:fs');
const path = require('node:path');
const [source, dest] = process.argv.slice(2);
function inside(root, file) {
    const rel = path.relative(root, file);
    if (rel.startsWith('..') || path.isAbsolute(rel)) throw new Error(`External link target: ${file}`);
    return rel;
}
function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const item = path.join(dir, entry.name);
        if (entry.isDirectory()) walk(item);
        if (!entry.isSymbolicLink()) continue;
        const link = fs.readlinkSync(item);
        if (path.isAbsolute(link)) {
            const target = path.join(dest, inside(source, fs.realpathSync(item)));
            const type = fs.statSync(item).isDirectory() ? 'junction' : 'file';
            fs.unlinkSync(item);
            fs.symlinkSync(target, item, type);
        }
        inside(dest, fs.realpathSync(item));
    }
}
walk(dest);
