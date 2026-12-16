// The same Goose module as the native AOT session worker. Each guest gets
// independent memory. Copies leave the Wasm instance before the next request.
import { createMathImports } from './session-host/math.js';
import { createMemoryAccess } from './session-host/memory.js';

let compiled;
export async function openGuest(bytes) {
  compiled ??= fetch(new URL('./session.wasm', import.meta.url))
    .then(async r => {
      if (!r.ok) throw new Error(`loading the Goose runtime: HTTP ${r.status}`);
      return WebAssembly.compile(await r.arrayBuffer());
    });
  return openSession(await compiled, bytes);
}

export async function openSession(module, bytes) {
  const decoder = new TextDecoder();
  let instance, input, cursor, reply, diagnostics, memoryBytes = 0;
  let closed = false;
  const memory = () => instance.exports.memory.buffer;
  const view = (p, n) => new Uint8Array(memory(), Number(p), Number(n));
  const trace = (p, n) => { diagnostics += decoder.decode(view(p, n)); };
  const error = message => { throw new Error(diagnostics || message); };
  const debug = value => { diagnostics += String(value); };
  const access = createMemoryAccess({
    memory64: true,
    get memory() { return instance.exports.memory; },
  });
  instance = await WebAssembly.instantiate(module, {
    goose: {
      write: trace, newline: () => debug('\n'), print_bool: debug,
      print_i64: debug, print_u64: debug, print_f32: debug, print_f64: debug,
      format_f64(p, value) {
        const text = new TextEncoder().encode(String(value));
        view(p, text.length).set(text);
        return text.length;
      },
      exit: code => error(`Goose exited with status ${code}`),
      abort(p, n, line) { trace(p, n); error(`Goose aborted on line ${line}`); },
    },
    env: {
      ...createMathImports(access),
      gs_os_clock_ns: () => BigInt(Math.floor(performance.now() * 1e6)),
      // The shared guest module includes optional developer tracing.
      // This transport grants no filesystem access.
      gs_os_append_file: () => 0,
      gs_os_arg_count: () => 1n,
      gs_os_read_stdin_max(control, limit) {
        const n = Math.min(input.length - cursor, Number(limit));
        if (!n) return 0;
        const p = instance.exports['goose.reserve'](control, BigInt(n));
        view(p, n).set(input.subarray(cursor, cursor + n));
        cursor += n;
        return 1;
      },
      gs_os_write_stdout(p, n) {
        const packet = view(p, n);
        const header = new DataView(packet.buffer, packet.byteOffset, packet.byteLength);
        if (packet.length < 8 || header.getUint32(0, true) !== packet.length - 8 ||
            packet.length % 4) error('invalid Goose reply');
        memoryBytes = header.getUint32(4, true) * 65536;
        reply = new Float32Array(packet.slice(8).buffer);
      },
      gs_os_write_stderr: trace,
      gs_os_flush_stdout() {},
    },
  });
  instance.exports._start();
  function exchange(data, stop = false) {
    if (closed) throw new Error('Goose session is closed');
    input = new Uint8Array(data.byteLength + 4);
    new DataView(input.buffer).setUint32(0, data.byteLength, true);
    input.set(new Uint8Array(data.buffer, data.byteOffset, data.byteLength), 4);
    cursor = 0;
    diagnostics = '';
    reply = undefined;
    try {
      const status = instance.exports.exchange();
      if (cursor !== input.length || (stop ? status !== 0 : status !== 1 || !reply)) {
        error('invalid Goose session response');
      }
      return reply;
    } catch (e) {
      closed = true;
      throw e;
    } finally {
      input = reply = undefined;
    }
  }
  return {
    description: exchange(bytes),
    memoryBytes: () => memoryBytes,
    async next(values) { return exchange(values); },
    async close() {
      if (!closed) exchange(new Float32Array([0, 0]), true);
      closed = true;
      instance = undefined;
    },
  };
}
