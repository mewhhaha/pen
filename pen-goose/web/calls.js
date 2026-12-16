// Browser Wasm calls for a player running off the page, without JSPI.
// During a callback the guest remains suspended on its own stack. Only
// copied bytes pass between the two instances, through a bounded window.
export const MAIN = 1, RESUME = 2, CALL = 3, READ = 4, WRITE = 5, STACK = 6;
const WINDOW = 65536;
export const IDLE = 0, BUSY = 1;
export function channel(buffer) {
  return {
    control: new Int32Array(buffer, 0, 4), // state, operation, index/address, argument/size
    reply: new BigInt64Array(buffer, 16, 2), // result and current memory size
    bytes: new Uint8Array(buffer, 32),
  };
}
export function signal(control, state) {
  Atomics.store(control, 0, state);
  Atomics.notify(control, 0);
}

// A peer can publish a result before we start waiting. Its notify may
// then wake the *next* request. Only the state grants the waiting side
// access to the shared arguments, reply and copy window.
export function waitForChange(control, state, timeout) {
  const end = timeout === undefined ? Infinity : performance.now() + timeout;
  let next;
  while ((next = Atomics.load(control, 0)) === state) {
    const remaining = end === Infinity ? Infinity : end - performance.now();
    if (remaining <= 0) throw Error(`Guest worker did not respond within ${timeout / 1000} seconds`);
    Atomics.wait(control, 0, state, remaining);
  }
  return next;
}

function spawn(slot, module, namespace, key, withCap) {
  const functions = WebAssembly.Module.exports(module).filter(e => e.kind === 'function').map(e => e.name);
  const buffer = new SharedArrayBuffer(32 + WINDOW);
  const {control, reply, bytes} = channel(buffer);
  // A nested worker may need its creator's event loop to start. Have
  // the page start a peer before this worker waits for the handshake.
  const close = () => postMessage({release: slot});
  function wait() {
    waitForChange(control, BUSY, 60000);
    return reply[0];
  }
  function call(operation, index, value) {
    control[1] = operation;
    control[2] = index;
    control[3] = value;
    signal(control, BUSY);
    return wait();
  }
  function copy(operation, address, data) {
    for (let at = 0; at < data.length; at += WINDOW) {
      const part = data.subarray(at, at + WINDOW);
      if (operation === WRITE) bytes.set(part);
      if (call(operation, Number(address) + at, part.length) !== 1n) throw Error('Guest copy failed');
      if (operation === READ) part.set(bytes.subarray(0, part.length));
    }
  }
  control[0] = BUSY;
  postMessage({open: slot, task: {module, namespace, key, withCap, functions, buffer}});
  if (wait() !== 1n) { close(); return null; }
  return {
    call, copy, close, capacity: () => reply[1],
    stack(dest) {
      const length = call(STACK, 0, Math.min(dest.length, WINDOW));
      if (length > 0) dest.set(bytes.subarray(0, Number(length)));
      return length;
    },
    invoke: (op, name, arg) => call(op, functions.indexOf(name), arg),
  };
}

export function workerEngine(memory) {
  const modules = new Map(), instances = new Map();
  const host = (p, n) => new Uint8Array(memory().buffer, Number(p), Number(n));
  const decoder = new TextDecoder();
  const name = (p, n) => decoder.decode(host(p, n).slice());
  function release(i) { instances.get(i)?.close(); instances.delete(i); }
  return {
    pen_module(i, p, n) {
      try { modules.set(i, new WebAssembly.Module(host(p, n).slice())); return 1; }
      catch { return 0; }
    },
    pen_copy_module: (dst, src) => modules.set(dst, modules.get(src)),
    pen_release: release,
    pen_instance(i, p, n, k, len, withCap) {
      release(i);
      const child = spawn(i, modules.get(i), name(p, n), name(k, len), withCap);
      if (!child) return 0;
      instances.set(i, child);
      return 1;
    },
    pen_invoke: (i, p, n, arg) => instances.get(i).invoke(CALL, name(p, n), arg),
    pen_main: (i, p, n) => instances.get(i).invoke(MAIN, name(p, n), 0),
    pen_resume: (i, address) => instances.get(i).call(RESUME, address, 0),
    pen_error_stack: (i, p, n) => instances.get(i).stack(host(p, n)),
    pen_capacity: i => instances.get(i).capacity(),
    pen_load: (i, address, p, n) => instances.get(i).copy(READ, address, host(p, n)),
    pen_store: (i, address, p, n) => instances.get(i).copy(WRITE, address, host(p, n)),
  };
}
