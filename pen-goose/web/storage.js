import {suspend} from './device.js';
// Same database, keys and byte representation as pen-web. Only copied
// bytes cross the async boundary. Goose owns the snapshot format.
export function snapshotDevice(memory) {
  function open() {
    return new Promise((resolve, reject) => {
      const request = indexedDB.open('pen', 1);
      request.onupgradeneeded = () => request.result.createObjectStore('saves');
      request.onerror = () => reject(request.error);
      request.onsuccess = () => resolve(request.result);
    });
  }

  async function access(key, bytes) {
    const db = await open();
    try {
      return await new Promise((resolve, reject) => {
        const tx = db.transaction('saves', bytes ? 'readwrite' : 'readonly');
        const store = tx.objectStore('saves');
        const request = bytes ? store.put(bytes, key) : store.get(key);
        tx.oncomplete = () => resolve(request.result);
        tx.onabort = () => reject(tx.error);
      });
    } finally { db.close(); }
  }

  const view = (p, n) => new Uint8Array(memory().buffer, Number(p), Number(n));
  const text = (p, n) => new TextDecoder().decode(view(p, n).slice());
  const key = (p, n) => location.pathname + ':' + text(p, n);
  let staged;
  const writing = new Map();
  async function write(name, bytes) {
    try { await access(name, bytes); return true; }
    catch (e) { console.warn('Saving ' + name, e); return false; }
  }

  return {
    pen_reduce_motion: () => matchMedia('(prefers-reduced-motion: reduce)').matches,
    pen_setting_read(path, count, ptr, length) {
      try {
        const name = text(path, count);
        const value = new TextEncoder().encode(localStorage.getItem(name) ?? '');
        if (value.length === Number(length)) view(ptr, length).set(value);
        return value.length;
      } catch { return 0; }
    },
    pen_setting_write(path, count, ptr, length) {
      try {
        localStorage.setItem(text(path, count), text(ptr, length));
      } catch (e) { console.warn('Saving preferences', e); }
    },
    pen_save_read: suspend(async (path, count, ptr, length) => {
      const name = key(path, count);
      if (!length) {
        try {
          const data = await access(name);
          staged = data instanceof ArrayBuffer ? new Uint8Array(data) : data;
          return staged?.length ?? 0;
        } catch (e) {
          console.warn('Reading ' + name, e);
          return 0;
        }
      }
      if (staged?.length !== Number(length)) return 0;
      view(ptr, length).set(staged);
      staged = undefined;
      return Number(length);
    }),
    pen_save_write: suspend(async (path, count, ptr, length) => {
      const name = key(path, count);
      const data = view(ptr, length).slice();
      if (writing.has(name)) await writing.get(name).done;
      return await write(name, data) ? 1 : 0;
    }),
    pen_save_queue(path, count, ptr, length) {
      const name = key(path, count);
      const job = {status: 0};
      writing.set(name, job);
      job.done = write(name, view(ptr, length).slice()).then(ok => { job.status = ok ? 1 : -1; });
    },
    pen_save_status(path, count) {
      return writing.get(key(path, count))?.status ?? 1;
    },
  };
}
