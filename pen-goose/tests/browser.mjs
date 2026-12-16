// Run a static export in isolation and compare canvas pixels with
// a native Goose capture. No test hooks are needed in the player.
import { browserArgs, observeCanvas } from './canvas.mjs';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs/promises';
import path from 'node:path';

// Delay the driver's own promises instead of introducing a test clock
// into the game. Hold completion of two pictures while repaints continue.
function observePacing() {
  const probe = window.pacing = { paints: 0, active: 0, starts: [], held: [], hold: true, outside: 0 };
  requestAnimationFrame(function paint() {
    probe.paints++;
    probe.painting = true;
    setTimeout(() => { probe.painting = false; }, 0);
    requestAnimationFrame(paint);
  });
  window.penOptions = {
    onDemandAssets: true, preloadMeshMaterials: ['warm.material.json', 'absent.material.json'],
    preloadInsetShaders: ['warm.wgsl'],
  };
  probe.warm = [];
  probe.cold = false;
  const warming = new WeakSet();
  const shader = GPUDevice.prototype.createShaderModule;
  GPUDevice.prototype.createShaderModule = function (descriptor) {
    const module = shader.call(this, descriptor);
    if (descriptor.code.includes('warm_marker')) warming.add(module);
    if (descriptor.code.includes('cold_marker')) probe.cold = true;
    return module;
  };
  const compile = GPUDevice.prototype.createRenderPipelineAsync;
  GPUDevice.prototype.createRenderPipelineAsync = async function (...args) {
    probe.starts.push({ paint: probe.paints, active: ++probe.active });
    try {
      const result = await compile.apply(this, args);
      if (warming.has(args[0].vertex.module)) {
        probe.warm.push(args[0].multisample.count);
        if (!probe.release) {
          probe.at = window.gpuPictures;
          await new Promise(resolve => { probe.release = resolve; });
        }
      }
      await new Promise(resolve => setTimeout(resolve, 70));
      return result;
    } finally { probe.active--; }
  };
  const done = GPUQueue.prototype.onSubmittedWorkDone;
  GPUQueue.prototype.onSubmittedWorkDone = function (...args) {
    return done.apply(this, args).then(() =>
      probe.hold ? new Promise(resolve => probe.held.push(resolve)) : undefined);
  };
  const acquire = GPUCanvasContext.prototype.getCurrentTexture;
  GPUCanvasContext.prototype.getCurrentTexture = function (...args) {
    if (!probe.painting) probe.outside++;
    return acquire.apply(this, args);
  };
}

async function checkPacing(page) {
  await page.waitForFunction(() => pacing.held.length >= 2, null, {timeout: 90000});
  const paints = await page.evaluate(() => pacing.paints);
  await page.waitForFunction(previous => pacing.paints >= previous + 5, paints);
  const { count, held, starts } = await page.evaluate(() => {
    pacing.hold = false;
    const pending = pacing.held.splice(0);
    for (const resolve of pending) resolve();
    return { count: window.gpuPictures, held: pending.length, starts: pacing.starts };
  });
  assert.equal(held, 2);
  assert.equal(count, 2, 'submitted a third picture before either completed');
  assert.ok(starts.length > 3, 'expected a backlog of pipelines');
  assert.ok(starts.every(s => s.active <= 3), 'too many simultaneous pipeline builds');
  assert.equal(new Set(starts.map(s => s.paint)).size, starts.length, 'multiple starts in one repaint');
  await page.waitForFunction(() => window.gpuPictures >= 4, null, {timeout: 90000});
  await page.waitForFunction(() => window.gpuPictures >= 12 && pacing.release);
  await page.waitForFunction(() => window.gpuPictures >= pacing.at + 3 && pacing.warm.length >= 2);
  const {warm, cold} = await page.evaluate(() => {
    pacing.release();
    return {warm: pacing.warm, cold: pacing.cold};
  });
  assert.equal(cold, false, 'unrequested material reached the device');
  assert.deepEqual(warm, [4, 4], 'missing main or inset pipeline');
  assert.equal(await page.evaluate(() => pacing.outside), 0, 'canvas acquired outside repaint');
}

