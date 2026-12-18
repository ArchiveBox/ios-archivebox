import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {createReadStream, existsSync, truncateSync} from 'node:fs';
import {mkdir, readFile, rename, stat, writeFile} from 'node:fs/promises';
import {homedir} from 'node:os';
import {join} from 'node:path';
import {gzipSync} from 'node:zlib';
import {BaseDisk, bundledBoot, CowDisk, F_FLUSH, ZeroBase, createImageFromKwsparse, createKernel, directBackend, encodeKwsparse,
    encodeSnapshot, FileBase, FileDisk, loadKernelModule, readKwsparse} from 'unkernel/node';

process.chdir(import.meta.dirname);
const {version, digest, imageSize} = JSON.parse(await readFile('core-image.json', 'utf8'));
const cache = join(homedir(), 'Library/Caches/ArchiveBox');
await mkdir(cache, {recursive: true});
const image = join(cache, version + '.erofs');
if (!existsSync(image)) {
    execFileSync('curl', ['-fsSL', 'https://vm.archivebox.io/runtime/artifacts/' + version + '/archivebox.erofs',
        '-o', image + '.partial'], {stdio: 'inherit'});
}
const hash = createHash('sha256');
const source = existsSync(image) ? image : image + '.partial';
for await (const chunk of createReadStream(source)) hash.update(chunk);
if ((await stat(source)).size !== imageSize || hash.digest('hex') !== digest) throw Error('ArchiveBox image checksum mismatch');
if (source !== image) await rename(source, image);
const base = new FileBase(image);
base.identity = digest;
const kernel = await loadKernelModule(await readFile('node_modules/unkernel/dist/unkernel.wasm'), {smp:false});
const initial = bundledBoot(kernel).datadisk;
const file = 'node_modules/archivebox.img';
await createImageFromKwsparse(file, initial);
truncateSync(file, 8 * 1024 ** 3);

// Save only populated regions of the sparse ext4 volume, including writes
// made by Linux during boot. The disk and RAM must describe the same instant.
// Preserve Unkernel’s native block size so a restart can use the sparse
// image directly as the base of a disposable copy-on-write disk.
const {blockSize, indices} = await readKwsparse(initial);
const blocks = new Set(indices);
class Collection extends FileDisk {
    write(offset, views) {
        const end = offset + views.reduce((n, view) => n + view.length, 0);
        for (let i = Math.floor(offset / blockSize); i * blockSize < end; i++) blocks.add(i);
        return super.write(offset, views);
    }
    snapshotSeal() {
        this.flush();
        const parts = Array.from(blocks, i => {
            const bytes = new Uint8Array(blockSize);
            this.read(i * blockSize, [bytes]);
            return [i, bytes];
        });
        this.bytes = encodeKwsparse({size:this.size, blockSize, blocks:parts});
        const identity = createHash('sha256').update(this.bytes).digest('hex');
        return {state:{name:'archivebox.img', identity, gen:0}, done:Promise.resolve()};
    }
}
const data = new Collection(file);
// Reserve /dev/wdc as empty media. The snapshot must never include
// mounted collection data or filesystem state from the user's disk.
const empty = new CowDisk(new ZeroBase(data.size));
empty.base.identity = 'empty';
empty.flags = F_FLUSH;
const fs = {'server.py':await readFile('server.py'), 'setup.sh':await readFile('setup.sh'),
    'index.sqlite3.gz':await readFile('node_modules/index.sqlite3.gz')};
// The browser and concurrent snapshot hooks crossed the 512 MiB free-memory
// reserve on a 1536 MiB guest. Linux backs these pages as they are touched.
// Unkernel restores the memory size from this snapshot on the phone.
const vm = await createKernel({kernel, cpus:1, memoryMiB:2560, net:directBackend(), disks:[data, empty],
    distro:new BaseDisk(base), mounts:{'/mnt/archivebox':{fs, readOnly:true}}});
const session = await vm.spawn('/bin/bash', ['/mnt/archivebox/setup.sh', '--prepare'],
    {user:'user', pty:true, detachable:true});
const ready = Promise.withResolvers();
let tail = '';
session.output.pipeThrough(new TextDecoderStream()).pipeTo(new WritableStream({write(text) {
    process.stdout.write(text);
    tail = (tail + text).slice(-4096);
    if (tail.includes('ARCHIVEBOX_TEMPLATE_READY\n')) ready.resolve();
}})).catch(ready.reject);
session.ended.then(() => ready.reject(Error('ArchiveBox preparation failed')));
await ready.promise;
await vm.sync();
const snapshot = await vm.snapshot({stop:true});
const header = Buffer.alloc(4);
header.writeUInt32LE(data.bytes.length);
const bytes = gzipSync(Buffer.concat([header, data.bytes, encodeSnapshot(snapshot)]), {level:2});
await writeFile('Unkernel/collection.gz', bytes);
console.log('Prepared ArchiveBox collection', bytes.length);
