// Expose the launcher's private files and eight-byte wakeups through
// structured clone. The same compiled Goose module runs in each worker.
// No guest views, storage permissions or device handles cross this boundary.
import { loadGoose, MemoryFS } from './index.js';
import { createMemoryAccess, utf8Decoder } from './memory.js';

const pathText = path => typeof path === 'string' ? path : utf8Decoder.decode(path);

export function kernelDevices(fs, program) {
  const count = Math.min(8, navigator.hardwareConcurrency || 2);
  if (!globalThis.Worker) return { stop() {} };
  const root = '/.pen-workers';
  const files = new Map();
  const slots = new Map();
  let active;
  function stop() {
    for (const { worker } of slots.values()) worker.terminate();
    slots.clear();
  }
  function failed(event) {
    event?.preventDefault();
    files.set('failed', new Uint8Array());
    stop();
  }
  function send(lane, wake) {
    if (files.has('failed')) return false;
    try {
      if (!slots.has(lane)) {
        const worker = new Worker(new URL('./kernels.js', import.meta.url), { type: 'module', name: lane });
        slots.set(lane, { worker });
        worker.onerror = worker.onmessageerror = failed;
        worker.onmessage = ({ data }) => files.set(data.name, data.bytes);
        worker.postMessage({ program: program(), lane });
      }
      const slot = slots.get(lane);
      if (slot.module !== active) {
        slot.worker.postMessage({ name: active, bytes: files.get(active) });
        slot.module = active;
      }
      const seq = new DataView(wake.buffer, wake.byteOffset, wake.length).getBigUint64(0, true);
      const name = seq + '.job';
      slot.worker.postMessage({ name, bytes: files.get(name), wake });
      return true;
    } catch {
      failed();
      return false;
    }
  }

  // Bypass localStorage for every operation under this private mount.
  const operations = {
    readFile: name => files.get(name) ?? null,
    removeFile: name => files.delete(name),
    fileExists: name => files.has(name),
    writeFileAtomic(name, bytes) {
      if (name.startsWith('module-')) active = name;
      files.set(name, bytes.slice());
      return true;
    },
    writeFile(name, bytes) {
      return name === 'start' || (name.startsWith('wake-') && send(name.slice(5), bytes.slice()));
    },
  };
  for (const [method, operation] of Object.entries(operations)) {
    const base = fs[method].bind(fs);
    fs[method] = (path, ...args) => {
      if (path[0] !== 47 && path[0] !== '/') return base(path, ...args);
      const text = pathText(path);
      if (text.startsWith(root + '/')) return operation(text.slice(root.length + 1), ...args);
      return base(path, ...args);
    };
  }
  return { env: { PEN_KERNEL_DIR: root, PEN_KERNEL_WORKERS: String(count) }, stop };
}

// A worker retains only its module and current request between wakeups.
// JSPI suspends the stdin read while the slot is idle.
async function runWorker(program, lane, receive) {
  let memory;
  const fs = new MemoryFS();
  fs.writeFileAtomic = (path, bytes) => {
    const copy = bytes.slice();
    postMessage({ name: pathText(path), bytes: copy }, [copy.buffer]);
    return true;
  };
  const env = {
    gs_os_read_stdin_max: new WebAssembly.Suspending(async (out, limit) => {
      const message = await receive(fs);
      if (message.length > Number(limit)) throw new Error('Bad worker wakeup');
      memory.appendBuilder(out, message);
      return 1;
    }),
    gs_os_realpath: () => -1n,
  };
  for (const { name } of WebAssembly.Module.imports(program)) {
    if (name.startsWith('pen_') || name.startsWith('wgpu_')) {
      env[name] = () => { throw new Error('Device unavailable in a kernel worker'); };
    }
  }
  const guest = await loadGoose(program, {
    memory64: true, asyncFrame: true, fs, imports: { env },
    args: ['player', '--kernel-worker', lane],
  });
  memory = createMemoryAccess(guest.host.state);
  const result = await guest.runAsync();
  throw new Error(result.abortReason || result.stderr || 'Kernel worker stopped');
}

if (typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope) {
  const queue = [];
  let resume, previous, moduleName;
  async function receive(fs) {
    if (previous) fs.removeFile(previous);
    while (true) {
      if (!queue.length) await new Promise(resolve => { resume = resolve; });
      const { name, bytes, wake } = queue.shift();
      if (!wake && moduleName) fs.removeFile(moduleName);
      if (!fs.writeFile(name, bytes)) throw new Error('Kernel transfer failed');
      if (wake) {
        previous = name;
        return wake;
      }
      moduleName = name;
    }
  }
  self.onmessage = ({ data }) => {
    if (data.program) {
      runWorker(data.program, data.lane, receive).catch(error => setTimeout(() => { throw error; }));
    } else {
      queue.push(data);
      resume?.();
      resume = undefined;
    }
  };
}
