// Hosts may serve the files of an unpacked Pen game instead of a site
// produced by the Goose builder. Keep the virtual checkout identical to
// the one the desktop and browser development players already understand.
import {MemoryFS} from './index.js';
import {createOsImports} from './os.js';
import {suspend} from './device.js';

const utf8 = new TextEncoder();
const decoder = new TextDecoder();

async function revision(signal) {
  const response = await fetch('__pen/revision', {cache: 'no-store', signal});
  if (!response.ok) return null;
  const n = Number(await response.text());
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}

function relative(name) {
  if (!name || name.includes('\\') || name.split('/').some(s => !s || s === '.' || s === '..')) {
    throw Error('Invalid asset name: ' + name);
  }
  return name.split('/').map(encodeURIComponent).join('/');
}

async function unpack(options, build, signal) {
  const files = new Map(), dev = !!options.development;
  const game = dev ? 'game/.pen/runtime' : 'game';
  const base = dev ? 'game/src' : 'game';
  const dir = (options.assets || 'assets').replace(/\/$/, '');
  async function load(name, url, optional = false, json = false) {
    const response = await fetch(url, {signal, cache: dev ? 'no-store' : 'default'});
    if (optional && response.status === 404) return null;
    if (!response.ok) throw Error(`Could not load ${url} (HTTP ${response.status})`);
    const data = new Uint8Array(await response.arrayBuffer());
    const value = json ? JSON.parse(decoder.decode(data)) : data;
    files.set(name, data);
    return value;
  }
  const [info, catalog] = await Promise.all([
    load('game/game.json', options.manifest || 'game.json', true, true),
    load(base+'/assets/catalog.json', options.catalog || 'catalog.json', false, true),
    load(game+'/game.wasm', options.game || 'game.wasm'),
  ]);
  const web = info?.web ?? {locales:dev, captions:dev, saved:dev};
  let tools;
  if (web.scene || options.scene || dev) await load(base+'/main.scene', options.scene || 'scene.bin', !options.scene);
  if (web.devtools || options.devtools || dev) {
    tools = await load('game/.pen/runtime/devtools.wasm', options.devtools || 'devtools.wasm', !options.devtools);
  }
  if (web.saved) await load(base+'/assets/saved.json', dir+'/saved.json', true);
  if (web.captions) await load(base+'/assets/captions.json', dir+'/captions.json', true);
  if (web.locales) {
    const warn = (file, error) => console.warn(`Could not load the game's string tables at ${file}`, error);
    try {
      await load(base+'/text.json', 'text.json', true, true);
      const locales = await load(base+'/locales/index.json', 'locales/index.json', true, true);
      for (const tag of locales ?? []) {
        const name = `locales/${tag}.json`;
        try { await load(base+'/'+name, relative(name), false, true); }
        catch (error) { warn(name, error); }
      }
    } catch (error) { warn('text.json', error); }
  }
  // The mixer takes its own copy of the sounds at startup. The renderer
  // can request any other asset through its normal Goose file operations.
  const queue = [...new Set(!dev && options.onDemandAssets ? catalog.sounds :
    [...catalog.meshes, ...catalog.materials, ...catalog.sounds])];
  await Promise.all(Array.from({length: Math.min(6, queue.length)}, async () => {
    while (queue.length) {
      const file = queue.pop();
      await load(base+'/assets/'+file, dir+'/'+relative(file), true);
    }
  }));
  if (dev) {
    files.set('dev/build', utf8.encode(String(build)));
    files.set('dev/assets', utf8.encode(String(build)));
    if (tools) files.set('dev/tools', utf8.encode(String(build)));
  }
  if (options.gpu !== false) files.set('webgpu', utf8.encode('1'));
  const bundle = new MemoryFS({files});
  const prefix = base + '/assets/';
  const missing = new Set();
  async function ensure(name) {
    if (!name.startsWith(prefix) || bundle.fileExists(name) || missing.has(name)) return;
    const url = dir + '/' + relative(name.slice(prefix.length));
    const response = await fetch(url, {signal, cache: dev ? 'no-store' : 'default'});
    if (response.status === 404) { missing.add(name); return; }
    if (!response.ok) throw Error(`Could not load ${url} (HTTP ${response.status})`);
    const data = new Uint8Array(await response.arrayBuffer());
    for (let i = name.indexOf('/', prefix.length); i >= 0; i = name.indexOf('/', i + 1)) {
      bundle.makeDir(name.slice(0, i));
    }
    if (!bundle.writeFile(name, data)) throw Error('Could not mount ' + name);
  }
  return {bundle, ensure, title: info?.title};
}

export async function connectFiles(canvas, options, signal) {
  let build = options.development ? await revision(signal) : null;
  let current = await unpack(options, build ?? 1, signal);
  if (typeof current.title === 'string' && current.title) {
    document.title = current.title;
    canvas.setAttribute('aria-label', current.title);
  }
  const fileImports = assetReader(path => current.ensure(path));
  if (build === null) return {bundle: current.bundle, fileImports};
  let loading = false, next = 0, pending;
  async function refresh() {
    try {
      const id = await revision(signal);
      if (id === null || id === build) return;
      const files = await unpack(options, id, signal);
      if (id === await revision(signal)) pending = {id, files};
    } catch (error) {
      if (!signal.aborted) console.warn('Pen development update failed', error);
    } finally { loading = false; }
  }
  function development() {
    if (pending) {
      build = pending.id;
      current = pending.files;
      pending = undefined;
    }
    const now = performance.now();
    if (!loading && now >= next && !signal.aborted) {
      loading = true;
      next = now + 300;
      void refresh();
    }
    return current.bundle;
  }
  return {bundle: current.bundle, development, fileImports};
}

// Archived materials and shaders are already local. Only the meshes the
// game actually opens need a round trip. Create their parent directories
// before handing the filesystem to Goose, just as for the packed files.
export function mountMeshes(files, pending, signal) {
  const dirs = new Set();
  for (const name of pending.keys()) dirs.add(name.slice(0, name.lastIndexOf('/')));
  const bundle = new MemoryFS({files, dirs});
  async function fetchMesh(name) {
    const url = relative(name.slice('game/'.length));
    const response = await fetch(url, {signal});
    if (!response.ok) throw Error(`Could not load ${url} (HTTP ${response.status})`);
    const data = new Uint8Array(await response.arrayBuffer());
    if (data.length !== pending.get(name)) throw Error('Wrong size for ' + name);
    if (!bundle.writeFile(name, data)) throw Error('Could not mount ' + name);
    pending.delete(name);
  }
  return {bundle, fileImports: assetReader(name => pending.has(name) && fetchMesh(name))};
}

// Let Goose resolve dependencies. Decode the path before suspending and
// reacquire the destination memory on return, even after memory.grow.
function assetReader(ensure) {
  return (fs, access) => {
    let os;
    const wrap = name => suspend((...args) => {
      const path = decoder.decode(access().readSlice(args).bytes);
      os ??= createOsImports(access(), {fs}).imports;
      const pending = ensure(path);
      return pending ? pending.then(() => os[name](...args)) : os[name](...args);
    });
    const reads = ['gs_os_read_file', 'gs_os_read_file_range', 'gs_os_file_exists'];
    return Object.fromEntries(reads.map(name => [name, wrap(name)]));
  };
}
