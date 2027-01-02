import {snapshotDevice} from './storage.js';
import {openSound, soundDevice} from './sound.js';
import { loadPlayer, writeText, suspend, direct } from './device.js';
import { MemoryFS, LocalStorageFS } from './index.js';
import { webGPU } from './webgpu.js';
import { gameEngine } from './engine.js';
import { accessibility } from './accessibility.js';
import { kernelDevices } from './kernels.js';

async function asset(url) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`Could not load ${url} (HTTP ${response.status})`);
  return response;
}

// Wait for the first successful frame when embedding an unpacked game.
// The exported page waits for the session to close before offering Play again.
export async function play(canvas, options, message, ready) {
  const qualify = Boolean(options.qualify);
  const embedded = Boolean(ready);
  canvas.focus();
  message.textContent = 'Loading…';
  let player, audioContext, gpu, kernels, sound, spectateSocket;
  const listeners = new AbortController();
  try {
    if ('netRelay' in options) {
      throw new Error('Browser netplay relay is unavailable. Use ?spectate= for live viewing.');
    }
    audioContext = openSound();
    if (qualify || options.autoplay) {
      // Embedded autoplay and qualification may start before user activation.
      const resume = () => audioContext.resume().catch(() => {});
      for (const type of ['pointerdown', 'keydown']) {
        window.addEventListener(type, resume, {once: true, signal: listeners.signal});
      }
      resume();
    } else await audioContext.resume();
    let index, bundle, development, fileImports;
    if (!embedded) {
      index = await (await asset('files.json')).json();
    } else if (!['game', 'devtools', 'catalog', 'scene', 'manifest', 'assets'].some(key => key in options)) {
      // An embedded canvas may share a packaged site or development
      // server. Explicit paths always refer to an unpacked game.
      const response = await fetch('files.json', {signal: listeners.signal});
      if (response.ok && response.headers.get('content-type')?.includes('json')) index = await response.json();
    }
    if (index == null) {
      const {connectFiles} = await import('./loose.js');
      ({bundle, development, fileImports} = await connectFiles(canvas, options, listeners.signal));
    } else if (Array.isArray(index)) {
      // Full exports also expose the guest and scene to the test API.
      const pending = new Map(), entries = [];
      for (const row of index) {
        const [name, file, size] = row;
        if (typeof file === 'string' && name.startsWith('game/assets/')) {
          if (file !== name.slice(5) || !file.endsWith('.mesh.json')) {
            throw Error('Invalid mesh reference: ' + file);
          }
          pending.set(name, size);
        } else entries.push(row);
      }
      const loose = entries.filter(([, start]) => typeof start === 'string');
      const [bytes, ...parts] = await Promise.all(['game.tar', ...loose.map(([name, file]) => {
        if ((name === 'game/game.wasm' && file === 'game.wasm') ||
            (name === 'game/main.scene' && file === 'scene.bin')) return file;
        throw new Error(`Invalid file reference for ${name}`);
      })].map(async url => (await asset(url)).arrayBuffer()));
      let part = 0;
      const files = new Map(entries.map(([name, start, size]) => {
        const data = typeof start === 'string' ? new Uint8Array(parts[part++]) : new Uint8Array(bytes, start, size);
        if (data.length !== size) throw new Error(`Wrong size for ${name}`);
        return [name, data];
      }));
      if (pending.size) {
        const {mountMeshes} = await import('./loose.js');
        ({bundle, fileImports} = mountMeshes(files, pending, listeners.signal));
      } else bundle = new MemoryFS({files});
    } else {
      const { connect } = await import('./development.js');
      development = await connect(index, asset);
      bundle = development();
    }
    if (!development && options.onDemandAssets && Array.isArray(options.preloadMeshMaterials)) {
      const {preloadMeshMaterials} = options;
      const preloadInsetShaders = Array.isArray(options.preloadInsetShaders) ? options.preloadInsetShaders : [];
      bundle.writeFile('preload.json', JSON.stringify({preloadMeshMaterials, preloadInsetShaders}));
    }
    // The browser persists writes only. Never copy the bundle into localStorage.
    class PlayerFS extends LocalStorageFS {
      readFile(...args) { return bundle.readFile(...args) ?? super.readFile(...args); }
      listDir(path) { return bundle.listDir(path) ?? super.listDir(path); }
      isDir(path) { return bundle.isDir(path) || super.isDir(path); }
      fileExists(path) { return bundle.fileExists(path) || super.fileExists(path); }
    }
    const fs = new PlayerFS({ prefix: new URL('.', location.href).pathname });
    // Fetch bytes only. The Goose host owns the recording format,
    // decompression, validation, checkpoint and playback timeline.
    const fragment = location.hash.startsWith('#replay=') ? location.hash.slice(8) : '';
    const source = new URLSearchParams(location.search).get('replay');
    let linked;
    try {
      if (fragment) linked = new TextEncoder().encode(fragment);
      else if (source) linked = new Uint8Array(await (await asset(source)).arrayBuffer());
    } catch (error) { console.warn('Replay unavailable', error); }
    if (!linked?.length || linked.length > 256 * 1024 * 1024) {
      if (linked) console.warn('Replay is empty or exceeds 256 MiB');
      linked = null;
    }
    const spectateSource = new URLSearchParams(location.search).get('spectate');
    let spectateState = 0; // 0=inactive, 1=open/connecting, 2=closed/error
    const spectateQueue = [];
    if (!linked && spectateSource) {
      const trimmed = spectateSource.trim();
      if (!trimmed || /[\x00-\x20\x7f]/.test(trimmed)) {
        console.warn('Invalid spectate address');
        spectateState = 2;
      } else {
        const url = /^wss?:\/\//i.test(trimmed) ? trimmed : 'ws://' + trimmed;
        try {
          const ws = new WebSocket(url);
          ws.binaryType = 'arraybuffer';
          spectateSocket = ws;
          spectateState = 1;
          ws.addEventListener('message', event => {
            if (!(event.data instanceof ArrayBuffer)) { spectateState = 2; ws.close(); return; }
            const bytes = new Uint8Array(event.data);
            if (bytes.length > 32 * 1024 * 1024) { spectateState = 2; ws.close(); return; }
            spectateQueue.push(bytes);
          }, {signal: listeners.signal});
          ws.addEventListener('close', () => { spectateState = 2; }, {signal: listeners.signal});
          ws.addEventListener('error', () => { spectateState = 2; }, {signal: listeners.signal});
        } catch (error) {
          console.warn('Spectate unavailable', error);
          spectateState = 2;
        }
      }
    }
    function spectatePoll(ptr, capacity) {
      if (!spectateQueue.length) return spectateState === 2 ? -1 : 0;
      const msg = spectateQueue[0];
      const n = msg.length;
      if (Number(capacity) === n) {
        new Uint8Array(player.instance.exports.memory.buffer, Number(ptr), n).set(msg);
        spectateQueue.shift();
      }
      return n;
    }
    const pending = [];
    let reading = false, arrived, fileName = '';
    async function readNext() {
      if (reading || arrived) return;
      reading = true;
      while (pending.length && !arrived) {
        try {
          const file = pending.shift();
          const bytes = new Uint8Array(await file.arrayBuffer());
          if (bytes.length) arrived = {bytes, name: file.name};
        } catch (error) { console.warn('File unavailable', error); }
      }
      reading = false;
    }
    function receive(file) {
      if (!file) return;
      if (file.size > 256 * 1024 * 1024) { console.warn('File exceeds 256 MiB'); return; }
      pending.push(file);
      readNext();
    }
    const picker = document.getElementById('import') ?? document.createElement('input');
    picker.type = 'file';
    picker.addEventListener('change', () => {
      receive(picker.files[0]);
      picker.value = '';
      canvas.focus();
    }, {signal: listeners.signal});
    window.addEventListener('dragover', event => event.preventDefault(), {signal: listeners.signal});
    window.addEventListener('drop', event => {
      event.preventDefault();
      for (const file of event.dataTransfer?.files ?? []) receive(file);
      canvas.focus();
    }, {signal: listeners.signal});
    function readFile(ptr, capacity) {
      const file = linked ?? arrived?.bytes;
      if (!file) return 0;
      const n = file.length;
      if (Number(capacity) === n) {
        new Uint8Array(player.instance.exports.memory.buffer, Number(ptr), n).set(file);
        if (linked) linked = null;
        else { fileName = arrived.name; arrived = null; readNext(); }
      }
      return n;
    }
    function viewport(width, height) {
      canvas.width = width;
      canvas.height = height;
      if (!embedded) canvas.style.width = 'min(100vw, ' + (100 * width / height) + 'dvh)';
    }
    function offer(id, name, count, ptr, length, link, size) {
      let nav = document.getElementById(id);
      if (!nav) {
        nav = document.createElement('nav');
        nav.id = id;
        for (const label of ['Download', 'Replay']) {
          const anchor = document.createElement('a');
          anchor.textContent = label;
          nav.append(anchor);
        }
        canvas.after(nav);
        signal.addEventListener('abort', () => nav.remove());
      }
      const [download, play] = nav.querySelectorAll('a');
      const memory = player.instance.exports.memory.buffer;
      if (download.href) URL.revokeObjectURL(download.href);
      download.download = readText(name, count).split(/[\\/]/).pop() || 'game.penrec';
      const bytes = new Uint8Array(memory, Number(ptr), Number(length));
      const type = id === 'shot' ? 'image/png' : 'application/octet-stream';
      download.href = URL.createObjectURL(new Blob([bytes.slice()], {type}));
      if (play) play.hidden = !size;
      if (size) {
        play.href = location.origin + location.pathname + '#replay=' + readText(link, size);
        console.info('a link that replays ' + download.download + ': ' + play.href);
      } else play?.removeAttribute('href');
      if (!nav.querySelector('button')) {
        const close = document.createElement('button');
        close.textContent = 'Dismiss';
        close.addEventListener('click', () => {
          nav.hidden = true;
          URL.revokeObjectURL(download.href);
          download.removeAttribute('href');
          play?.removeAttribute('href');
          canvas.focus();
        }, {signal});
        nav.appendChild(close);
      }
      nav.hidden = false;
      // Preserve the link if the browser blocks automatic downloads.
      if (navigator.userActivation.isActive) download.click();
    }
    kernels = kernelDevices(fs, () => player.module);
    sound = soundDevice(audioContext, fs, () => player);
    // Pass device events to Goose in DOM order. The browser requires
    // the lock request itself to run inside the user gesture.
    const input = [];
    const text = new Uint8Array(16384);
    const encoder = new TextEncoder();
    let used = 0;
    function enqueue(kind, a = 0, b = 0, c = 0, d = 0) {
      if (input.length <= 5120) input.push(kind, a, b, c, d);
    }
    const signal = listeners.signal;
    if (window.PointerEvent) {
      // The generic canvas driver turns the first touch into a mouse.
      // Suppress that path here to avoid a second click.
      canvas.addEventListener('touchstart', event => {
        event.preventDefault();
        event.stopImmediatePropagation();
      }, {capture: true, passive: false, signal});
      ['pointerdown', 'pointermove', 'pointerup', 'pointercancel'].forEach((type, phase) => {
        canvas.addEventListener(type, event => {
          if (event.pointerType !== 'touch') return;
          if (type === 'pointerdown') {
            event.preventDefault();
            (typing ? field : canvas).focus({preventScroll: true});
          }
          const rect = canvas.getBoundingClientRect();
          if (!rect.width || !rect.height) return;
          enqueue(0, event.pointerId >>> 0, phase,
            (event.clientX - rect.left) * canvas.width / rect.width,
            (event.clientY - rect.top) * canvas.height / rect.height);
        }, {signal});
      });
    }
    window.addEventListener('mousemove', event => {
      const rect = canvas.getBoundingClientRect();
      if (!rect.width || !rect.height) return;
      const sx = canvas.width / rect.width, sy = canvas.height / rect.height;
      if (document.pointerLockElement === canvas) enqueue(2, event.movementX, event.movementY, sx, sy);
      else enqueue(1, (event.clientX - rect.left) * sx, (event.clientY - rect.top) * sy);
    }, {signal});
    let wantLock = false;
    function unlock() {
      wantLock = false;
      if (document.pointerLockElement === canvas) document.exitPointerLock();
    }
    document.addEventListener('pointerlockchange', event => {
      // The generic canvas driver releases any lock it didn't request.
      // Keep Pen's lock until the button comes up or the user exits it.
      if (document.pointerLockElement === canvas) {
        event.stopImmediatePropagation();
        if (!wantLock) unlock();
      }
    }, {signal});
    window.addEventListener('blur', unlock, {signal});
    signal.addEventListener('abort', unlock);
    window.addEventListener('mousedown', event => {
      if (event.target !== canvas || event.button < 0) return;
      if (event.button === 2) {
        wantLock = true;
        try { canvas.requestPointerLock?.()?.catch(() => {}); } catch { /* Optional. */ }
      }
      enqueue(3, event.button);
    }, {signal});
    window.addEventListener('mouseup', event => {
      if (event.button === 2) unlock();
      if (event.button >= 0) enqueue(4, event.button);
    }, {signal});
    canvas.addEventListener('contextmenu', event => event.preventDefault(), {signal});
    canvas.addEventListener('wheel', event => {
      event.preventDefault();
      const mode = event.deltaMode;
      enqueue(5, event.deltaY, mode, window.innerHeight);
    }, {passive: false, signal});
    function enqueueText(kind, value, a, b) {
      if (input.length > 5120) return;
      const {read, written} = encoder.encodeInto(value, text.subarray(used));
      if (read !== value.length) { input.length = 5125; return; }
      enqueue(kind, used, written, a, b);
      used += written;
    }
    const field = document.createElement('textarea');
    field.style.cssText = 'position:fixed;opacity:0;pointer-events:none;resize:none;border:0;margin:0;padding:0;font-size:16px';
    field.tabIndex = -1;
    field.autocomplete = 'off';
    field.setAttribute('aria-label', 'Game text input');
    document.body.appendChild(field);
    signal.addEventListener('abort', () => field.remove());
    let composing = false, typing = false;
    function finishComposition(value) {
      if (composing) enqueueText(8, '', 0);
      composing = false;
      if (value) enqueueText(9, value);
      field.value = '';
    }
    function textField(active, x, y, w, h) {
      if (active) {
        const rect = canvas.getBoundingClientRect();
        const sx = rect.width / canvas.width, sy = rect.height / canvas.height;
        field.style.left = rect.left + x * sx + 'px';
        field.style.top = rect.top + y * sy + 'px';
        field.style.width = Math.max(1, w * sx) + 'px';
        field.style.height = Math.max(1, h * sy) + 'px';
        if (!typing || document.activeElement === canvas) field.focus({preventScroll: true});
      } else if (typing) {
        finishComposition('');
        canvas.focus({preventScroll: true});
      }
      typing = !!active;
    }
    field.addEventListener('compositionstart', () => { composing = true; }, {signal});
    field.addEventListener('compositionend', event => finishComposition(event.data), {signal});
    field.addEventListener('input', event => {
      if (event.inputType === 'insertCompositionText' && composing) {
        enqueueText(8, field.value, field.selectionStart);
      } else if (event.inputType === 'insertText') {
        enqueueText(9, event.data ?? '');
      }
      if (!composing) field.value = '';
    }, {signal});
    const held = new Set(), shortcuts = [];
    const codes = new Map([['KeyP', 80], ['Period', 46], ['Comma', 44], ['KeyR', 82]]);
    let rejection = '';
    function transport(frame, paused, replaying) {
      if (!qualify) canvas.dataset.frame = String(frame);
      canvas.dataset.paused = String(Boolean(paused));
      canvas.dataset.replaying = String(Boolean(replaying));
    }
    // A modal can focus the accessibility tree. Consume keys after
    // controls have had the chance to handle their own arrow actions.
    for (const name of ['keydown', 'keyup']) {
      window.addEventListener(name, event => {
        if (event.isComposing || event.key === 'Process') return;
        if (name === 'keyup' && held.delete(event.code)) return;
        if (name === 'keydown' && event.ctrlKey && event.shiftKey &&
            !event.altKey && !event.metaKey && codes.has(event.code)) {
          event.preventDefault();
          held.add(event.code);
          if (shortcuts.length < 64) shortcuts.push(codes.get(event.code));
          return;
        }
        if (['Tab', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', '`'].includes(event.key) ||
            (!typing && event.key === ' ')) event.preventDefault();
        enqueueText(name === 'keydown' ? 6 : 7, event.key, +event.repeat,
          +(!typing && !event.ctrlKey && !event.metaKey));
      }, {signal});
    }
    window.addEventListener('blur', () => { held.clear(); enqueue(10); }, {signal});
    function readInput(ptr, len, bytes, size) {
      const n = input.length;
      if (!n) return 0;
      const fits = n <= Number(len) && used <= Number(size);
      if (fits) {
        const memory = player.instance.exports.memory.buffer;
        new Float64Array(memory, Number(ptr), n).set(input);
        if (used) new Uint8Array(memory, Number(bytes), used).set(text.subarray(0, used));
      }
      input.length = used = 0;
      return fits ? n / 5 : -1;
    }
    function readGamepads(ptr, len, buttons, axes) {
      if (!navigator.getGamepads) return 0;
      let list;
      try { list = navigator.getGamepads(); } catch { return -1; }
      const data = new Float64Array(player.instance.exports.memory.buffer, Number(ptr), Number(len));
      const stride = 2 + buttons + axes;
      let pos = 0;
      for (const device of list) {
        if (!device?.connected) continue;
        if (pos + stride > data.length) break;
        data[pos++] = device.index;
        data[pos++] = device.mapping === 'standard' ? 1 : 0;
        for (let i = 0; i < buttons; i++) data[pos++] = device.buttons[i]?.value ?? 0;
        for (let i = 0; i < axes; i++) data[pos++] = device.axes[i] ?? 0;
      }
      return pos / stride;
    }
    // Each call copies the input now. A promise must never hold a Wasm
    // view across a frame, a memory growth or a checkout reload.
    const decoder = new TextDecoder('utf-8', {ignoreBOM: true});
    function readText(ptr, len) {
      return decoder.decode(new Uint8Array(player.instance.exports.memory.buffer, Number(ptr), Number(len)).slice());
    }
    function openAddress(ptr, len) {
      try {
        return window.open(readText(ptr, len), '_blank', 'noopener,noreferrer') ? 1 : 0;
      } catch { return 0; }
    }
    const replies = [];
    async function clipboard(epoch, id, count, ptr, len) {
      try {
        let text = '';
        if (count < 0) text = await navigator.clipboard.readText();
        else await navigator.clipboard.writeText(readText(ptr, len));
        replies.push({epoch, id, ok: 1, count: Math.max(0, count), text});
      } catch { replies.push({epoch, id, ok: 0, count: 0, text: ''}); }
    }
    function clipboardPoll(epoch, header, size, ptr, len) {
      while (replies.length) {
        const reply = replies.shift();
        if (reply.epoch !== epoch) continue;
        const memory = player.instance.exports.memory.buffer;
        new Uint32Array(memory, Number(header), Number(size)).set([reply.id, reply.ok, reply.count]);
        const out = new Uint8Array(memory, Number(ptr), Number(len));
        return writeText(reply.text, out);
      }
      return -1;
    }
    function rumble(key, strongMagnitude, weakMagnitude, duration) {
      try {
        const device = Array.from(navigator.getGamepads()).find(p => p?.connected && p.index === Number(key));
        device?.vibrationActuator?.playEffect?.('dual-rumble', {
          strongMagnitude, weakMagnitude, duration, startDelay: 0,
        })?.catch(() => {});
      } catch { /* Optional, including when disabled by the embedding page. */ }
    }
    gpu = webGPU(() => player.instance.exports.memory, canvas);
    // The DOM transport is enabled only on the qualification page.
    // Copy both directions before returning to Wasm or its worker.
    let pendingRequest;
    function devtoolsRequest(ptr, count) {
      if (!qualify) return 0;
      if (!pendingRequest) {
        const input = canvas.getAttribute('data-devtools-request');
        if (input === null) return 0;
        canvas.removeAttribute('data-devtools-request');
        try {
          const query = JSON.parse(input);
          if (!Number.isInteger(query.operation) || query.operation < 0 || query.operation > 0xffffffff) {
            throw Error('qualification request needs an operation');
          }
          const args = ['a', 'b', 'c', 'd'].map(key =>
            typeof query[key] === 'number' && Number.isFinite(Math.fround(query[key])) ? query[key] : 0);
          const text = query.text === undefined ? '' : JSON.stringify(query.text);
          const points = Array.from(text, c => c.codePointAt(0));
          if (points.length > 16384) throw Error('qualification request is too large');
          pendingRequest = [query.operation, ...args, points.length, ...points];
        } catch (error) {
          canvas.dataset.devtoolsAnswer = JSON.stringify({status: 2, value: 0, text: error.message, values: []});
          return 0;
        }
      }
      const n = pendingRequest.length;
      if (Number(count) === n) {
        new Float32Array(player.instance.exports.memory.buffer, Number(ptr), n).set(pendingRequest);
        pendingRequest = undefined;
      }
      return n;
    }
    function devtoolsReply(ptr, count) {
      const lanes = new Float32Array(player.instance.exports.memory.buffer, Number(ptr), Number(count));
      const values = Array.from(lanes.subarray(4));
      const text = values.map(v => Number.isInteger(v) && v >= 0 && v <= 0x10ffff &&
        (v < 0xd800 || v > 0xdfff) ? String.fromCodePoint(v) : '\ufffd').join('');
      canvas.dataset.devtoolsAnswer = JSON.stringify({status: lanes[1], value: lanes[2], values, text});
    }
    let quiet = 0;
    for (const key of ['ready', 'packet', 'frame', 'events', 'pending', 'quality']) delete canvas.dataset[key];
    canvas.setAttribute('aria-busy', 'true');
    function drawn(frame, hash, ptr, length) {
      if (!qualify && canvas.dataset.ready) return;
      const pending = gpu.pending();
      const quality = qualify && readText(ptr, length);
      // Capture metadata before releasing the Wasm slice. Publish only
      // when the work submitted for this picture has actually finished.
      gpu.finished().then(() => {
        if (signal.aborted) return;
        quiet = pending ? 0 : quiet + 1;
        if (quiet === 3) canvas.dataset.ready = 'true';
        canvas.setAttribute('aria-busy', String(pending > 0));
        if (!qualify) return;
        canvas.dataset.frame = String(frame);
        canvas.dataset.packet = BigInt.asUintN(64, hash).toString(16).padStart(16, '0');
        canvas.dataset.quality = quality.replace(/\.0$/, '');
        canvas.dataset.pending = pending + ',0';
      });
    }
    // Keep only diagnostics since the most recent frame.
    let diagnostic = '';
    const env = {LANG: navigator.language, ...kernels.env};
    const lang = options.lang || new URLSearchParams(location.search).get('lang');
    if (lang) env.PEN_LOCALE = lang;
    if (embedded) {
      const scale = window.devicePixelRatio || 1;
      env.PEN_WEB_WIDTH = String(Math.round((canvas.clientWidth || canvas.width) * scale));
      env.PEN_WEB_HEIGHT = String(Math.round((canvas.clientHeight || canvas.height) * scale));
    }
    player = await loadPlayer(new URL('./player.wasm', import.meta.url).href, {
      // A browser bundle has no native checkout for the material editor.
      imports: { env: { ...gpu.imports, ...accessibility(() => player.instance.exports.memory, canvas, enqueue, signal),
        ...fileImports?.(fs, () => player.access),
        ...snapshotDevice(() => player.instance.exports.memory),
        ...(direct ? gameEngine(() => player.instance.exports.memory) : {}), pen_input: readInput, pen_text_field: textField, pen_gamepads: readGamepads, pen_rumble: rumble,
        pen_bake: (p, n) => development?.bake?.(player.instance.exports.memory, p, n, listeners.signal) ?? 0,
        pen_baked: (p, n) => development?.baked?.(player.instance.exports.memory, p, n) ?? 0,
        pen_asset_yield: suspend(() => globalThis.scheduler?.yield?.() ?? new Promise(r => setTimeout(r, 0))),
        pen_note: (p, n) => console.info(readText(p, n)),
        pen_rejection: (p, n) => { message.textContent = rejection = readText(p, n); },
        pen_devtools_request: devtoolsRequest, pen_devtools_reply: devtoolsReply,
        pen_qualify: () => qualify, pen_drawn: drawn,
        pen_events: (p, n) => { canvas.dataset.events = readText(p, n); },
        pen_shortcut: () => shortcuts.shift() ?? 0, pen_transport: transport,
        pen_viewport: viewport, pen_recording: offer.bind(null, 'recording'),
        pen_file_kind: () => !linked ? 0 : fragment ? 2 : 1,
        pen_file_name: (p, n) => writeText(fileName,
          new Uint8Array(player.instance.exports.memory.buffer, Number(p), Number(n))),
        pen_read_file: readFile, pen_choose: () => picker.click(),
        pen_spectate_active: () => spectateState ? 1 : 0, pen_spectate_poll: spectatePoll,
        pen_download: (image, ...args) => offer(image ? 'shot' : 'save', ...args),
        pen_open: openAddress, pen_clipboard: (...args) => { void clipboard(...args); }, pen_clipboard_poll: clipboardPoll, ...sound.imports, gs_os_realpath: () => -1n } },
      fs, canvas, audioContext, asyncFrame: true, memory64: true,
      captureOutput: false,
      env,
      onStderr: (_, text) => {
        diagnostic = (diagnostic + text).slice(-4096);
        console.error(text);
      },
      onFrame: () => {
        diagnostic = '';
        gpu.repaint();
        if (development) bundle = development();
        message.textContent = rejection;
        ready?.();
        ready = null;
      },
    });
    const result = await player.runAsync();
    if (result.aborted || result.exitCode) throw new Error(result.abortReason || result.stderr || diagnostic.trim() || 'Game exited');
    ready?.();
  } catch (error) {
    message.textContent = error.message;
    throw error;
  } finally {
    listeners.abort();
    try { spectateSocket?.close(); } catch {}
    kernels?.stop();
    await sound?.stop();
    gpu?.dispose();
    await player?.dispose();
    await audioContext?.close();
  }
}
