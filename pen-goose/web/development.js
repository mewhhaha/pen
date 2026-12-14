// Network and filesystem adapter for the development player. Only publish
// complete revisions, between frames. Goose checks and restores the guest.
import { MemoryFS } from './index.js';

export async function connect(index, asset) {
  const encode = value => new TextEncoder().encode(String(value));
  const revision = async () => Number(await (await asset('__pen/revision')).text());
  const manifest = async () => (await asset('files.json')).json();
  const fetchFile = async path => {
    const response = await asset(path.split('/').map(encodeURIComponent).join('/'));
    return new Uint8Array(await response.arrayBuffer());
  };
  let current, bundle, pending, busy = false, next = 0;
  async function load(info) {
    const update = current && current.assets === info.assets;
    const queue = info.files.filter(([, path]) => !update ||
      (path === 'game.wasm' && info.build !== current.build) ||
      (path === 'devtools.wasm' && info.tools !== current.tools));
    const files = new Map();
    await Promise.all(Array.from({ length: Math.min(queue.length, 6) }, async () => {
      while (queue.length) {
        const [name, path] = queue.pop();
        files.set(name, await fetchFile(path));
      }
    }));
    if (await revision() !== info.build + info.assets + info.tools) return false;
    files.set('dev/build', encode(info.build));
    files.set('dev/assets', encode(info.assets));
    if (info.tools) files.set('dev/tools', encode(info.tools));
    if (info.gpu) files.set('webgpu', encode(1));
    pending = { info, files, update };
    return true;
  }
  async function refresh() {
    try {
      if (await revision() !== current.build + current.assets + current.tools) await load(await manifest());
    } catch (error) {
      console.warn('Pen development update failed', error);
    } finally { busy = false; }
  }
  function frame() {
    if (pending) {
      const { files, info, update } = pending;
      if (update) {
        for (const [name, bytes] of files) bundle.writeFile(name, bytes);
      } else {
        bundle = new MemoryFS({ files });
      }
      current = info;
      pending = undefined;
    }
    const now = performance.now();
    if (!busy && now >= next) {
      next = now + 300;
      busy = true;
      void refresh();
    }
    return bundle;
  }
  while (!await load(index)) index = await manifest();
  return frame;
}