const engine = process.env.PEN_WEB_BROWSER || 'chromium';
if (!['chromium', 'firefox', 'webkit'].includes(engine)) throw Error('Unknown PEN_WEB_BROWSER: ' + engine);
const playwright = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [site, expected, mode, nativePacket, ...extra] = process.argv.slice(2);
const types = {js:'text/javascript', html:'text/html', wasm:'application/wasm', json:'application/json'};
const requests = new Set();
const noJspi = process.env.PEN_WEB_WITHOUT === 'jspi';
function hideJspi() {
  delete WebAssembly.Suspending;
  delete WebAssembly.promising;
}
const server = http.createServer(async (req, res) => {
  try {
    const name = decodeURIComponent(new URL(req.url, 'http://localhost').pathname.slice(1)) || 'index.html';
    if (name.includes('\\') || name.split('/').some(s => !s || s === '.' || s === '..')) {
      res.writeHead(400).end();
      return;
    }
    const data = await fs.readFile(path.join(site, name));
    requests.add(name);
    // The static replay site relies on the service worker for isolation.
    if (noJspi && mode !== 'replay') {
      res.setHeader('Cross-Origin-Opener-Policy', 'same-origin');
      res.setHeader('Cross-Origin-Embedder-Policy', 'require-corp');
    }
    if (mode === 'keyboard' && name.endsWith('.br')) res.setHeader('Content-Encoding', 'br');
    res.setHeader('Content-type', types[name.split('.').at(-1)] || 'application/octet-stream');
    // Include mixer and kernel workers in the feature test.
    if (noJspi && name === 'device.js') res.write('(' + hideJspi.toString() + ')();\n');
    res.end(data);
  } catch { res.writeHead(404).end(); }
});
const browser = await playwright[engine].launch({
  executablePath: process.env.PEN_WEB_EXECUTABLE, headless: true,
  args: engine === 'chromium' ? browserArgs : [],
});
// Play a native recording at a different viewport from the exported site.
// Test both page transports against a native rendering of the last frame.
async function replay(page, url, errors) {
  const { deflateRawSync } = await import('node:zlib');
  const bytes = await fs.readFile(path.join(site, 'movie.penrec'));
  const fragment = deflateRawSync(bytes).toString('base64url');
  const target = 'data:image/png;base64,' + (await fs.readFile(expected)).toString('base64');
  await page.addInitScript(() => {
    window.picture = function () {
      if (this.canvas.dataset.paused === 'true') window.finalPicture = this.canvas.toDataURL();
    };
  });
  const drop = (name, data) => page.evaluate(([name, data]) => {
    const dataTransfer = new DataTransfer();
    dataTransfer.items.add(new File([new Uint8Array(data)], name));
    window.dispatchEvent(new DragEvent('drop', {dataTransfer}));
  }, [name, Array.from(data)]);
  await page.goto(url + '?qualify&replay=movie.penrec');
  await page.waitForFunction(() => {
    const data = document.querySelector('canvas').dataset;
    return data.frame === '21' && data.ready === 'true' && data.paused === 'true';
  });
  if (engine === 'webkit') assert.ok(await page.evaluate(() => crossOriginIsolated));
  if (noJspi) {
    assert.ok(await page.evaluate(() => crossOriginIsolated && !WebAssembly.Suspending));
    assert.ok(page.workers().some(worker => worker.url().endsWith('/device_worker.js')));
  }
  const result = await page.locator('canvas').evaluate(canvas => ({...canvas.dataset, busy: canvas.ariaBusy}));
  assert.equal(result.packet, nativePacket);
  assert.equal(result.pending, '0,0');
  assert.equal(result.busy, 'false');
  assert.match(result.quality, /^msaa=[14] scale=/);
  assert.ok(JSON.parse(result.events).some(e => e[0] === 1 && e[1] === 1114369));
  for (const suffix of ['?replay=movie.penrec', '#replay=' + fragment, '?case=drop']) {
    await page.goto(url + suffix);
    await page.click('button');
    if (suffix === '?case=drop') {
      await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) >= 3);
      assert.equal(await page.locator('canvas').getAttribute('width'), '960');
      await drop('game.penrec', bytes);
    }
    await page.waitForFunction(() => window.finalPicture || document.querySelector('output').textContent.includes('error'), null, {timeout: 20000});
    assert.deepEqual(errors, []);
    const position = await page.evaluate(() => {
      const canvas = document.querySelector('canvas');
      return [canvas.width, canvas.height, Number(canvas.dataset.frame)];
    });
    assert.deepEqual(position, [320, 240, 21]);
    const same = await page.evaluate(async reference => {
      async function pixels(src) {
        const image = new Image();
        image.src = src;
        await image.decode();
        const ctx = new OffscreenCanvas(image.width, image.height).getContext('2d');
        ctx.drawImage(image, 0, 0);
        return ctx.getImageData(0, 0, image.width, image.height).data;
      }
      const a = await pixels(window.finalPicture), b = await pixels(reference);
      return a.length === b.length && a.every((v, i) => i % 4 === 3 || v === b[i]);
    }, target);
    assert.ok(same, 'replay differs from native player');
    await page.keyboard.press('Control+Shift+p');
    await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) > 21);
  }
  const save = Buffer.from(bytes.subarray(0, 20 + 4*bytes.readUInt32LE(16)));
  save.write('GDEVSAVE');
  const quicksave = () => page.evaluate(async () => {
    const db = await new Promise((resolve, reject) => {
      const open = indexedDB.open('pen', 1);
      open.onsuccess = () => resolve(open.result);
      open.onerror = () => reject(open.error);
    });
    try {
      return await new Promise((resolve, reject) => {
        const get = db.transaction('saves').objectStore('saves').get('/:pen.quicksave');
        get.onsuccess = () => resolve(Array.from(get.result ?? []));
        get.onerror = () => reject(get.error);
      });
    } finally { db.close(); }
  });
  const start = await page.evaluate(() => Number(document.querySelector('canvas').dataset.frame));
  await drop('game.save', save);
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n + 4, start);
  assert.deepEqual(Buffer.from(await quicksave()), save);
  // This is a valid save with the right schema but only two state lanes.
  const refused = Buffer.from(save.subarray(0, 28));
  refused.writeUInt32LE(2, 16);
  refused.writeFloatLE(2, 20);
  refused.writeFloatLE(.5, 24);
  await drop('refused.save', refused);
  const mismatch = Buffer.from(bytes);
  mismatch.writeUInt32LE(42, 12);
  const current = await page.evaluate(() => Number(document.querySelector('canvas').dataset.frame));
  await drop('wrong.penrec', mismatch);
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n + 4, current);
  assert.deepEqual(Buffer.from(await quicksave()), save);
  assert.ok(errors.some(e => e.includes('could not restore recording')));
  assert.ok(errors.some(e => e.includes('imported save refused')), errors.join('\n'));
  errors.length = 0;
  await fs.writeFile(path.join(site, 'linked.save'), save);
  await page.goto(url + '?replay=linked.save');
  await page.click('button');
  await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) > 2);
  assert.ok(errors.some(e => e.includes('could not read replay')));
  assert.deepEqual(Buffer.from(await quicksave()), save);
  errors.length = 0;
  await page.goto(url + '?case=mismatch#replay=' + deflateRawSync(mismatch).toString('base64url'));
  await page.click('button');
  await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) > 2);
  assert.ok(errors.some(e => e.includes('could not restore recording')));
  assert.equal(await page.locator('canvas').getAttribute('data-replaying'), 'false');
  console.log('[PASS] browser link, fragment and dropped replay, save persistence and refused loads');
}

async function spectate(page, url, errors) {
  const wsUrl = nativePacket;
  const [targetFrame, expectedPacket] = extra;
  await page.addInitScript(() => {
    window.picture = function () { window.lastPicture = this.canvas.toDataURL(); };
  });
  await page.goto(url + '?qualify&spectate=' + encodeURIComponent(wsUrl));
  await page.waitForFunction(want => {
    const data = document.querySelector('canvas').dataset;
    return data.frame === want && data.paused === 'true' && Boolean(window.lastPicture);
  }, targetFrame, {timeout: 30000, polling: 20});
  if (noJspi) {
    assert.ok(await page.evaluate(() => crossOriginIsolated && !WebAssembly.Suspending));
    assert.ok(page.workers().some(worker => worker.url().endsWith('/device_worker.js')));
  }
  const info = await page.evaluate(() => {
    const canvas = document.querySelector('canvas');
    return {w: canvas.width, h: canvas.height, ...canvas.dataset};
  });
  assert.deepEqual([info.w, info.h], [320, 240]);
  assert.equal(info.frame, targetFrame);
  assert.equal(info.paused, 'true');
  assert.equal(info.replaying, 'false');
  if (expectedPacket) assert.equal(info.packet, expectedPacket);
  assert.deepEqual(errors, []);
  // Wait briefly if a live broadcaster is still writing its final --shot PNG.
  let refBytes;
  for (let i = 0; i < 100; i++) {
    try { refBytes = await fs.readFile(expected); if (refBytes.length > 8) break; } catch {}
    await new Promise(r => setTimeout(r, 50));
  }
  assert.ok(refBytes?.length > 8, 'missing broadcaster reference PNG');
  const target = 'data:image/png;base64,' + refBytes.toString('base64');
  const same = await page.evaluate(async reference => {
    async function pixels(src) {
      const image = new Image();
      image.src = src;
      await image.decode();
      const ctx = new OffscreenCanvas(image.width, image.height).getContext('2d');
      ctx.drawImage(image, 0, 0);
      return ctx.getImageData(0, 0, image.width, image.height).data;
    }
    const a = await pixels(window.lastPicture), b = await pixels(reference);
    return a.length === b.length && a.every((v, i) => i % 4 === 3 || v === b[i]);
  }, target);
  assert.ok(same, 'spectate final frame differs from broadcaster');
  console.log('[PASS] browser spectate matched broadcaster viewport, frame, hash and pixels');
}

