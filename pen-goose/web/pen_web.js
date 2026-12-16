// Browser embedding and conformance API. The game, snapshots and
// service calls run in the same Goose host as the exported page.
import {createGooseHost, MemoryFS} from './index.js';

const source = new URL('./pen_web_bg.wasm', import.meta.url);
const decoder = new TextDecoder();
let compiled, inspector;

export function initSync({module}) {
  compiled = module instanceof WebAssembly.Module ? module : new WebAssembly.Module(module);
  inspector?.dispose();
  inspector = undefined;
  return compiled;
}

export default async function init() {
  if (!compiled) {
    const response = await fetch(source);
    if (!response.ok) throw Error('Loading Pen checks: HTTP ' + response.status);
    compiled = await WebAssembly.compile(await response.arrayBuffer());
  }
  return compiled;
}

function exchange(mode, input, memory) {
  const output = {text: '', packets: [], done: false};
  function bytes(ptr, size) {
    return new Uint8Array(memory().buffer, Number(ptr), Number(size));
  }
  function copy(index, ptr, length) {
    const data = input[index];
    if (Number(length) !== data.byteLength) throw Error('Pen input size changed');
    bytes(ptr, length).set(new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
  }
  const imports = {
    pen_check_mode: () => mode,
    pen_check_length: index => input[index]?.byteLength ?? -1,
    pen_check_read: copy,
    pen_check_input: (index, ptr, count) => copy(index, ptr, Number(count) * 4),
    pen_check_write(kind, ptr, length) {
      // The next exchange can resize memory or reuse this slice.
      const data = bytes(ptr, length).slice();
      if (kind === 0) output.text += decoder.decode(data);
      else if (kind === 1) output.packets.push(new Float32Array(data.buffer));
      else if (kind === 2) output.packets.push(data);
      else if (kind === 3) output.done = true;
    },
  };
  return {imports, output};
}

// Synchronous checks need neither a browser nor a game. Bind only the
// inspection channel, with no filesystem, save or guest capabilities.
function createInspector() {
  let instance;
  const input = [];
  const {imports, output} = exchange(0, input, () => instance.exports.memory);
  const host = createGooseHost({memory64: true, imports: {env: imports}});
  for (const {module, name} of WebAssembly.Module.imports(compiled)) {
    if (module === 'env' && name.startsWith('pen_') && !(name in host.imports.env)) {
      host.imports.env[name] = () => { throw Error('Unexpected device call ' + name); };
    }
  }
  instance = new WebAssembly.Instance(compiled, host.imports);
  host.bind(instance);
  instance.exports._start();
  return {
    run(method, buffers, args) {
      input.push(...buffers);
      output.text = '';
      try {
        if (!instance.exports[method](...args)) throw Error(output.text || 'Pen check failed');
        return output.text;
      } finally { input.length = 0; }
    },
    dispose: () => { void host.dispose(); },
  };
}

function inspect(method, buffers, ...args) {
  if (!compiled) throw Error('Initialize Pen before checking a frame');
  inspector ??= createInspector();
  return inspector.run(method, buffers, args);
}

export function qualify_services() {
  return inspect('inspect_services', []);
}

export function qualify_frame(packet, schema, catalog) {
  return inspect('inspect_packet', [new TextEncoder().encode(catalog), packet], schema);
}

async function check(mode, input) {
  const [{loadPlayer, direct, needsIsolation}, {gameEngine}, {snapshotDevice}] = await Promise.all([
    import('./device.js'), import('./engine.js'), import('./storage.js'),
  ]);
  let player;
  const memory = () => player.instance.exports.memory;
  const {imports, output} = exchange(mode, input, memory);
  const env = {...imports, ...snapshotDevice(memory), ...(direct ? gameEngine(memory) : {})};
  player = await loadPlayer(needsIsolation ? source.href : await init(), {
    imports: {env}, fs: new MemoryFS(), memory64: true, asyncFrame: direct,
    onStderr: (_, text) => { output.text += text; },
  });
  try {
    const result = await player.runAsync();
    if (!output.done) throw Error(output.text || result?.abortReason || 'Pen conformance check failed');
    return output.packets;
  } finally { await player.dispose(); }
}

export async function qualify(game, scene, packets) {
  return check(1, [game, scene, ...packets.map(p => p instanceof Float32Array ? p : new Float32Array(p))]);
}

export async function qualify_platform() {
  await check(2, []);
  const {openSound} = await import('./sound.js');
  const audio = openSound();
  try {
    const clip = audio.createBuffer(1, 128, audio.sampleRate);
    clip.copyToChannel(Float32Array.from({length: 128}, (_, i) => Math.sin(i * 0.1) * 0.1), 0);
    const voice = audio.createBufferSource();
    voice.buffer = clip;
    voice.loop = true;
    const gain = audio.createGain();
    gain.gain.value = 0;
    voice.connect(gain).connect(audio.destination);
    voice.start();
    voice.stop(audio.currentTime + 0.01);
  } finally { await audio.close(); }
  return 'IndexedDB snapshot, noise, retired navigation, service statuses and WebAudio graph passed';
}

// Load the player only on pages that request a canvas.
export async function start(canvas, options = {}) {
  const {play} = await import('./player.js');
  const message = document.getElementById('status') ?? document.createElement('output');
  return new Promise((resolve, reject) => {
    let running = false;
    play(canvas, options, message, () => { running = true; resolve(); }).catch(error => {
      if (running) console.error(error);
      else reject(error);
    });
  });
}
