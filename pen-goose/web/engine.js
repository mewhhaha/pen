// Browser Wasm device. The guest is suspended at its single import while
// Goose calls exports or copies bytes. No guest memory view survives a call.
export function gameEngine(memory) {
  const modules = new Map(), instances = new Map();
  const host = (p, n) => new Uint8Array(memory().buffer, Number(p), Number(n));
  const decoder = new TextDecoder();
  const name = (p, n) => decoder.decode(host(p, n));
  const guest = (i, p, n) => new Uint8Array(instances.get(i).memory.buffer, Number(p), Number(n));

  // Each JSPI transition hands control back exactly once. A return from
  // main is distinct from a yield of a null pointer.
  function run(s, invoke) {
    return new Promise(resolve => {
      s.yield = resolve;
      invoke();
    });
  }

  return {
    pen_module: new WebAssembly.Suspending(async (i, p, n) => {
      try {
        modules.set(i, await WebAssembly.compile(host(p, n)));
        return 1;
      } catch { return 0; }
    }),
    pen_release: i => instances.delete(i),
    pen_copy_module: (dst, src) => modules.set(dst, modules.get(src)),
    pen_instance: new WebAssembly.Suspending(async (i, mod, len, key, size, withCap) => {
      const s = { capability: withCap ? Object.freeze({}) : undefined };
      const exchange = new WebAssembly.Suspending((first, second) => {
        if (!s.yield || (withCap && s.capability !== first)) throw Error('Invalid guest callback');
        const pointer = withCap ? second : first;
        const yieldToHost = s.yield;
        s.yield = null;
        return new Promise(resolve => {
          s.resume = resolve;
          yieldToHost(pointer ? BigInt(pointer >>> 0) : -1n);
        });
      });
      try {
        const { exports } = await WebAssembly.instantiate(modules.get(i), {
          [name(mod, len)]: { [name(key, size)]: exchange },
        });
        s.exports = exports;
        s.memory = Object.values(exports).find(item => item instanceof WebAssembly.Memory);
        instances.set(i, s);
        return 1;
      } catch { return 0; }
    }),
    pen_invoke(i, p, n, arg) {
      try { return BigInt(instances.get(i).exports[name(p, n)](arg) >>> 0); }
      catch (error) { instances.get(i).stack = error.stack; return -1n; }
    },
    pen_main: new WebAssembly.Suspending((i, p, n) => {
      const s = instances.get(i);
      const entry = WebAssembly.promising(s.exports[name(p, n)]);
      return run(s, () => {
        entry(s.capability).then(() => s.yield(0n), error => {
          s.stack = error.stack;
          s.yield(-1n);
        });
      });
    }),
    pen_resume: new WebAssembly.Suspending((i, address) => {
      const s = instances.get(i);
      const resume = s.resume;
      s.resume = null;
      return run(s, () => resume(address));
    }),
    pen_error_stack(i, p, n) {
      const instance = instances.get(i);
      const text = instance.stack ?? '';
      instance.stack = null;
      return BigInt(new TextEncoder().encodeInto(text, host(p, n)).written);
    },
    pen_capacity: i => BigInt(instances.get(i).memory.buffer.byteLength),
    pen_load: (i, address, p, n) => host(p, n).set(guest(i, address, n)),
    pen_store: (i, address, p, n) => guest(i, address, n).set(host(p, n)),
  };
}
