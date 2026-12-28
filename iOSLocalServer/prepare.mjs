import {execFileSync} from 'node:child_process';
import {createReadStream, createWriteStream, existsSync} from 'node:fs';
import {homedir} from 'node:os';
import {join} from 'node:path';
import {pipeline} from 'node:stream/promises';
import {mkdir, copyFile, readFile, rename, rm, writeFile} from 'node:fs/promises';
import {createRequire} from 'node:module';
import {createHash, randomUUID} from 'node:crypto';
import {gzipSync, gunzipSync} from 'node:zlib';

process.chdir(import.meta.dirname);
execFileSync('npm', ['ci', '--ignore-scripts', '--no-audit', '--no-fund'], {stdio: 'inherit'});
const require = createRequire(import.meta.url);
await mkdir('Unkernel', {recursive: true});
const pkg = 'node_modules/unkernel/';
for (const file of ['LICENSE', 'LICENSE-MIT', 'THIRD-PARTY.md']) {
    await copyFile(pkg + file, 'Unkernel/' + file);
}
// Reuse Live's empty, migrated database for this exact EROFS version.
// Strip the public demo login before the template ever enters the bundle.
const {layerDigest, indexDigest} = JSON.parse(await readFile('core-image.json', 'utf8'));
if (!/^sha256:[a-f0-9]{64}$/.test(layerDigest)) throw Error('Invalid Unkernel layer digest');
// The Live server prunes old disks as soon as a new version is active.
// Keep both inputs from the same pinned release, including on cold runners.
const cache = join(homedir(), 'Library/Caches/ArchiveBox');
await mkdir(cache, {recursive: true});
const bundle = join(cache, layerDigest.slice(7) + '.tar.gz');
// iOS and Android share this cache. Publish only a fully verified layer,
// and never rename or clean up another concurrent download's temporary file.
const sourcePath = existsSync(bundle) ? bundle : `${bundle}.${randomUUID()}.partial`;
try {
    if (sourcePath !== bundle) {
        const repository = 'archivebox/archivebox-unkernel';
        const auth = await fetch('https://ghcr.io/token?service=ghcr.io&scope=repository:' + repository + ':pull');
        if (!auth.ok) throw Error('Unkernel registry authorization failed: ' + auth.status);
        const {token} = await auth.json();
        const response = await fetch('https://ghcr.io/v2/' + repository + '/blobs/' + layerDigest,
            {headers: {Authorization: 'Bearer ' + token}});
        if (!response.ok) throw Error('Unkernel layer download failed: ' + response.status);
        await pipeline(response.body, createWriteStream(sourcePath));
    }
    const hash = createHash('sha256');
    for await (const chunk of createReadStream(sourcePath)) hash.update(chunk);
    if ('sha256:' + hash.digest('hex') !== layerDigest) throw Error('Unkernel layer checksum mismatch');
    if (sourcePath !== bundle) await rename(sourcePath, bundle);
} finally {
    if (sourcePath !== bundle) await rm(sourcePath, {force: true});
}
execFileSync('tar', ['-xzf', bundle, '-C', 'node_modules', 'guest/archivebox.erofs', 'guest/archivebox-index.sqlite3.gz']);
const source = await readFile('node_modules/guest/archivebox-index.sqlite3.gz');
if (createHash('sha256').update(source).digest('hex') !== indexDigest) {
    throw Error('ArchiveBox index checksum mismatch');
}
const index = 'node_modules/index.sqlite3';
await writeFile(index, gunzipSync(source));
// The snapshot is shared by every install. Only system records may
// precede the device-specific machine, persona and administrator.
const records = execFileSync('sqlite3', [index, `
    PRAGMA foreign_keys=ON;
    PRAGMA secure_delete=ON;
    DELETE FROM auth_user WHERE username='demo';
    PRAGMA foreign_key_check;
    SELECT username, password LIKE '!%' FROM auth_user;
    SELECT count(*) FROM api_apitoken;
    SELECT count(*) FROM machine_machine;
    SELECT count(*) FROM personas_persona;
    SELECT count(*) FROM core_snapshot;
`], {encoding: 'utf8'});
if (records.trim() !== '1\nsystem|1\n0\n0\n0\n0') throw Error('Unexpected records in the ArchiveBox index');
await writeFile(index + '.gz', gzipSync(await readFile(index)));

execFileSync(process.execPath, ['snapshot.mjs'], {stdio: 'inherit'});

// A blob worker needs no HTTP origin or service worker. All executable
// resources come from the app bundle, including the kernel's disk template.
const {outputFiles: [worker]} = await require('esbuild').build({
    entryPoints: ['kernel.js'], platform: 'browser', bundle: true, write: false,
    define: {'import.meta.url': '"file:///unkernel/"'}, loader: {'.py': 'text', '.sh': 'text', '.gz': 'binary'},
});
await copyFile('core-image.json', 'Unkernel/core-image.json');
const wasm = await readFile(pkg + 'dist/unkernel.wasm');
await writeFile('Unkernel/index.html', `<!doctype html><meta charset=utf-8><script>
const report = message => window.webkit.messageHandlers.server.postMessage(message);
const worker = new Worker(URL.createObjectURL(new Blob([Uint8Array.fromBase64('${Buffer.from(worker.contents).toString('base64')}')], {type:'text/javascript'})));
worker.onerror = event => report({error:event.message || 'Could not load Unkernel.'});
worker.onmessage = event => report(event.data);
function start(options) {
    const kernel = Uint8Array.fromBase64('${wasm.toString('base64')}');
    worker.postMessage({...options, kernel}, [kernel.buffer]);
}
document.onvisibilitychange = () => { if (document.hidden) worker.postMessage({sync:true}); };
</script>`);
