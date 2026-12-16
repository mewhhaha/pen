// Embed the API on a custom page, once from the export and once from
// loose URLs. Neither path should need another game or asset parser.
import assert from 'node:assert/strict';
import {readFile, readdir} from 'node:fs/promises';
import {join} from 'node:path';
import {hide, launch} from '../../crates/pen-web/tests/launch.mjs';
import {serve} from '../../crates/pen-web/tests/serve.mjs';
import {observeCanvas} from './canvas.mjs';

const [site, game, image] = process.argv.slice(2);
const {meshes: [mesh, unused]} = JSON.parse(await readFile(join(game, 'assets/catalog.json')));
const files = {};
for (const name of await readdir(game, {recursive: true})) files['/custom/' + name] = join(game, name);
const server = await serve(site, {isolated: true, files});
const browser = await launch();
try {
  for (const loose of [false, true]) {
    const context = await browser.newContext({viewport: {width: 480, height: 320}, deviceScaleFactor: 2});
    await hide(context);
    const page = await context.newPage();
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.addInitScript(observeCanvas);
    await page.route('**/embed.html', route => route.fulfill({
      contentType: 'text/html',
      headers: {'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp'},
      body: '<canvas tabindex="0" style="width:480px;height:320px"></canvas><output id="status"></output>',
    }));
    await page.goto(server.url + 'embed.html');
    if (!loose) {
      await page.evaluate(async () => { await navigator.serviceWorker.register('./service-worker.js'); });
      await page.waitForFunction(() => navigator.serviceWorker.controller !== null);
    }
    const before = server.requests.length;
    const viewport = await page.evaluate(async useLooseFiles => {
      const canvas = document.querySelector('canvas');
      window.picture = () => {
        if (window.gpuPictures === 2) window.frame = canvas.toDataURL();
      };
      const {start} = await import('./pen_web.js');
      await start(canvas, {qualify: true, onDemandAssets: true, ...useLooseFiles && {
        game: 'custom/game.wasm', manifest: 'custom/game.json',
        catalog: 'custom/assets/catalog.json', assets: 'custom/assets',
      }});
      canvas.dataset.devtoolsRequest = JSON.stringify({operation: 1});
      return [canvas.width, canvas.height];
    }, loose);
    assert.deepEqual(viewport, [960, 640]);
    await page.waitForFunction(() => window.frame && document.querySelector('canvas').dataset.devtoolsAnswer);
    assert.equal(await page.evaluate(() => JSON.parse(document.querySelector('canvas').dataset.devtoolsAnswer).status), 0);
    const difference = await page.evaluate(async reference => {
      async function rgba(url) {
        const image = new Image();
        image.src = url;
        await image.decode();
        const canvas = new OffscreenCanvas(image.width, image.height).getContext('2d');
        canvas.drawImage(image, 0, 0);
        return canvas.getImageData(0, 0, image.width, image.height).data;
      }
      const result = await rgba(window.frame);
      const native = await rgba(reference);
      return result.findIndex((value, i) => i % 4 !== 3 && value !== native[i]);
    }, 'data:image/png;base64,' + (await readFile(image)).toString('base64'));
    assert.equal(difference, -1, 'first differing color byte ' + difference);
    const requests = server.requests.slice(before);
    assert.equal(requests.includes('/game.tar'), !loose);
    const root = loose ? '/custom/assets/' : '/assets/';
    assert.equal(requests.filter(path => path === root + mesh).length, 1, mesh);
    assert.ok(!requests.includes(root + unused));
    if (loose) {
      assert.equal(await page.title(), 'Mesh');
      for (const name of ['parts/body.wgsl', 'rough.gtex', 'orm.png']) {
        assert.equal(requests.filter(path => path === '/custom/assets/' + name).length, 1, name);
      }
    } else {
      const url = root + mesh.split('/').map(encodeURIComponent).join('/');
      await page.waitForFunction(async path => Boolean(await caches.match(path)), url);
      server.offline = true;
      const cached = await page.evaluate(async path => {
        const response = await fetch(path);
        if (!response.ok) throw Error('Mesh unavailable offline');
        return [...new Uint8Array(await response.arrayBuffer())];
      }, url);
      assert.deepEqual(Buffer.from(cached), await readFile(join(site, 'assets', mesh)));
      server.offline = false;
    }
    assert.deepEqual(errors, []);
    await context.close();
  }
  console.log('[PASS] embedded site and loose URLs, device pixels, nested shader, on-demand mesh, offline path and devtools');
} finally {
  await browser.close();
  await server.close();
}