async function pageSaves(page, url, errors) {
  if (noJspi) await page.addInitScript(() => {
    // A notify from a previous reply can arrive after the next request.
    // Wake a blocked player without publishing another frame result.
    const post = Worker.prototype.postMessage;
    Worker.prototype.postMessage = function (data, ...rest) {
      if (data?.control instanceof Int32Array) {
        let polls = 0;
        this.addEventListener('message', ({data: request}) => {
          if (request?.name === 'gs_gfx_frame' && ++polls >= 6 && !window.extraWake) {
            window.extraWake = Atomics.notify(data.control, 0);
          }
        });
      }
      return post.call(this, data, ...rest);
    };
  });
  await page.addInitScript(() => {
    const db = new Promise((resolve, reject) => {
      const open = indexedDB.open('pen', 1);
      open.onupgradeneeded = () => open.result.createObjectStore('saves');
      open.onsuccess = () => resolve(open.result);
      open.onerror = () => reject(open.error);
    });
    window.snapshot = async (name, write) => {
      const database = await db;
      const store = database.transaction('saves', write ? 'readwrite' : 'readonly').objectStore('saves');
      return new Promise((resolve, reject) => {
        const request = write ? store.put(new Uint8Array(write), name) : store.get(name);
        request.onerror = () => reject(request.error);
        request.onsuccess = () => {
          if (!request.result || write) return resolve(null);
          const data = request.result;
          const view = new DataView(data.buffer);
          resolve([data.length, view.getFloat32(20, true), view.getFloat32(data.length - 4, true)]);
        };
      });
    };
  });
  await page.goto(url);
  const seed = Buffer.alloc(24);
  seed.write('GDEVSAVE');
  for (const i of [8, 12, 16]) seed.writeUInt32LE(1, i);
  seed.writeFloatLE(100, 20);
  if (mode === 'restore') {
    await page.evaluate(bytes => snapshot('/:pen.quicksave', bytes), Array.from(seed));
    await page.click('button');
    const frame = () => Number(document.querySelector('canvas').dataset.frame);
    await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) >= 3);
    const before = await page.evaluate(frame);
    const diagnostic = /could not load pen\.quicksave: .*header\.clear\.r at frame lane 52: expected a finite float32, got NaN/;
    const message = await page.locator('#status').textContent();
    assert.match(message, diagnostic, JSON.stringify([message, errors.slice(-3)]));
    await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n + 2, before);
    assert.equal(await page.locator('#status').textContent(), message);
    assert.deepEqual(await page.evaluate(() => snapshot('/:pen.quicksave')), [24, 100, 100]);
    console.log('[PASS] browser keeps the restore diagnostic visible while the previous game runs');
    return;
  }
  await page.evaluate(bytes => snapshot('/:pen.autosave', bytes), Array.from(seed));
  await page.click('button');
  await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) >= 3, null, {timeout: 30000});
  const size = 6*1024*1024 + 20;
  assert.deepEqual(await page.evaluate(() => snapshot('/:pen.quicksave')), [size, 102, 23]);
  const deadline = Date.now() + 15000;
  while ((await page.evaluate(() => snapshot('/:pen.autosave')))[0] !== size) {
    assert.ok(Date.now() < deadline, 'missing periodic snapshot');
    await new Promise(resolve => setTimeout(resolve, 250));
  }
  // A slow worker can still be processing the snapshot when the key
  // arrives. Record delivery separately from the player's acknowledgement.
  await page.evaluate(() => {
    window.pauseKey = null;
    window.addEventListener('keydown', event => {
      if (event.code === 'KeyP') {
        window.pauseKey = {ctrl: event.ctrlKey, shift: event.shiftKey, handled: event.defaultPrevented};
      }
    });
  });
  await page.locator('canvas').press('Control+Shift+p');
  try {
    await page.waitForFunction(() => document.querySelector('canvas').dataset.paused === 'true');
  } catch (error) {
    const state = await page.evaluate(() => ({
      woken: window.extraWake, key: window.pauseKey, frame: document.querySelector('canvas').dataset.frame,
      status: document.querySelector('#status').textContent, visibility: document.visibilityState,
    }));
    throw new Error('Pause after autosave failed ' + JSON.stringify({state, errors}), {cause: error});
  }
  if (noJspi) assert.equal(await page.evaluate(() => window.extraWake), 1);
  const [, start, last] = await page.evaluate(() => snapshot('/:pen.autosave'));
  assert.ok(start >= 102);
  assert.equal(last, 23);
  await page.reload();
  await page.click('button');
  await page.waitForFunction(() => Number(document.querySelector('canvas').dataset.frame) >= 3, null, {timeout: 15000});
  assert.deepEqual(await page.evaluate(() => snapshot('/:pen.quicksave')), [size, start + 2, 23]);
  assert.deepEqual(errors, []);
  console.log('[PASS] browser native-compatible IndexedDB startup, 6 MiB quicksave, autosave and reload');
}

