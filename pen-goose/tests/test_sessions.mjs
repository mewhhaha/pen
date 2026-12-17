// Feed the standalone packet dump to both platform transports. Check the
// responses after shutdown to catch accidental views of reused guest memory.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { openSession } from '../out/guest.mjs';

const [game, packets, scene, mapped] = process.argv.slice(2);
const worker = fileURLToPath(new URL('../out/session-bin', import.meta.url));
const module = await WebAssembly.compile(readFileSync(new URL('../out/session.wasm', import.meta.url)));
const wasm = readFileSync(game);
const floats = values => Buffer.from(Float32Array.from(values).buffer);
const lanes = bytes => new Float32Array(Uint8Array.from(bytes).buffer);
const requests = [wasm, floats([1, 1])];
// The packet dumper loads the bundle's scene before its first frame.
if (scene) {
  const saved = readFileSync(scene);
  assert.equal(saved.toString('ascii', 0, 8), 'GDEVSAVE');
  requests.push(Buffer.concat([floats([1, 6]), saved.subarray(20)]));
}
const firstFrame = requests.length;
const expected = [];
for (const name of readdirSync(packets + '/input').filter(n => n.endsWith('.f32')).sort()) {
  requests.push(Buffer.concat([floats([1, 2]), readFileSync(packets + '/input/' + name)]));
  expected.push(Buffer.concat([floats([2]), readFileSync(packets + '/output/' + name)]));
}
requests.push(floats([1, 3]));
const state = readFileSync(packets + '/native.snapshot').subarray(20);
expected.push(Buffer.concat([floats([3]), state]));
const stop = floats([0, 0]);

function frame(bytes) {
  const size = Buffer.alloc(4);
  size.writeUInt32LE(bytes.length);
  return [size, bytes];
}
function run(messages) {
  return spawnSync(worker, ['--', 'run'], {
    input: Buffer.concat(messages.flatMap(frame)), timeout: 30000, maxBuffer: 16 << 20,
  });
}
const native = run([...requests, stop]);
assert.ifError(native.error);
assert.equal(native.status, 0, native.stderr.toString());
const session = await openSession(module, wasm);
const received = [session.description];
const pages = [session.memoryBytes()];
for (const bytes of requests.slice(1)) {
  received.push(await session.next(lanes(bytes)));
  pages.push(session.memoryBytes());
}
await session.close();
await assert.rejects(session.next(lanes(stop)), /closed/);
let at = 0;
for (const [i, reply] of received.entries()) {
  const length = native.stdout.readUInt32LE(at);
  assert.equal(native.stdout.readUInt32LE(at + 4) * 65536, pages[i]);
  at += 8;
  const bytes = Buffer.from(reply.buffer, reply.byteOffset, reply.byteLength);
  assert.deepEqual(native.stdout.subarray(at, at + length), bytes);
  if (i >= firstFrame) assert.deepEqual(bytes, expected[i - firstFrame]);
  at += length;
}
assert.equal(at, native.stdout.length);

// Failure must end the session instead of returning the previous packet.
const invalid = floats([1, 99]);
const failed = run([wasm, invalid]);
assert.equal(failed.status, 1);
const other = await openSession(module, wasm);
await assert.rejects(other.next(lanes(invalid)), /invalid session/);
await other.close();
console.log('[PASS] AOT and browser transport, packet and snapshot equality, invalid request shutdown');

if (mapped) {
  const trapped = readFileSync(mapped);
  const failure = run([trapped]);
  assert.equal(failure.status, 1);
  const text = failure.stderr.toString();
  assert.match(text, /at src\/demo\.sq:42:5[\s\S]*at src\/world\.sq:40:6/);
  await assert.rejects(openSession(module, trapped), { message: text });
  console.log('[PASS] independent native and Wasm sessions report the same source locations');
}
