import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright');
const [url, src, tmp] = process.argv.slice(2);
const browser = await chromium.launch({
  executablePath: process.env.PEN_WEB_EXECUTABLE, headless: true,
  args: ['--enable-unsafe-webgpu', '--enable-unsafe-swiftshader', '--use-angle=swiftshader'],
});
const messages = [];
try {
  const page = await browser.newPage();
  const errors = [];
  page.on('pageerror', err => errors.push(err.message));
  page.on('console', msg => messages.push(msg.text()));
  await page.addInitScript(() => {
    window.framesDrawn = 0;
    window.gpuPasses = 0;
    if (window.GPUCommandEncoder) {
      const begin = GPUCommandEncoder.prototype.beginRenderPass;
      GPUCommandEncoder.prototype.beginRenderPass = function (...args) {
        window.gpuPasses++;
        return begin.apply(this, args);
      };
    }
    const draw = WebGL2RenderingContext.prototype.drawArrays;
    WebGL2RenderingContext.prototype.drawArrays = function (...args) {
      draw.apply(this, args);
      window.framesDrawn++;
      if (window.readColor) {
        const color = new Uint8Array(4);
        this.readPixels(480, 320, 1, 1, this.RGBA, this.UNSIGNED_BYTE, color);
        window.color = Array.from(color);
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
  await update('input.bin', 'reload rejected', file => fs.copyFile(path.join(tmp, 'refuse.wasm'), file));
  await update('input.bin', 'state preserved', file => fs.copyFile(path.join(tmp, 'next.wasm'), file));
  await update('assets/a b.png', 'assets reloaded', file => fs.writeFile(file, 'changed'));
  if (process.argv.includes('--gpu')) {
    assert.ok(await page.evaluate(() => window.gpuPasses > 0));
    const color = async () => {
      await page.evaluate(() => { window.readColor = true; });
      await page.waitForFunction(() => !window.readColor);
      return page.evaluate(() => window.color.slice(0, 3));
    };
    const file = 'assets/fill.wgsl';
    const shader = await fs.readFile(path.join(src, file), 'utf8');
    assert.deepEqual(await color(), [255, 0, 0]);
    await update(file, 'asset reload rejected', name =>
      fs.writeFile(name, shader.replace('vec4f(1,0,0,1)', 'missing_color()')));
    assert.deepEqual(await color(), [255, 0, 0]);
    await update(file, 'assets reloaded', name =>
      fs.writeFile(name, shader.replace('vec4f(1,0,0,1)', 'vec4f(0,1,0,1)')));
    assert.deepEqual(await color(), [0, 255, 0]);
  }
  assert.deepEqual(errors, []);
  console.log('[PASS] browser keeps drawing across rejected restore, accepted code and asset edits');
} catch (error) {
  console.error(messages.slice(-12));
  throw error;
} finally {
  await browser.close();
}
