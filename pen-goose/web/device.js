// The page owns browser devices. With JSPI it can suspend Goose directly.
// Otherwise a dedicated worker waits at imports while this thread handles
// the call. Only the trusted player's memory is shared, never a guest's.
import {loadGoose, supportsJspi} from './index.js';
import {createGfxImports} from './gfx.js';
import {createOsImports} from './os.js';
import {createMemoryAccess} from './memory.js';

// TextEncoder and TextDecoder disallow SharedArrayBuffer views.
export function writeText(text, out) {
  const buffer = out.buffer instanceof ArrayBuffer ? out : new Uint8Array(Math.min(out.length, text.length * 3));
  const {written} = new TextEncoder().encodeInto(text, buffer);
  if (out !== buffer) out.set(buffer.subarray(0, written));
  return written;
}

export function suspend(fn) {
  return supportsJspi() ? new WebAssembly.Suspending(fn) : fn;
}

// Set the shared bit on goosew's single bounded memory64 definition.
// The same compiled player is then usable by mixer and kernel workers.
async function sharedPlayer(source) {
  if (source instanceof WebAssembly.Module) return source;
  const response = await fetch(source);
  if (!response.ok) throw Error('Loading player: HTTP ' + response.status);
  const bytes = new Uint8Array(await response.arrayBuffer());
  let offset = 8;
  function size() {
    let n = 0;
    for (let shift = 0; shift <= 28 && offset < bytes.length; shift += 7) {
      const b = bytes[offset++];
      n += (b & 127) * 2 ** shift;
      if (b < 128) return n;
    }
    throw Error('Malformed player section');
  }
  while (offset < bytes.length) {
    const id = bytes[offset++], length = size();
    if (id === 5) {
      if (size() !== 1 || bytes[offset] !== 5) break;
      bytes[offset] |= 2;
      return WebAssembly.compile(bytes);
    }
    offset += length;
  }
  throw Error('The player needs one bounded memory64');
}

export async function loadPlayer(source, options) {
  if (supportsJspi()) {
    const player = await loadGoose(source, options);
    player.access = createMemoryAccess(player.host.state);
    return player;
  }
  if (!crossOriginIsolated || !globalThis.SharedArrayBuffer || !globalThis.Worker) {
    throw Error('Without WebAssembly JSPI, Pen needs an isolated page with COOP and COEP headers.');
  }
  const module = await sharedPlayer(source);
  const worker = new Worker(new URL('./device_worker.js', import.meta.url), {type: 'module'});
  const control = new Int32Array(new SharedArrayBuffer(32));
  const result = new DataView(control.buffer);
  const state = {memory64: true};
  const guests = new Map();
  let pending;
  // A builder may grow memory. Its owner reserves the destination while
  // this thread retains only the copied file or message.
  const mem = createMemoryAccess(state);
  const access = {...mem, readSliceView(...args) {
    // WebGL's shader loader and TextDecoder require ordinary buffers.
    const slice = mem.readSlice(...args);
    return {...slice, view: slice.bytes};
  }, appendBuilder(address, bytes) {
    if (pending) throw Error('Concurrent builder writes');
    if (typeof bytes === 'string') bytes = new TextEncoder().encode(bytes);
    if (bytes.length) pending = {address, bytes: bytes.slice()};
  }};
  const {gfx, imports} = createGfxImports(access, options);
  const os = createOsImports(access, options);
  const device = {...os.imports, ...imports, ...options.imports.env};
  function wake(code) {
    Atomics.store(control, 0, code);
    Atomics.notify(control, 0);
  }
  function runAsync() {
    return new Promise((resolve, reject) => {
      worker.onerror = event => reject(Error(event.message));
      worker.onmessageerror = () => reject(Error('Player message failed'));
      worker.onmessage = async ({data}) => {
        try {
          if (data.open !== undefined) {
            const child = new Worker(new URL('./call_worker.js', import.meta.url), {type: 'module', name: 'pen-guest'});
            guests.set(data.open, child);
            child.onerror = worker.onerror;
            child.onmessageerror = worker.onmessageerror;
            child.postMessage(data.task);
            return;
          }
          if (data.release !== undefined) {
            guests.get(data.release)?.terminate();
            guests.delete(data.release);
            return;
          }
          if (data.memory) { state.memory = data.memory; return; }
          if (data.error) throw Error(data.error);
          if (data.done) { resolve(data.done); return; }
          if (data.output) { options[data.output]?.(data.bytes, data.text); return; }
          if (data.dest !== undefined) {
            new Uint8Array(state.memory.buffer, Number(data.dest), pending.bytes.length).set(pending.bytes);
            pending = null;
          } else {
            const value = await device[data.name](...data.args);
            control[1] = Number(typeof value === 'bigint');
            if (control[1]) result.setBigInt64(8, value, true);
            else result.setFloat64(8, Number(value ?? 0), true);
            if (pending) {
              result.setBigInt64(16, pending.address, true);
              result.setBigInt64(24, BigInt(pending.bytes.length), true);
              wake(2);
              return;
            }
          }
          wake(1);
        } catch (error) { reject(error); }
      };
      worker.postMessage({module, control, args: options.args, env: options.env});
    });
  }
  function dispose() {
    worker.terminate();
    for (const guest of guests.values()) guest.terminate();
    gfx.close();
  }
  return {module, access, instance: {exports: state}, runAsync, dispose};
}
