// This worker is the sole writer while Goose runs. At a device call it
// hands the player memory to the page and sleeps until the result is ready.
import {workerEngine} from './calls.js';
import {loadGoose} from './index.js';

self.onmessage = async ({data: {module, control, args, env}}) => {
  const result = new DataView(control.buffer);
  let player;
  function wait(message) {
    Atomics.store(control, 0, 0);
    postMessage(message);
    Atomics.wait(control, 0, 0);
    return Atomics.load(control, 0);
  }
  function call(name, args) {
    if (wait({name, args}) === 2) {
      const dest = player.exports['goose.reserve'](result.getBigInt64(16, true), result.getBigInt64(24, true));
      wait({dest});
    }
    return control[1] ? result.getBigInt64(8, true) : result.getFloat64(8, true);
  }
  try {
    const devices = {};
    for (const {name} of WebAssembly.Module.imports(module)) {
      if (/^(pen_|wgpu_|gs_gfx_)/.test(name) ||
          /^gs_os_(read_file|read_file_range|write_file|write_file_atomic|append_file|remove_file|file_exists|is_dir|list_dir|make_dir|realpath|read_stdin_max)$/.test(name)) {
        devices[name] = (...args) => call(name, args);
      }
    }
    // A worker already leaves the page free to repaint during asset loading.
    devices.pen_asset_yield = () => {};
    Object.assign(devices, workerEngine(() => player.exports.memory));
    player = await loadGoose(module, {
      memory64: true, captureOutput: false, args, env, imports: {env: devices},
      onStdout: (bytes, text) => postMessage({output: 'onStdout', bytes, text}),
      onStderr: (bytes, text) => postMessage({output: 'onStderr', bytes, text}),
    });
    postMessage({memory: player.exports.memory});
    postMessage({done: player.run()});
  } catch (error) {
    postMessage({error: error.stack || String(error)});
  } finally { await player?.dispose(); }
};
