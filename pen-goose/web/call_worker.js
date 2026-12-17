// The exchange import leaves main suspended while the player copies
// bytes or calls other exports. The guest never sees the control buffer.
import {channel, signal, waitForChange, MAIN, RESUME, CALL, READ, WRITE, STACK, IDLE} from './calls.js';

self.onmessage = ({data: {module, namespace, key, withCap, functions, buffer}}) => {
  const {control, reply, bytes} = channel(buffer);
  const capability = withCap ? Object.freeze({}) : undefined;
  let memory, exports, inMain = false, stack = '';
  function respond(result) {
    reply[0] = result;
    reply[1] = BigInt(memory?.buffer.byteLength ?? 0);
    signal(control, IDLE);
  }
  function exchange(first, second) {
    if (!inMain || (withCap && capability !== first)) throw Error('Invalid guest callback');
    inMain = false;
    const ptr = withCap ? second : first;
    respond(ptr ? BigInt(ptr >>> 0) : -1n);
    const address = serveCalls(true);
    inMain = true;
    return address;
  }
  function serveCalls(suspended) {
    while (true) {
      waitForChange(control, IDLE);
      const op = control[1], index = control[2] >>> 0, arg = control[3];
      if (op === RESUME && suspended) return index;
      try {
        if (op === CALL) {
          respond(BigInt(exports[functions[index]](arg) >>> 0));
        } else if (op === MAIN && !suspended) {
          inMain = true;
          exports[functions[index]](capability);
          inMain = false;
          respond(0n);
        } else if (op === STACK) {
          // encodeInto requires a private buffer. Keep the copy bounded
          // to the same window as the other guest replies.
          const encoded = new Uint8Array(arg);
          const {written} = new TextEncoder().encodeInto(stack, encoded);
          bytes.set(encoded.subarray(0, written));
          stack = '';
          respond(BigInt(written));
        } else if (op === READ || op === WRITE) {
          const view = new Uint8Array(memory.buffer, index, arg);
          if (op === READ) bytes.set(view);
          else view.set(bytes.subarray(0, arg));
          respond(1n);
        } else respond(-1n);
      } catch (error) {
        stack = error.stack ?? '';
        inMain = false;
        respond(-1n);
      }
    }
  }
  try {
    exports = new WebAssembly.Instance(module, {[namespace]: {[key]: exchange}}).exports;
    memory = Object.values(exports).find(value => value instanceof WebAssembly.Memory);
  } catch { respond(-1n); return; }
  respond(1n);
  serveCalls(false);
};
