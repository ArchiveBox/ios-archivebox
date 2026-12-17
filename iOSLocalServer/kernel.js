import {BaseDisk, decodeSnapshot, createKernel, F_FLUSH, fetchOver, FlushTracker, loadKernelModule, decodeKwsparse} from 'unkernel/web';
import server from './server.py';
import setup from './setup.sh';
import index from './node_modules/index.sqlite3.gz';

let vm, endpoint, secret, commit;
const fail = error => postMessage({error: String(error)});
// Advance only when the guest reaches a real milestone.
const stages = ['Setting password…', 'Loading Linux…', 'Opening the data disk…', 'Opening the collection…',
    'Preparing your collection…', 'Checking folders…', 'Checking the index…', 'Checking links…',
    'Creating administrator…', 'Starting ArchiveBox…', 'Loading settings…', 'Opening the database…', 'Loading ArchiveBox…',
    'Checking the API…', 'Loading templates…', 'Connecting to ArchiveBox…'];
let step = 0;
function status(status) {
    const next = stages.indexOf(status) + 1;
    if (next <= step) return;
    step = next;
    postMessage({status, progress: step / (stages.length + 1)});
}
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

function channel(...args) {
    const ws = new WebSocket(endpoint);
    ws.binaryType = 'arraybuffer';
    ws.onopen = () => ws.send(JSON.stringify([secret, ...args]));
    return ws;
}

// The signed bundle contains a matched pair of guest memory and ext4
// blocks. Restore it only while creating a brand new, unpublished disk.
async function collection() {
    const ws = channel('collection');
    const stream = new ReadableStream({start(controller) {
        ws.onmessage = ({data}) => {
            if (data === 'end') {
                ws.onclose = null;
                controller.close();
                ws.close();
            } else controller.enqueue(new Uint8Array(data));
        };
        ws.onclose = () => controller.error(Error('Could not read the ArchiveBox collection.'));
    }});
    const buffer = await new Response(stream.pipeThrough(new DecompressionStream('gzip'))).arrayBuffer();
    const size = new DataView(buffer).getUint32(0, true);
    const bytes = new Uint8Array(buffer, 4, size);
    return {
        identity: new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)).toHex(),
        template: decodeKwsparse(bytes),
        restore: decodeSnapshot(new Uint8Array(buffer, 4 + size)),
    };
}

// One ordered queue keeps flushes behind all preceding writes. Only copy
// the requested views, never the guest's entire WebAssembly memory.
async function disks({fresh, imageSize, diskSize, identity}) {
    const ws = channel('disk');
    const pending = [];
    ws.onmessage = ({data}) => pending.shift().resolve(new Uint8Array(data));
    ws.onclose = () => {
        const error = Error('Lost access to the ArchiveBox disk.');
        for (const request of pending) request.reject(error);
        fail(error);
    };
    await new Promise((resolve, reject) => {
        ws.addEventListener('open', resolve);
        ws.onerror = reject;
    });
    function request(data) {
        const result = Promise.withResolvers();
        pending.push(result);
        ws.send(data);
        return result.promise;
    }
    function write(offset, views) {
        const bytes = new Uint8Array(8 + views.reduce((n, v) => n + v.length, 0));
        new DataView(bytes.buffer).setBigUint64(0, BigInt(offset), true);
        let start = 8;
        for (const v of views) { bytes.set(v, start); start += v.length; }
        return request(bytes);
    }
    let restore, snapshotState;
    if (fresh) {
        const saved = await collection();
        const {template, identity} = saved;
        if (template.size !== diskSize) throw Error('ArchiveBox disk size mismatch.');
        restore = saved.restore;
        snapshotState = () => ({name:'archivebox.img', identity, gen:0});
        await Promise.all(template.indices.map((block, i) => write(block * template.blockSize, [template.block(i)])));
        // Publish only once setup succeeds. Killing the app during first-run
        // migrations must leave the administrator setup available next time.
        commit = () => request('commit');
    }
    const flushes = new FlushTracker();
    const data = {
        snapshotState, size: diskSize, persistent: true, flags: F_FLUSH, write,
        async read(offset, views) {
            const bytes = await request('data ' + offset + ' ' + views.reduce((n, v) => n + v.length, 0));
            let start = 0;
            for (const v of views) { v.set(bytes.subarray(start, start + v.length)); start += v.length; }
        },
        get flushSeq() { return flushes.flushSeq; },
        whenFlushed: after => flushes.whenFlushed(after),
        async flush() {
            const seq = flushes.begin();
            await request('flush');
            flushes.done(seq);
        },
    };
    return {
        restore, disks: [data],
        distro: new BaseDisk({size: imageSize, identity, read: (offset, length) => request('image ' + offset + ' ' + length)}),
    };
}

// Terminate guest TCP on this device so captures use its network and DNS.
const net = {
    lookup(name) {
        return new Promise((resolve, reject) => {
            const ws = channel('dns', name);
            ws.onmessage = ({data}) => { resolve(JSON.parse(data)); ws.close(); };
            ws.onclose = () => reject(Error('DNS lookup failed'));
        });
    },
    connect({host, port}, ev) {
        const ws = channel('tcp', host, String(port));
        let queued = 0, paused = false, ended = false;
        ws.onmessage = ({data}) => {
            if (data === 'connected') ev.onConnect();
            else if (data === 'end') { ended = true; ev.onEnd(); }
            else if (typeof data === 'string') { queued -= Number(data); ev.onDrain(); }
            else {
                ev.onData(new Uint8Array(data));
                if (!paused) ws.send('resume');
            }
        };
        ws.onclose = () => ev.onClose(ended ? null : Error('Connection closed'));
        return {
            write(bytes) { queued += bytes.length; ws.send(bytes); },
            end() { ws.send('end'); },
            destroy() { ws.onclose = ws.onmessage = null; ws.close(); },
            pause() { paused = true; },
            resume() { paused = false; ws.send('resume'); },
            get buffered() { return queued; },
        };
    },
};