async function staticConsole(page, url, errors) {
  await page.addInitScript(() => {
    localStorage.setItem('pen.preferences', '[0.375]');
    localStorage.setItem('pen.engine-preferences', '[2,0.5,1.25,1]');
    localStorage.setItem('pen.bindings', JSON.stringify({actions: [
      {index: 0, name: 'jump', kind: 'button', defaults: [[0, 32, 1]]},
    ]}));
  });
  await page.goto(url + '?qualify');
  await page.waitForSelector('#shot a[download][href]');
  await page.focus('canvas');
  await page.keyboard.press('Space');
  await page.waitForFunction(() => JSON.parse(document.querySelector('canvas').dataset.events)
    .some(e => e[0] === 19 && e[1] === 0 && e[2] === 1));
  const events = await page.locator('canvas').evaluate(c => JSON.parse(c.dataset.events));
  for (const [index, value] of [[0, .375], [64, 2], [65, .5], [66, 1.25], [67, 1]]) {
    assert.ok(events.some(e => e[0] === 10 && e[1] === index && e[2] === value), JSON.stringify(events));
  }
  for (const [id, magic] of [['recording', 'PENREC'], ['save', 'GDEVSAVE'], ['shot', 'PNG']]) {
    const data = await page.locator('#' + id + ' a[download]').evaluate(async link => {
      const file = await (await fetch(link.href)).arrayBuffer();
      return Array.from(new Uint8Array(file, 0, 8));
    });
    assert.ok(Buffer.from(data).toString('ascii').includes(magic), id);
  }
  assert.deepEqual(errors, []);
  console.log('[PASS] static plugin console, recording, save, screenshot, preferences and action bindings');
}

// Listen after the real worklet. Hold the game on the first audio packet,
// then compare the independently rendered samples with the desktop mixer.
async function checkSpeaker(browser, url, expected, mode) {
  const page = await browser.newPage();
  if (noJspi) await page.addInitScript(hideJspi);
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  await page.addInitScript(() => {
    const resume = AudioContext.prototype.resume;
    AudioContext.prototype.resume = async function () {
      await resume.call(this);
      const code = `
        class Tap extends AudioWorkletProcessor {
          process([[left, right]]) {
            if (right) this.port.postMessage([currentFrame, left, right]);
            return true;
          }
        }
        registerProcessor('tap', Tap);`;
      await this.audioWorklet.addModule(URL.createObjectURL(new Blob([code], {type: 'text/javascript'})));
      const tap = new AudioWorkletNode(this, 'tap');
      tap.connect(this.destination);
      const connect = AudioNode.prototype.connect;
      AudioNode.prototype.connect = function (node, ...args) {
        if (node === this.context.destination && this instanceof AudioWorkletNode) connect.call(this, tap);
        return connect.call(this, node, ...args);
      };
      window.pcm = [];
      window.active = [];
      tap.port.onmessage = ({data: [frame, left, right]}) => {
        const playing = left.some(x => Math.abs(x) > 0.00001);
        if (!playing && !pcm.length) return;
        active.push([frame, playing]);
        // The 50 ms pre-roll ends partway through a render quantum.
        const first = pcm.length ? 0 : 2400 % left.length;
        for (let i = first; i < left.length && pcm.length < 4800; i++) pcm.push(left[i], right[i]);
      };
    };
    const send = Worker.prototype.postMessage;
    window.pageAudioHops = 0;
    const NativeWorker = window.Worker;
    window.Worker = class extends NativeWorker {
      constructor(...args) {
        super(...args);
        this.addEventListener('message', ({data}) => {
          if (data && (data.path || data.segment)) window.pageAudioHops++;
        });
      }
    };
    Worker.prototype.postMessage = function (msg, ...args) {
      if (msg?.packet) window.requestAnimationFrame = () => 0;
      return send.call(this, msg, ...args);
    };
  });
  await page.goto(url);
  await page.click('button');
  await page.waitForFunction(() => window.pcm?.length === 4800 ||
    !['', 'Loading…'].includes(document.querySelector('output').textContent), null, {timeout: 20000, polling: 20});
  const pcm = await fs.readFile(expected);
  const samples = await page.evaluate(() => window.pcm);
  assert.equal(samples.length, pcm.length / 4, errors.join('\n'));
  for (let i = 0; i < samples.length; i++) {
    const want = pcm.readFloatLE(i * 4);
    assert.ok(Math.abs(samples[i] - want) < 0.000002, `speaker sample ${i} in ${mode} got ${samples[i]}, expected ${want}`);
  }
  assert.equal(await page.evaluate(() => window.pageAudioHops), 0,
    `unexpected page-thread file or Opus hop in speaker ${mode}`);
  if (mode === 'mix' || mode === 'stream') {
    // A held repaint still permits timers to run. Block the page itself for
    // longer than the entire output queue and sample the sustained synth or
    // streaming Ogg Opus track.
    const start = await page.evaluate(() => {
      const first = active.at(-1)[0];
      const until = performance.now() + 300;
      while (performance.now() < until) {}
      return first;
    });
    await page.waitForFunction(n => active.at(-1)[0] >= n + 12000, start, {timeout: 5000, polling: 20});
    const rendered = await page.evaluate(n =>
      active.filter(([frame, signal]) => frame >= n && frame < n + 12000 && signal).length, start);
    assert.ok(rendered >= 75, `only ${rendered} active quanta during a stalled page in ${mode}`);
    assert.equal(await page.evaluate(() => window.pageAudioHops), 0,
      `page-thread file or Opus hop during stalled ${mode}`);
  }
  assert.deepEqual(errors, []);
  console.log(`[PASS] browser speaker ${mode} matched ${samples.length} desktop audio samples`);
  await page.close();
}

