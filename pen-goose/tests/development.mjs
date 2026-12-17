import { browserArgs, observeCanvas } from './canvas.mjs';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [url, src, tmp] = process.argv.slice(2);
const browser = await chromium.launch({
  executablePath: process.env.PEN_WEB_EXECUTABLE, headless: true,
  args: browserArgs,
});
const messages = [];
try {
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', err => errors.push(err.message));
  page.on('console', msg => messages.push(msg.text()));
  await page.addInitScript(observeCanvas);
  await page.addInitScript(() => {
    // Inspect the actual service events copied into the test console.
    // Its pen:allocate always returns the same address.
    const guests = [];
    // Hold each mixer report for two player polls. The console requests
    // audio every tick, including while a previous report is in flight.
    const delayedMeters = [];
    let player;
    const instantiate = WebAssembly.instantiate;
    WebAssembly.instantiate = async function (...args) {
      const env = args[1]?.env;
      if (env?.pen_input) {
        const { gs_os_clock_ns: clock, pen_input: input } = env;
        const meters = env.pen_audio_meters;
        env.pen_audio_meters = (ptr, length) => {
          meters(ptr, length);
          const data = new Float64Array(player.exports.memory.buffer, Number(ptr), Number(length));
          delayedMeters.push(data.slice());
          if (delayedMeters.length > 2) data.set(delayedMeters.shift());
          else data.fill(0);
        };
        env.gs_os_clock_ns = () => window.heldTime ?? clock();
        env.pen_input = (...params) => {
          if (window.heldTime != null) window.replayPolls++;
          return input(...params);
        };
      }
      const instance = await instantiate.apply(this, args);
      if (env?.pen_input) player = instance;
      if (args[1]?.['pen:guest/1']) guests.push(instance.exports.memory);
      return instance;
    };
    window.actions = [];
    window.answers = [];
    window.framesDrawn = 0;
    window.gpuPasses = 0;
    if (window.GPUCommandEncoder) {
      const done = GPUQueue.prototype.onSubmittedWorkDone;
      window.held = [];
      GPUQueue.prototype.onSubmittedWorkDone = function (...args) {
        return done.apply(this, args).then(() =>
          window.hold ? new Promise(resolve => window.held.push(resolve)) : undefined);
      };
      const acquire = GPUCanvasContext.prototype.getCurrentTexture;
      GPUCanvasContext.prototype.getCurrentTexture = function (...args) {
        if (window.delay) {
          window.delay = false;
          const until = performance.now() + 120;
          while (performance.now() < until) {}
        }
        return acquire.apply(this, args);
      };
      const begin = GPUCommandEncoder.prototype.beginRenderPass;
      GPUCommandEncoder.prototype.beginRenderPass = function (...args) {
        window.gpuPasses++;
        return begin.apply(this, args);
      };
    }
    window.picture = function () {
      window.framesDrawn++;
      for (const memory of guests) {
        const input = new Float32Array(memory.buffer, 32768);
        if (input[2] !== 2) continue;
        for (let i = 0; i < input[6]; i++) {
          const at = 8 + i * 5;
          if (input[at] === 12) {
            // The console counter has one UI node. The game has none.
            const nodes = new Float32Array(memory.buffer, 128)[2 + 159];
            window.actions.push([nodes, ...input.slice(at+1, at+5)]);
          }
          if (input[at] !== 13) continue;
          const [, status, id, value, size] = input.subarray(at, at + 5);
          const data = [];
          for (let j = at + 5; j < input.length && data.length < size; j += 5) {
            if (input[j] !== 14 || input[j+1] !== id) throw Error('missing service data');
            data.push(...input.subarray(j+2, j+5));
          }
          window.answers.push({ id, status, value, data: data.slice(0, size) });
        }
      }
      if (window.readColor) {
        const probe = new OffscreenCanvas(1, 1).getContext('2d');
        probe.drawImage(this.canvas, ...window.readColor, 1, 1, 0, 0, 1, 1);
        window.color = Array.from(probe.getImageData(0, 0, 1, 1).data);
        window.readColor = false;
      }
    };
  });
  await page.goto(url);
  await page.click('button');
  const progress = async () => {
    const current = await page.evaluate(() => window.framesDrawn);
    await page.waitForFunction(n => window.framesDrawn >= n + 4, current, {timeout: 30000});
  };
  await progress();
  const update = async (target, message, write) => {
    const observed = page.waitForEvent('console', {predicate: msg => msg.text().includes(message), timeout: 20000});
    await write(path.join(src, target));
    await observed;
    await progress();
  };
  const color = async (x = 480, y = 320) => {
    await page.evaluate(point => { window.readColor = point; }, [x, y]);
    await page.waitForFunction(() => !window.readColor);
    return page.evaluate(() => window.color.slice(0, 3));
  };
  const upload = name => file => fs.copyFile(path.join(tmp, name), file);
  assert.deepEqual(await color(48, 48), [0, 0, 255]);
  // Read the guest-visible monitor report, including actual bus samples.
  await page.waitForFunction(() => window.answers.some(a => a.id === 17 && a.data[7] > 0));
  const audio = await page.evaluate(() => window.answers.find(a => a.id === 17 && a.data[7] > 0));
  assert.equal(audio.status, 0);
  assert.ok(audio.data[0] >= 0);
  assert.deepEqual(audio.data.slice(1, 5), [48000, -1, 1, 0]);
  assert.equal(audio.data[6], 16);
  assert.ok(audio.data[7] >= audio.data[9] && audio.data[9] > 0);
  assert.equal(audio.data[11], 1);
  const toolsButton = page.locator('#pen-ui-51[aria-label="Tools"]');
  assert.equal(await toolsButton.count(), 1);
  await toolsButton.dispatchEvent('click');
  await progress();
  assert.deepEqual(await page.evaluate(() => window.actions), [[1, 2, 51, 0, 0]]);
  const frame = () => page.evaluate(() => Number(document.querySelector('canvas').dataset.frame));
  const untilFrame = target => page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) === n, target);
  if (process.argv.includes('--gpu')) {
    await page.evaluate(() => { window.hold = true; });
    await page.waitForFunction(() => window.held.length === 2);
    await page.waitForTimeout(360);
    await page.evaluate(() => {
      window.hold = false;
      for (const resolve of window.held.splice(0)) resolve();
    });
    await progress();
    await page.evaluate(() => { window.delay = true; });
    await progress();
    const samples = await page.evaluate(() => window.answers.filter(a => a.id === 9 && a.data[1] >= 0)
      .map(a => a.data.slice(0, 11)));
    for (const [phase, minimum] of [[8, 300], [6, 110]]) {
      const row = samples.find(s => s[phase] >= minimum);
      assert.ok(row, 'missing phase ' + phase + ' in ' + JSON.stringify(samples.slice(-12)));
      console.log('frame sample', JSON.stringify(row));
      assert.ok(row[5] < row[phase]/2, 'stall counted as rendering ' + row);
      const sum = row.slice(2, 10).reduce((a, b) => a+b, 0);
      assert.ok(Math.abs(sum - row[10]) < .1, 'double-counted phase ' + row);
    }
  }
  await page.keyboard.press('Control+Shift+p');
  await page.waitForFunction(() => document.querySelector('canvas').dataset.paused === 'true');
  const held = await frame();
  await progress();
  assert.equal(await frame(), held, 'the console should keep repainting without stepping the game');
  await page.keyboard.press('Control+Shift+Period');
  await untilFrame(held + 1);
  await progress();
  assert.equal(await frame(), held + 1);
  await page.keyboard.press('Control+Shift+Comma');
  await untilFrame(held);
  // A replay waits for recorded time even when the page repaints faster.
  // Hold the session clock and let the browser keep polling input.
  await page.evaluate(() => {
    window.replayPolls = 0;
    window.heldTime = BigInt(Math.floor(performance.now() * 1e6));
  });
  await page.keyboard.press('Control+Shift+r');
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) < n, held);
  await page.waitForFunction(() => window.replayPolls > 6);
  const stopped = await frame();
  const polls = await page.evaluate(() => window.replayPolls);
  await page.waitForFunction(n => window.replayPolls > n + 4, polls);
  assert.equal(await frame(), stopped, 'repaint advanced replay ahead of the game clock');
  await page.evaluate(() => { delete window.heldTime; });
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n, held);
  await update('tools.bin', 'devtools: reload rejected', upload('bad-tools.wasm'));
  assert.deepEqual(await color(48, 48), [0, 0, 255]);
  await update('tools.bin', 'devtools: reloaded', upload('pause.wasm'));
  assert.deepEqual(await color(48, 48), [255, 255, 0]);
  assert.equal(await toolsButton.count(), 0, 'old tools tree remained after reload');
  const paused = await frame();
  await progress();
  assert.equal(await frame(), paused);
  await update('tools.bin', 'devtools: reloaded', upload('play.wasm'));
  assert.deepEqual(await color(48, 48), [0, 255, 255]);
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n, paused);
  assert.ok(!messages.some(message => message.includes('state preserved')), 'tools replaced the game');
  // The console keeps painting but must stop sending Play while the
  // development host waits for a corrected game.
  await update('tools.bin', 'devtools: reloaded', upload('passive.wasm'));
  const previousColor = await color();
  assert.deepEqual(previousColor, process.argv.includes('--gpu') ? [255, 0, 0] : [255, 255, 255]);
  await update('input.bin', 'game paused', upload('fault.wasm'));
  const failed = await frame();
  const status = page.locator('#status');
  assert.match(await status.textContent(), /header\.clear\.r at frame lane 52: expected a finite float32, got NaN/);
  assert.match(await status.textContent(), /game paused/);
  assert.deepEqual(await color(), previousColor);
  await update('input.bin', 'reload rejected', upload('refuse.wasm'));
  assert.deepEqual(await color(), previousColor);
  assert.equal(await frame(), failed, 'rejected replacement advanced the paused game');
  assert.match(await status.textContent(), /game paused/);
  await update('input.bin', 'state preserved', upload('next.wasm'));
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n, failed);
  assert.equal(await status.textContent(), '');
  console.log('[PASS] browser pauses a rejected frame, preserves the picture and resumes after a valid build');
  // A deliberate Pause overrides the promise to resume on reload.
  // Leave the passive console running so it cannot hide a stray tick.
  await update('input.bin', 'game paused', upload('fault.wasm'));
  const stoppedAt = await frame();
  assert.ok(stoppedAt > failed, 'reload reset the development timeline');
  await update('tools.bin', 'devtools: reloaded', upload('pause.wasm'));
  await update('tools.bin', 'devtools: reloaded', upload('passive.wasm'));
  await update('input.bin', 'state preserved', upload('next.wasm'));
  assert.equal(await status.textContent(), '');
  assert.equal(await frame(), stoppedAt, 'manual pause was lost during reload');
  assert.equal(await page.locator('canvas').getAttribute('data-paused'), 'true');
  await page.keyboard.press('Control+Shift+Comma');
  await untilFrame(stoppedAt - 1);
  await page.keyboard.press('Control+Shift+Period');
  await untilFrame(stoppedAt);
  await page.keyboard.press('Control+Shift+p');
  await page.waitForFunction(n => Number(document.querySelector('canvas').dataset.frame) > n, stoppedAt);
  console.log('[PASS] manual pause, backward and forward steps across a new game build');
  await update('assets/a b.png', 'assets reloaded', file => fs.writeFile(file, 'changed'));
  if (process.argv.includes('--gpu')) {
    assert.ok(await page.evaluate(() => window.gpuPasses > 0));
    assert.equal(await page.evaluate(() => window.readbacks), 0, 'overlay caused CPU readback');
    const file = 'assets/fill.wgsl';
    const shader = await fs.readFile(path.join(src, file), 'utf8');
    assert.deepEqual(await color(), [255, 0, 0]);
    await update(file, 'asset reload rejected', name =>
      fs.writeFile(name, shader.replace('vec4f(1,0,0,1)', 'missing_color()')));
    assert.deepEqual(await color(), [255, 0, 0]);
    await update(file, 'assets reloaded', name =>
      fs.writeFile(name, shader.replace('vec4f(1,0,0,1)', 'vec4f(0,1,0,1)')));
    assert.deepEqual(await color(), [0, 255, 0]);
    await update('tools.bin', 'devtools: reloaded', upload('preview.wasm'));
    const [red, green, blue] = await color(48, 48);
    assert.ok(red > 120 && green < 8 && blue < 8, 'missing isolated mesh preview');
    assert.deepEqual(await color(), [0, 255, 0], 'preview replaced the game texture');
    assert.equal(await page.evaluate(() => window.readbacks), 1);
  }
  await update('tools.bin', 'devtools: reloaded', upload('record/game.wasm'));
  await page.waitForSelector('#recording a[download][href]');
  const [file, fragment] = await page.evaluate(async () => {
    const [download, link] = document.querySelectorAll('#recording a');
    return [Array.from(new Uint8Array(await (await fetch(download.href)).arrayBuffer())), link.hash];
  });
  const { inflateRawSync } = await import('node:zlib');
  assert.match(fragment, /^#replay=[A-Za-z0-9_-]+$/);
  assert.deepEqual(inflateRawSync(Buffer.from(fragment.slice(8), 'base64url')), Buffer.from(file));
  await fs.writeFile(path.join(tmp, 'browser.penrec'), Buffer.from(file));
  async function download(id, name) {
    const link = page.locator('#' + id + ' a[download][href]');
    await link.waitFor({timeout: 10000});
    assert.equal(await link.getAttribute('download'), name);
    const bytes = await link.evaluate(async a => Array.from(new Uint8Array(await (await fetch(a.href)).arrayBuffer())));
    await page.locator('#' + id + ' button').click();
    assert.equal(await link.count(), 0);
    return Buffer.from(bytes);
  }
  const state = await download('save', 'game.save');
  assert.equal(state.toString('ascii', 0, 8), 'GDEVSAVE');
  assert.equal(state.readUInt32LE(16), 1);
  assert.ok(state.readFloatLE(20) > 5);
  await fs.writeFile(path.join(tmp, 'browser.save'), state);
  const image = await download('shot', 'game.png');
  assert.equal(image.toString('hex', 0, 8), '89504e470d0a1a0a');
  assert.deepEqual([image.readUInt32BE(16), image.readUInt32BE(20)], [960, 640]);
  console.log('[PASS] browser console exported a save and screenshot');
  await update('assets/saved.json', 'assets reloaded', upload('tuned/assets/saved.json'));
  await update('input.bin', 'state preserved', upload('tuned/game.wasm'));
  const defaults = path.join(src, 'tunables.json');
  const source = '{"tunables":[{"name":"alpha","min":0,"max":5,"default":1},\n' +
    '{"name":"camera.zoom_speed","min":0,"max":10,"default":2}]}\n';
  await fs.writeFile(defaults, source);
  const posts = [];
  page.on('request', request => {
    if (request.url().endsWith('/__pen/bake')) posts.push(request.postDataJSON());
  });
  await Promise.all([
    page.waitForResponse(r => r.url().endsWith('/__pen/bake') && r.ok(), { timeout: 8000 }),
    update('tools.bin', 'devtools: reloaded', upload('bake/game.wasm')),
  ]);
  assert.deepEqual(posts, [[[9137654, 3], [11175412, 7]]]);
  assert.equal(await fs.readFile(defaults, 'utf8'), source.replace('default":1', 'default":3').replace('default":2', 'default":7'));
  await page.waitForFunction(() => window.answers.some(a =>
    a.id === 11 && String.fromCodePoint(...a.data).includes('bake: ')));
  assert.deepEqual(await page.evaluate(() => window.answers.filter(a => a.id === 11 || a.id === 12)
    .slice(0, 2).map(a => a.status)), [0, 1], 'second Bake should be busy');
  assert.deepEqual(errors, []);
  console.log('[PASS] browser keeps drawing across rejected restore, accepted code and asset edits');
} catch (error) {
  console.error(messages.slice(-12));
  throw error;
} finally {
  await browser.close();
}