// Each incoming URLSession or web view connection gets its own raw vsock.
// Preserve HTTP cookies, redirects, uploads and streaming responses.
async function forward(id) {
    const controller = new AbortController();
    const guest = await vm.connect(5797, {signal: controller.signal});
    const ws = channel('http', id);
    ws.onclose = () => controller.abort();
    try {
        const writer = guest.writable.getWriter();
        ws.onmessage = ({data}) => {
            const op = data === 'end' ? writer.close() : writer.write(new Uint8Array(data));
            op.then(() => ws.send('resume'), () => ws.close());
        };
        for await (const bytes of guest.readable) {
            while (ws.bufferedAmount > 1048576 && ws.readyState === WebSocket.OPEN) await delay(5);
            if (ws.readyState !== WebSocket.OPEN) break;
            ws.send(bytes);
        }
        ws.send('end');
    } finally { ws.close(); }
}

// Use the pinned Django image's PBKDF2 settings. Doing millions of SHA256
// rounds inside the emulated CPU dominates first-run setup on a phone.
async function encodePassword(password) {
    const salt = crypto.randomUUID().replaceAll('-', '');
    const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(password), 'PBKDF2', false, ['deriveBits']);
    const bits = await crypto.subtle.deriveBits({
        name: 'PBKDF2', hash: 'SHA-256', salt: new TextEncoder().encode(salt), iterations: 1500000,
    }, key, 256);
    return 'pbkdf2_sha256$1500000$' + salt + '$' + new Uint8Array(bits).toBase64();
}

async function boot(options) {
    ({endpoint, secret} = options);
    if (options.fresh) status('Setting password…');
    const encoded = options.fresh ? await encodePassword(options.password) : '';
    options.password = '';
    status('Loading Linux…');
    const kernel = await loadKernelModule(options.kernel, {smp: false});
    status('Opening the data disk…');
    const storage = await disks(options);
    vm = await createKernel({
        kernel, cpus: 1, memoryMiB: 1536, net, ...storage,
        mounts: {'/mnt/archivebox': {fs: {'server.py': new TextEncoder().encode(server), 'setup.sh': new TextEncoder().encode(setup), 'index.sqlite3.gz': index}, readOnly: true}},
    });
    vm.exited.then(() => fail('Linux stopped.'));
    status('Opening the collection…');
    const process = storage.restore
        ? await vm.attach(storage.restore.ttys[0], {replay:false})
        : await vm.spawn('/bin/bash', ['/mnt/archivebox/setup.sh', options.origin], {user:'user', pty:false});
    if (storage.restore) {
        storage.restore = null;
        const seed = crypto.getRandomValues(new Uint8Array(32)).toHex();
        await process.write(seed + ' ' + encoded + ' ' + options.origin + '\n');
    }
    let token = '';
    process.ended.then(() => fail('ArchiveBox exited.'));
    // First-run migrations run before Django can accept connections.
    const starting = Promise.withResolvers();
    for (const pipe of process.output ? [process.output] : [process.stdout, process.stderr]) {
        let partial = '';
        pipe.pipeThrough(new TextDecoderStream()).pipeTo(new WritableStream({write(text) {
            const lines = (partial + text).split('\n');
            partial = lines.pop().slice(-4096);
            for (const line of lines) {
                if (line.startsWith('ARCHIVEBOX_TOKEN ')) token = line.slice(17);
                if (line.includes('Verifying archive folder structure')) status('Checking folders…');
                if (line.includes('Verifying main SQL index')) status('Checking the index…');
                if (line.includes('Checking links from indexes')) status('Checking links…');
                if (line.startsWith('ARCHIVEBOX_STARTUP ')) status(line.slice(19));
                if (line === 'ARCHIVEBOX_SERVER_START') starting.resolve();
            }
        }})).catch(fail);
    }
    const fetchGuest = (path, init) => fetchOver((_, opts) => vm.connect(5797, opts), options.origin + path, init);
    await starting.promise;
    const deadline = AbortSignal.timeout(240000);
    while (true) {
        deadline.throwIfAborted();
        const response = await fetchGuest('/health/', {signal: deadline}).catch(() => null);
        if (response?.ok && await response.text() === 'OK') break;
        await delay(750);
    }
    status('Connecting to ArchiveBox…');
    if (commit && !token) throw Error('Could not sign in as admin.');
    await vm.sync();
    if (commit) await commit();
    setInterval(() => vm.sync().catch(fail), 5000);
    const runner = await vm.spawn('/bin/bash', ['/mnt/archivebox/setup.sh', options.origin, 'runner'],
        {user:'user', pty:false});
    runner.ended.then(() => fail('ArchiveBox runner exited.'));
    const control = channel('ready');
    control.onmessage = ({data}) => {
        if (data === 'ready') postMessage({ready:true, token});
        else forward(data).catch(() => {});
    };
    control.onclose = () => fail('Lost connection to ArchiveBox.');
}

self.onmessage = ({data}) => {
    if (data.sync) vm?.sync().catch(fail);
    else boot(data).catch(fail);
};