async function exercise() {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const page = await browser.newPage({ locale: mode === 'locale' ? 'pt-BR' : mode === 'access' ? 'ar' : 'en-US', viewport: {width: 960, height: 640} });
  const errors = [];
  const workers = new Set();
  page.on('worker', worker => workers.add(new URL(worker.url()).pathname));
  page.on('pageerror', err => errors.push(err.message));
  page.on('console', msg => { if (msg.type() === 'error') errors.push(msg.text()); });
  if (noJspi) await page.addInitScript(hideJspi);
  if (mode === 'console') return staticConsole(page, 'http://127.0.0.1:' + server.address().port + '/', errors);
  if (mode === 'saves' || mode === 'restore') return pageSaves(page, 'http://127.0.0.1:' + server.address().port + '/', errors);
  await page.addInitScript(observeCanvas);
  if (mode === 'replay') return replay(page, 'http://127.0.0.1:' + server.address().port + '/', errors);
  if (mode === 'spectate') return spectate(page, 'http://127.0.0.1:' + server.address().port + '/', errors);
  if (mode === 'webgpu') await page.addInitScript(observePacing);
  await page.addInitScript(mode => {
    // Observe real child instances, independent of how the player is loaded.
    // Force one engine refusal before instantiation to exercise fallback.
    const game = module => module instanceof WebAssembly.Module &&
      WebAssembly.Module.imports(module).some(i => ['pen:guest/1', 'squid:host/1'].includes(i.module));
    const instantiate = WebAssembly.instantiate;
    window.games = [];
    WebAssembly.instantiate = async function (...args) {
      // Native reference pictures run at 60 Hz. Drive the same elapsed
      // times here, except for the guest that checks uneven intervals.
      if (args[1]?.env?.gs_os_clock_ns) {
        args[1].env.gs_os_clock_ns = mode === 'gamepads'
          ? () => BigInt(1000 + 10 * window.draws + (window.draws >= 2 ? 115 : 0)) * 1000000n
          : () => 1000000000n + BigInt(window.draws) * 1000000000n / 60n;
      }
      const instance = await instantiate.apply(this, args);
      if (game(args[0])) window.games.push(instance);
      return instance;
    };
    if (mode === 'services') {
      const compile = WebAssembly.compile;
      WebAssembly.compile = async function (...args) {
        const module = await compile.apply(this, args);
        if (game(module)) {
          window.refused = true;
          throw new WebAssembly.CompileError('guest engine unavailable');
        }
        return module;
      };
    }
    window.ticks = [];
    window.draws = 0;
    window.samples = [];
    if (mode === 'kernels') Object.defineProperty(navigator, 'hardwareConcurrency', { value: 3 });
    if (mode === 'services') {
      window.links = [];
      window.open = (...args) => { window.links.push(args); return args[0].endsWith('a') ? null : {}; };
      let reads = 0;
      Object.defineProperty(navigator, 'clipboard', {value: {
        async writeText(text) { window.copied = text; },
        async readText() {
          if (++reads % 2 === 0) throw new Error('denied');
          return window.copied;
        },
      }});
    }
    if (mode === 'gamepads') {
      window.rumbles = [];
      const device = (index, mapping, values, axes) => ({
        index, mapping, connected: true, axes,
        buttons: values.map(value => ({ value })),
        vibrationActuator: { playEffect(type, settings) {
          window.rumbles.push([window.draws, index, type, settings]);
          return Promise.resolve('complete');
        } },
      });
      navigator.getGamepads = () => {
        if (!window.draws) return [];
        const held = device(9, '', [0, 0, 0.5], [0.05, 0]);
        if (window.draws === 1) return [null, device(4, 'standard', [1], [0.6, 0.8]), held];
        if (window.draws === 2) return [null, null, held];
        return [null, device(7, 'standard', [], []), held];
      };
    }
    window.dispatches = 0;
    if (['decals', 'weighted', 'temporal'].includes(mode)) {
      window.receivers = 0;
      window.layers = 0;
      const begin = GPUCommandEncoder.prototype.beginRenderPass;
      GPUCommandEncoder.prototype.beginRenderPass = function (...args) {
        const attachment = args[0].depthStencilAttachment;
        if (args[0].colorAttachments.length === 2) window.layers++;
        if (attachment?.depthReadOnly && attachment.stencilReadOnly) window.receivers++;
        return begin.apply(this, args);
      };
    }
    if (['webgpu', 'animation', 'particles', 'indirect', 'rays', 'reservoirs', 'uncover', 'retest', 'reverse', 'outline', 'radiance', 'swarm', 'cluster', 'batches'].includes(mode)) {
      const dispatch = GPUComputePassEncoder.prototype.dispatchWorkgroups;
      GPUComputePassEncoder.prototype.dispatchWorkgroups = function (...args) {
        window.dispatches++;
        return dispatch.apply(this, args);
      };
    }
    if (mode === 'reservoirs') {
      const create = GPUDevice.prototype.createBuffer;
      GPUDevice.prototype.createBuffer = function (descriptor) {
        if (descriptor.size === 960 * 640 * 64 && descriptor.usage & GPUBufferUsage.STORAGE) {
          window.fullGrid = true;
        }
        return create.call(this, descriptor);
      };
    }
    if (['audio', 'mix', 'stream'].includes(mode)) {
      // Feed the reference sequence at exactly 60 Hz. After comparing
      // three blocks, hold all repaints and advance only the audio device.
      history.replaceState(null, '', '?audio-latency=balanced');
      const raf = window.requestAnimationFrame.bind(window);
      const clock = window.audioClock = {time: 0, held: false, published: 0, starts: []};
      window.requestAnimationFrame = callback => raf(function tick(timestamp) {
        if (clock.held) { clock.parked = true; return; }
        if (clock.published > clock.starts.length) return raf(tick);
        callback(timestamp);
      });
      // A worker can take several tasks to return from a repaint or mix a
      // block. Keep the controlled 60 Hz clock synchronized with each packet.
      window.pageAudioHops = 0;
      const NativeWorker = window.Worker;
      window.Worker = class extends NativeWorker {
        constructor(...args) {
          super(...args);
          this.addEventListener('message', ({data}) => {
            if (data && (data.path || data.segment)) window.pageAudioHops++;
          });
        }
        postMessage(msg, ...args) {
          // A repaint or a publish request can precede the mixer packet
          // by several tasks. If a timer sees the new time in that gap it
          // fills the next block with the previous frame's voice settings.
          // Advance the test clock and its snapshot together on both paths.
          if (msg?.packet && msg.clock) {
            clock.time = clock.published++ / 60;
            msg.clock.time = clock.time;
          }
          return super.postMessage(msg, ...args);
        }
      };
      window.AudioContext = class extends AudioContext {
        constructor(options) {
          super(options);
          clock.hint = options.latencyHint;
        }
        // Exercise the scheduled-buffer fallback on the controlled clock.
        get audioWorklet() { return undefined; }
        get currentTime() { return clock.time; }
      };
    }
    const play = AudioBufferSourceNode.prototype.start;
    AudioBufferSourceNode.prototype.start = function (...args) {
      if (window.audioClock) audioClock.starts.push(args[0]);
      if (this.buffer && window.samples.length < 4800) {
        const l = this.buffer.getChannelData(0);
        const r = this.buffer.getChannelData(1);
        for (let i = 0; i < l.length; i++) window.samples.push(l[i], r[i]);
      }
      return play.apply(this, args);
    };
    window.picture = function () {
      window.draws++;
      if (mode === 'gamepads') {
        const memory = window.games[0].exports['squid:memory'];
        window.ticks.push(new DataView(memory.buffer).getFloat32(32780, true));
        const rect = this.canvas.getBoundingClientRect();
        const touch = (type, pointerId, x) => this.canvas.dispatchEvent(new PointerEvent(type, {
          pointerType: 'touch', pointerId, cancelable: true,
          clientX: rect.left + rect.width * x / this.canvas.width,
          clientY: rect.top + rect.height * 80 / this.canvas.height,
        }));
        switch (window.draws) {
          case 11: {
            const field = document.activeElement;
            field.dispatchEvent(new CompositionEvent('compositionstart'));
            field.value = 'か';
            field.dispatchEvent(new InputEvent('input', {inputType: 'insertCompositionText'}));
            break;
          }
          case 12:
            if (document.activeElement !== this.canvas) throw new Error('text field retained focus');
            break;
          case 9: {
            const field = document.activeElement;
            if (field.tagName !== 'TEXTAREA') throw new Error('missing focused input field');
            const area = field.getBoundingClientRect();
            if (area.left !== rect.left + 20 || area.top !== rect.top + 10 ||
                area.width !== 60 || area.height !== 15) throw new Error('incorrect IME bounds');
            field.dispatchEvent(new CompositionEvent('compositionstart'));
            field.value = '😀漢';
            field.setSelectionRange(2, 2);
            field.dispatchEvent(new InputEvent('input', {inputType: 'insertCompositionText'}));
            field.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true, key: 'Process', isComposing: true}));
            field.dispatchEvent(new CompositionEvent('compositionend', {data: '😁字'}));
            break;
          }
          case 10: {
            const field = document.activeElement;
            field.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true, key: 'é', code: 'KeyE'}));
            field.dispatchEvent(new InputEvent('input', {inputType: 'insertText', data: 'é\n'}));
            field.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true, key: 'é', code: 'KeyE', repeat: true}));
            field.dispatchEvent(new InputEvent('input', {inputType: 'insertText', data: 'é'}));
            field.dispatchEvent(new KeyboardEvent('keyup', {bubbles: true, key: 'é', code: 'KeyE'}));
            break;
          }
          case 8: {
            // Half-width canvas, so relative motion scales by two but
            // the guest still sees the raw device motion in CSS pixels.
            this.canvas.style.width = '480px';
            const bounds = this.canvas.getBoundingClientRect();
            const mouse = (type, options = {}) => this.canvas.dispatchEvent(new MouseEvent(type, {
              bubbles: true, clientX: bounds.left + 60, clientY: bounds.top + 40, ...options,
            }));
            let locked = null;
            Object.defineProperty(document, 'pointerLockElement', {get: () => locked});
            this.canvas.requestPointerLock = () => { locked = this.canvas; };
            document.exitPointerLock = () => { locked = null; };
            mouse('mousemove');
            mouse('mousedown', {button: 2});
            mouse('mousemove', {movementX: -4, movementY: 3});
            mouse('mouseup', {button: 2});
            for (const [deltaMode, deltaY] of [[0, 3.5], [1, -2], [2, 1]]) {
              this.canvas.dispatchEvent(new WheelEvent('wheel', {deltaMode, deltaY, cancelable: true}));
            }
            mouse('mousemove');
            break;
          }
          case 4: touch('pointerdown', 27, 120); touch('pointerdown', 5, 240); break;
          case 5: touch('pointermove', 5, 360); break;
          case 6: touch('pointerup', 5, 372); touch('pointercancel', 27, 120); break;
          case 7: touch('pointermove', 27, 84); touch('pointerdown', 8, 120); touch('pointerup', 8, 132); break;
        }
      }
      if (window.draws === 1 && mode === 'keyboard') {
        this.canvas.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true, code: 'ArrowRight', key: 'ArrowRight'}));
      }
      if (mode === 'undo' && window.draws <= 3) {
        this.canvas.dispatchEvent(new KeyboardEvent(window.draws === 2 ? 'keyup' : 'keydown',
          {bubbles: true, code: 'ArrowRight', key: 'ArrowRight'}));
      }
      if (mode === 'kernels') {
        const color = new Uint8Array(4);
        this.readPixels(0, 0, 1, 1, this.RGBA, this.UNSIGNED_BYTE, color);
        if (color[0] > 128) window.frame = this.canvas.toDataURL();
        return;
      }
      if (window.draws === (mode === 'services' ? 2 : mode === 'gamepads' ? 13 : mode === 'undo' ? 6 : mode === 'keyboard' ? 5 : ['animation', 'cameras'].includes(mode) ? 3 : ['locale', 'video', 'webgpu', 'decals', 'weighted', 'temporal', 'reflections', 'solids', 'particles', 'indirect', 'rays', 'reservoirs', 'uncover', 'retest', 'reverse'].includes(mode) ? 2 : 1)) window.frame = this.canvas.toDataURL();
    };
  }, mode);
  await page.goto('http://127.0.0.1:' + server.address().port + (mode === 'access' ? '/?qualify' : '/'));
  if (mode !== 'access') await page.click('button');
  await page.waitForFunction(mode =>
    (window.frame && (!['audio', 'mix', 'stream'].includes(mode) || window.samples.length >= 4800)) ||
    !['', 'Loading…'].includes(document.querySelector('output').textContent), mode, {timeout: 90000});
  if (mode === 'rejection') {
    await page.waitForFunction(() => document.querySelector('#status').textContent.includes('header.clear.r'));
    const diagnostic = /header\.clear\.r at frame lane 52: expected a finite float32, got NaN/;
    const message = await page.locator('#status').textContent();
    assert.match(message, diagnostic);
    assert.doesNotMatch(message, /game paused/);
    assert.match(errors.join('\n'), diagnostic);
    assert.equal(await page.evaluate(() => window.draws), 1);
    console.log('[PASS] browser stops production on the first invalid frame and shows the failing lane');
    return;
  }
  if (mode === 'trap') {
    if (noJspi) assert.ok(workers.has('/call_worker.js'));
    else assert.equal(await page.evaluate(() => window.games.length), 1);
    const consoleText = errors.join('\n');
    const pageText = await page.locator('output').textContent();
    for (const log of [consoleText, pageText]) {
      if (expected === '-') {
        assert.match(log, /panic: "Bench seat"/);
      } else {
        const frames = JSON.parse(expected);
        assert.ok(log.includes('guest backtrace:'), log);
        for (const frame of frames) assert.ok(log.includes(frame), log);
        // A failed launch can be logged by both the guest and the page.
        const traces = log.split('guest backtrace:').slice(1);
        for (const trace of traces) {
          assert.equal(trace.split('at src/').length - 1, 2, log);
          assert.doesNotMatch(trace, /\n\s*3:\s+0x/);
        }
      }
    }
    console.log(expected === '-' ? '[PASS] compiled guest trap location on the page and in the console' :
                                  '[PASS] compiled guest source map and stack on the page and in the console');
    return;
  }
  if (mode === 'access') {
    const tree = page.locator('[aria-label="Game interface"]');
    assert.equal(await tree.count(), 1);
    assert.equal(await tree.getAttribute('lang'), 'ar');
    assert.equal(await tree.getAttribute('dir'), 'rtl');
    assert.equal(await page.locator('[aria-label="Captions"]').textContent(), 'Chime');
    assert.equal(await page.locator('canvas').evaluate(el => el.style.cursor), 'none');
    const play = tree.locator('[aria-label="Play"]');
    assert.equal(await play.getAttribute('inert'), '');
    assert.equal(await play.getAttribute('aria-checked'), 'false');
    const dialog = tree.locator('[role="dialog"][aria-modal="true"]');
    assert.equal(await dialog.locator('[role="listbox"] [role="option"]').getAttribute('aria-selected'), 'true');
    assert.equal(await dialog.locator('[aria-label="Unavailable"]').getAttribute('aria-disabled'), 'true');
    assert.equal(await tree.locator('#pen-ui-8, #pen-ui-9').count(), 0);
    const slider = dialog.locator('[role="slider"]');
    assert.equal(await slider.getAttribute('aria-description'), 'Music');
    assert.equal(await slider.getAttribute('aria-valuetext'), 'Medium');
    assert.equal(await slider.getAttribute('aria-valuenow'), '50');
    const focused = () => page.evaluate(() => document.activeElement?.id);
    assert.equal(await focused(), 'pen-ui-3');
    await page.evaluate(() => {
      window.old = document.getElementById('pen-ui-10');
      document.getElementById('pen-ui-1').click();
      document.getElementById('pen-ui-7').click();
      window.old.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowRight', bubbles: true}));
    });
    await page.waitForSelector('#pen-ui-10[aria-valuenow="60"]', {state:'attached', timeout:5000});
    assert.equal(await focused(), 'pen-ui-3');
    assert.equal(await page.evaluate(() => window.old.isConnected), false);
    // Unhandled keys still belong to the game when a modal holds focus.
    // The slider arrow above was consumed and produced only a UI action.
    await page.keyboard.press('Space');
    await page.waitForFunction(() => {
      const events = JSON.parse(document.querySelector('canvas').dataset.events);
      return events.some(([tag, key]) => tag === 2 && key === 32);
    }, null, {timeout: 5000});
    await dialog.waitFor({state: 'detached', timeout: 5000});
    assert.equal(await page.evaluate(() => document.activeElement.tagName), 'CANVAS');
    const events = await page.evaluate(() => JSON.parse(document.querySelector('canvas').dataset.events));
    assert.deepEqual(events.filter(([tag]) => tag === 1), [[1, 32, 0, 0, 0]]);
    assert.equal(events.filter(([tag, action, id]) => tag === 12 && action === 3 && id === 10).length, 1);
  }
  if (mode === 'keyboard') {
    assert.ok(requests.has('player.wasm.br') && !requests.has('player.wasm'));
    const live = await page.evaluate(() => window.frame);
    await page.mouse.move(360, 250);
    await page.mouse.down({button: 'right'});
    await page.waitForFunction(() => document.pointerLockElement === document.querySelector('canvas'));
    await page.mouse.move(372, 238);
    assert.equal(await page.evaluate(() => document.pointerLockElement?.tagName), 'CANVAS');
    await page.mouse.up({button: 'right'});
    await page.waitForFunction(() => !document.pointerLockElement);
    await page.waitForFunction(async () => {
      const resources = ['index.html', 'index.js', 'engine.js', 'storage.js', 'sound.js', 'speaker.js', 'accessibility.js', 'files.json', 'game.tar', 'player.wasm'];
      const index = await (await fetch('files.json')).json();
      for (const [, path] of index) if (typeof path === 'string') resources.push(path);
      return navigator.serviceWorker.controller &&
        (await Promise.all(resources.map(name => caches.match(name)))).every(Boolean);
    });
    await page.context().setOffline(true);
    await page.reload();
    await page.click('button');
    await page.waitForFunction(() => window.frame);
    assert.ok(await page.evaluate(() => crossOriginIsolated));
    assert.equal(await page.evaluate(live => window.frame === live, live), true);
    console.log('[PASS] static export plays the same frame offline');
  }
  if (noJspi) {
    assert.ok(await page.evaluate(() => !window.games.length && crossOriginIsolated));
    assert.ok(workers.has('/device_worker.js') && workers.has('/call_worker.js'));
  } else if (mode === 'services') {
    assert.ok(await page.evaluate(() => window.refused && !window.games.length));
  } else {
    assert.ok(await page.evaluate(() => window.games.length > 0), 'browser did not execute guest Wasm');
  }
  if (mode === 'undo') {
    assert.ok(await page.evaluate(() => {
      const memories = window.games.map(g => g.exports.memory);
      return memories.length >= 2 && new Set(memories).size === memories.length;
    }), 'restore must instantiate independent guest memory');
    assert.match(errors.shift() || '', /undid an edit/);
  }
  assert.deepEqual(errors, []);
  if (mode === 'kernels') {
    assert.equal(page.workers().filter(w => w.url().endsWith('/kernels.js')).length, 3);
    assert.ok(await page.evaluate(() => Object.keys(localStorage).every(key => !key.includes('.pen-workers'))));
  }
  if (mode === 'services') {
    assert.equal(await page.evaluate(() => window.copied), 'λ🙂語A');
    assert.deepEqual(await page.evaluate(() => window.links.slice(0, 2)), [
      ['https://example.invalid/東京', '_blank', 'noopener,noreferrer'],
      ['https://example.invalid/東京a', '_blank', 'noopener,noreferrer'],
    ]);
  }
  if (mode === 'webgpu') await checkPacing(page);
  const [pictures, maps] = await page.evaluate(() => [window.gpuPictures, window.readbacks]);
  if (['color', 'webgpu', 'cameras'].includes(mode)) assert.ok(pictures > 0, 'missing WebGPU presentation');
  if (mode === 'color') assert.ok(maps > 0, 'color filter did not read pixels');
  else assert.equal(maps, 0, 'unexpected CPU readback during presentation');
  if (mode === 'gamepads') {
    assert.deepEqual(await page.evaluate(() => window.ticks.slice(0, 4)),
      [0, Math.fround(0.01), 0.125, Math.fround(0.01)]);
    const strong = {strongMagnitude: 1, weakMagnitude: 0.25, duration: 16, startDelay: 0};
    const weak = {strongMagnitude: 0.5, weakMagnitude: 0, duration: 50, startDelay: 0};
    assert.deepEqual(await page.evaluate(() => window.rumbles.filter(([draw]) => draw < 4)), [
      [1, 9, 'dual-rumble', strong], [1, 4, 'dual-rumble', weak],
      [2, 9, 'dual-rumble', strong],
      [3, 9, 'dual-rumble', strong], [3, 7, 'dual-rumble', weak],
    ]);
  }
  if (mode === 'temporal') assert.ok(await page.evaluate(() => window.layers >= 2), 'missing temporal history');
  if (mode === 'weighted') assert.ok(await page.evaluate(() => window.layers > 0), 'no weighted pass');
  if (mode === 'decals') assert.ok(await page.evaluate(() => window.receivers > 0), 'no decal pass');
  if (['webgpu', 'animation', 'particles', 'indirect', 'rays', 'reservoirs', 'uncover', 'retest', 'reverse', 'outline', 'radiance', 'swarm', 'cluster', 'batches'].includes(mode)) assert.ok(await page.evaluate(() => window.dispatches > 0), 'no WebGPU compute pass');
  if (['audio', 'mix', 'stream'].includes(mode)) {
    const pcm = await fs.readFile(expected.slice(0, -4) + '.f32');
    const samples = await page.evaluate(() => window.samples);
    assert.equal(samples.length, pcm.length / 4);
    assert.ok(samples.some(x => Math.abs(x) > 0.001));
    for (let i = 0; i < samples.length; i++) {
      const want = pcm.readFloatLE(i * 4);
      assert.ok(Math.abs(samples[i] - want) < 0.000002, `sample ${i} in ${mode} got ${samples[i]}, expected ${want}`);
    }
    // With no new game frames, the mix must continue at device speed
    // and stop filling once it has enough audio queued.
    await page.evaluate(() => { audioClock.held = true; });
    // Finish any frame already released to the worker before counting.
    await page.waitForFunction(() => audioClock.parked && audioClock.starts.length >= audioClock.published,
                               null, {polling: 20, timeout: 5000});
    const before = await page.evaluate(() => ({
      hint: audioClock.hint, draws, count: audioClock.starts.length,
    }));
    assert.equal(before.hint, 'balanced');
    for (let i = 1; i <= 4; i++) {
      await page.evaluate(() => { audioClock.time += 2 / 60; });
      await page.waitForFunction(n => audioClock.starts.length >= n, before.count + 2 * i,
                                 { polling: 20, timeout: 5000 });
    }
    const after = await page.evaluate(() => ({ draws, starts: audioClock.starts }));
    assert.equal(after.draws, before.draws);
    assert.equal(after.starts.length, before.count + 8);
    for (let i = 1; i < after.starts.length; i++) {
      assert.ok(Math.abs(after.starts[i] - after.starts[i-1] - 1 / 60) < 1e-6);
    }
    assert.ok(workers.has('/sound.js'), `scheduled-buffer fallback did not run in /sound.js worker for ${mode}`);
    assert.equal(await page.evaluate(() => window.pageAudioHops), 0,
      `unexpected page-thread file or Opus hop in scheduled ${mode}`);
    console.log(`[PASS] browser ${mode} matched ${samples.length} desktop audio samples`);
  }
  if (mode === 'audio') {
    const stored = await page.evaluate(() => ({...localStorage}));
    assert.deepEqual(JSON.parse(stored['pen.preferences']), [.5]);
    assert.ok(Object.keys(stored).every(name => !name.includes('game.wasm')));
  }
  // SwiftShader and Vulkan round interpolated UVs differently at half levels.
  const tolerance = ['solids', 'indirect', 'diffusion', 'lines', 'outline', 'world', 'cluster', 'detail', 'radiance'].includes(mode) ? 1 : 0;
  const difference = await page.evaluate(async ([reference, tolerance, measure]) => {
    async function pixels(src) {
      const img = new Image();
      img.src = src;
      await img.decode();
      const context = new OffscreenCanvas(img.width, img.height).getContext('2d');
      context.drawImage(img, 0, 0);
      return context.getImageData(0, 0, img.width, img.height).data;
    }
    const a = await pixels(window.frame);
    const b = await pixels(reference);
    if (a.length !== b.length) throw Error('different framebuffer dimensions');
    if (measure) {
      // Bound the total error as well as individual channels.
      let peak = 0, sum = 0;
      for (let i = 0; i < a.length; i++) {
        if (i % 4 === 3) continue;
        const error = Math.abs(a[i] - b[i]);
        peak = Math.max(peak, error);
        sum += error;
      }
      return {peak, mean: sum / (a.length * 0.75)};
    }
    return a.findIndex((v,i) => i % 4 !== 3 && Math.abs(v - b[i]) > tolerance);
  }, ['data:image/png;base64,' + (await fs.readFile(expected)).toString('base64'), tolerance, ['particles', 'rays', 'reservoirs', 'shapes'].includes(mode)]);
  if (mode === 'rays' || mode === 'reservoirs') {
    if (mode === 'reservoirs') {
      assert.ok(await page.evaluate(() => window.fullGrid), 'Ultra kept the previous reduced ray grid');
    }
    // GPU arithmetic changes the random directions sampled at a shadow edge.
    assert.ok(difference.peak <= 18 && difference.mean < 0.06, JSON.stringify(difference));
    console.log('[PASS] browser', mode, 'vs native Goose RGB', difference);
  } else if (mode === 'shapes') {
    // fwidth changes coverage at a few corners between GPU backends.
    assert.ok(difference.peak <= 70 && difference.mean < 0.005, JSON.stringify(difference));
    console.log('[PASS] browser shape layers vs native Goose RGB', difference);
  } else if (mode === 'particles') {
    assert.ok(difference.peak <= 64 && difference.mean < 0.08, JSON.stringify(difference));
    console.log('[PASS] browser particles vs native Goose RGB', difference);
  } else {
    assert.equal(difference, -1, 'first differing color byte ' + difference);
    console.log('[PASS] browser', mode || 'first frame', 'matched native Goose RGB', tolerance ? 'within 1 level' : 'exactly');
  }
}

try {
  if (noJspi) console.log('Testing', mode, 'without JSPI');
  await exercise();
  if (['audio', 'mix', 'stream'].includes(mode)) {
    const reference = expected.slice(0, -4) + (mode === 'stream' ? '.f32' : '.solo.f32');
    await checkSpeaker(browser, 'http://127.0.0.1:' + server.address().port, reference, mode);
  }
} finally {
  await browser.close();
  server.close();
}
