import {loadPlayer, suspend} from './device.js';
import {MemoryFS} from './index.js';
// Only the Goose mixer interprets packet lanes and produces samples. The mixer
// runs in a dedicated worker with its own copy of audio assets and WebCodecs
// Opus decoding, sending PCM directly to AudioWorklet on secure origins or to
// a minimal scheduled-buffer bridge when AudioWorklet is unavailable.

export function openSound() {
  const hint = new URLSearchParams(location.search).get('audio-latency');
  const options = {sampleRate: 48000};
  if (['interactive', 'balanced', 'playback'].includes(hint)) options.latencyHint = hint;
  else if (hint && hint.trim() && Number.isFinite(+hint) && +hint >= 0) options.latencyHint = +hint;
  return new AudioContext(options);
}

const textDecoder = new TextDecoder();

function assetRevision(fs) {
  const bytes = fs.readFile('dev/assets');
  return bytes ? textDecoder.decode(bytes) : 'static';
}

function soundSnapshot(fs) {
  const files = new Map();
  const dev = fs.fileExists('dev/build');
  const assets = dev ? 'game/src/assets' : 'game/assets';
  const copy = path => {
    const bytes = fs.readFile(path);
    if (bytes) files.set(path, bytes.slice());
    return bytes;
  };
  if (dev) copy('dev/build');
  const catalog = copy(assets + '/catalog.json');
  if (catalog) {
    try {
      const sounds = JSON.parse(textDecoder.decode(catalog))?.sounds;
      if (Array.isArray(sounds)) {
        for (const sound of sounds) {
          if (typeof sound === 'string' && sound && !sound.startsWith('/') && !sound.includes('..')) {
            copy(assets + '/' + sound);
          }
        }
      }
    } catch { /* Goose reports malformed catalog JSON directly. */ }
  }
  const transfers = [];
  for (const bytes of files.values()) transfers.push(bytes.buffer);
  return {files, transfers};
}

async function decode(context, segment, skip, lanes) {
  try {
    const clip = await context.decodeAudioData(segment.buffer);
    if (skip + lanes / 2 > clip.length) return null;
    const pcm = new Float32Array(lanes);
    for (let ch = 0; ch < 2; ch++) {
      const samples = clip.getChannelData(Math.min(ch, clip.numberOfChannels - 1));
      for (let i = 0; i < pcm.length / 2; i++) pcm[i * 2 + ch] = samples[skip + i];
    }
    return pcm;
  } catch (error) {
    console.warn(error);
    return null;
  }
}

function opusPacketDurationUs(pkt) {
  if (!pkt.length) return 0;
  const config = pkt[0] >> 3;
  const frameUs = config < 12 ? [10000, 20000, 40000, 60000][config & 3]
    : config < 16 ? [10000, 20000][config & 1]
    : [2500, 5000, 10000, 20000][config & 3];
  const code = pkt[0] & 3;
  const frames = code === 0 ? 1 : code < 3 ? 2 : (pkt.length > 1 ? (pkt[1] & 63) : 0);
  return frameUs * frames;
}

function asciiAt(raw, at, text) {
  if (at + text.length > raw.length) return false;
  for (let i = 0; i < text.length; i++) {
    if (raw[at + i] !== text.charCodeAt(i)) return false;
  }
  return true;
}

function parseOggOpus(raw) {
  let at = 0, head = null, seenTags = false, sawEos = false;
  let serial = null, preSkip = 0, channels = 0, mappingFamily = 0, totalGranule = 0;
  const packets = [];
  let pending = [];
  while (at + 27 <= raw.length) {
    if (!asciiAt(raw, at, 'OggS') || raw[at + 4] !== 0) return {invalid: true};
    const flags = raw[at + 5];
    const dv = new DataView(raw.buffer, raw.byteOffset + at, 27);
    const pageGranule = Number(dv.getBigInt64(6, true));
    const pageSerial = dv.getUint32(14, true);
    if (serial === null) {
      if ((flags & 2) === 0) return {invalid: true};
      serial = pageSerial;
    } else if (pageSerial !== serial || (flags & 2) !== 0) {
      return {invalid: true};
    }
    if (Boolean(pending.length) !== Boolean(flags & 1)) return {invalid: true};
    const segCount = raw[at + 26];
    const body = at + 27 + segCount;
    if (body > raw.length) return {invalid: true};
    let pos = body;
    for (let i = 0; i < segCount; i++) {
      const len = raw[at + 27 + i];
      if (pos + len > raw.length) return {invalid: true};
      pending.push(raw.subarray(pos, pos + len));
      pos += len;
      if (len < 255) {
        let total = 0;
        for (const chunk of pending) total += chunk.length;
        const pkt = new Uint8Array(total);
        let off = 0;
        for (const chunk of pending) { pkt.set(chunk, off); off += chunk.length; }
        pending = [];
        if (!head) {
          if (pkt.length < 19 || !asciiAt(pkt, 0, 'OpusHead') || pkt[8] !== 1) return {invalid: true};
          head = pkt;
          channels = pkt[9];
          preSkip = new DataView(pkt.buffer, pkt.byteOffset, pkt.byteLength).getUint16(10, true);
          mappingFamily = pkt[18];
        } else if (!seenTags) {
          if (pkt.length < 8 || !asciiAt(pkt, 0, 'OpusTags')) return {invalid: true};
          seenTags = true;
        } else if (pkt.length) {
          packets.push(pkt);
        }
      }
    }
    at = pos;
    if ((flags & 4) !== 0) {
      totalGranule = pageGranule;
      sawEos = true;
      break;
    }
  }
  if (!head || !seenTags || !sawEos || at !== raw.length || pending.length || !packets.length || totalGranule <= preSkip) {
    return {invalid: true};
  }
  if (mappingFamily !== 0 || channels < 1 || channels > 2) return {unsupported: true};
  return {head, channels, preSkip, packets, totalFrames: totalGranule - preSkip};
}

function copyAudioFrames(audioData, decodedFrames, skip, wantFrames, totalFrames, pcm) {
  const frames = audioData.numberOfFrames;
  const chs = audioData.numberOfChannels;
  const start = Math.max(skip, decodedFrames);
  const end = Math.min(skip + wantFrames, totalFrames, decodedFrames + frames);
  if (start >= end) return true;
  const format = audioData.format;
  if (!format) return false;
  const planar = format.endsWith('-planar');
  const kind = planar ? format.slice(0, -7) : format;
  const ArrayType = kind === 'f32' ? Float32Array : kind === 's16' ? Int16Array
    : kind === 's32' ? Int32Array : kind === 'u8' ? Uint8Array : null;
  if (!ArrayType) return false;
  const scale = kind === 'f32' ? 1 : kind === 's16' ? 1 / 32768 : kind === 's32' ? 1 / 2147483648 : 1 / 128;
  const bias = kind === 'u8' ? -1 : 0;
  const srcStart = start - decodedFrames;
  const count = end - start;
  const dstStart = (start - skip) * 2;
  if (planar) {
    const left = new ArrayType(frames);
    audioData.copyTo(left, {planeIndex: 0});
    let right = left;
    if (chs >= 2) {
      right = new ArrayType(frames);
      audioData.copyTo(right, {planeIndex: 1});
    }
    for (let i = 0; i < count; i++) {
      pcm[dstStart + i * 2] = left[srcStart + i] * scale + bias;
      pcm[dstStart + i * 2 + 1] = right[srcStart + i] * scale + bias;
    }
  } else {
    const interleaved = new ArrayType(frames * chs);
    audioData.copyTo(interleaved, {planeIndex: 0});
    const rOff = Math.min(1, chs - 1);
    for (let i = 0; i < count; i++) {
      const base = (srcStart + i) * chs;
      pcm[dstStart + i * 2] = interleaved[base] * scale + bias;
      pcm[dstStart + i * 2 + 1] = interleaved[base + rOff] * scale + bias;
    }
  }
  return true;
}

// Returns Float32Array on success, null on invalid/truncated Opus, or
// undefined when WebCodecs AudioDecoder cannot handle this stream so the
// caller can fall back to AudioContext.decodeAudioData on the page.
async function decodeOpusWorker(segment, skip, lanes) {
  if (typeof AudioDecoder !== 'function' || typeof EncodedAudioChunk !== 'function') return undefined;
  const parsed = parseOggOpus(segment);
  if (parsed.unsupported) return undefined;
  if (parsed.invalid) return null;
  const wantFrames = lanes / 2;
  if (skip < 0 || skip + wantFrames > parsed.totalFrames) return null;
  const config = {
    codec: 'opus',
    sampleRate: 48000,
    numberOfChannels: parsed.channels,
    description: parsed.head,
  };
  let support;
  try {
    support = await AudioDecoder.isConfigSupported(config);
  } catch { return undefined; }
  if (!support?.supported) return undefined;
  const pcm = new Float32Array(lanes);
  let decodedFrames = 0, failed = false, unsupported = false;
  let decoder;
  try {
    decoder = new AudioDecoder({
      output(audioData) {
        try {
          if (!failed && !unsupported) {
            if (!copyAudioFrames(audioData, decodedFrames, skip, wantFrames, parsed.totalFrames, pcm)) {
              unsupported = true;
            }
          }
          decodedFrames += audioData.numberOfFrames;
        } finally { audioData.close(); }
      },
      error() { failed = true; },
    });
    decoder.configure(config);
  } catch {
    try { decoder?.close(); } catch { /* ignore */ }
    return undefined;
  }
  try {
    let timestamp = 0;
    for (const pkt of parsed.packets) {
      if (failed || unsupported) break;
      const duration = opusPacketDurationUs(pkt);
      decoder.decode(new EncodedAudioChunk({type: 'key', timestamp, duration, data: pkt}));
      timestamp += duration;
    }
    if (!failed && !unsupported) await decoder.flush();
  } catch {
    failed = true;
  } finally {
    try { decoder.close(); } catch { /* ignore */ }
  }
  if (unsupported) return undefined;
  if (failed || Math.min(decodedFrames, parsed.totalFrames) < skip + wantFrames) return null;
  return pcm;
}

async function startMixer(program, output, events) {
  const queue = [];
  let mixer, wake, advanced = false, stopped = false;
  const memory = () => mixer.instance.exports.memory.buffer;
  const env = {gs_os_realpath: () => -1n};
  for (const {name} of WebAssembly.Module.imports(program)) {
    if (name.startsWith('pen_') || name.startsWith('wgpu_')) {
      env[name] = () => { throw new Error('Device unavailable in mixer: ' + name); };
    }
  }
  env.pen_decode_opus = suspend(async (ptr, size, skip, out, lanes) => {
    const segment = new Uint8Array(memory(), Number(ptr), Number(size)).slice();
    const pcm = await output.decode(segment, Number(skip), Number(lanes));
    if (!pcm) return 0;
    new Float32Array(memory(), Number(out), Number(lanes)).set(pcm);
    return 1;
  });
  env.pen_audio_samples = (ptr, size, cushion) =>
    output.play(new Float32Array(memory(), Number(ptr), Number(size) / 4), cushion);
  env.pen_audio_lead = output.lead;
  env.pen_audio_wait = suspend(async (ms, dest, length, report, count) => {
    events.report(new Float64Array(memory(), Number(report), Number(count)).slice());
    let timedOut = false;
    if (!queue.length && !stopped && !advanced) {
      await new Promise(resolve => {
        let timer;
        wake = () => { clearTimeout(timer); wake = undefined; resolve(); };
        if (ms >= 0 && !output.port) {
          timer = setTimeout(() => { timedOut = true; wake?.(); }, ms);
        }
      });
    }
    advanced = false;
    if (timedOut && !stopped && !queue.length && output.syncTime) {
      await output.syncTime();
    }
    if (stopped) return -1;
    if (!queue.length) return 0;
    // A scheduled packet can arrive between two lead queries while
    // the mixer is still rendering the previous packet. Advance the
    // device clock only when its matching voice changes take effect.
    const {packet, clock} = queue.shift();
    output.syncClock?.(clock);
    new Float32Array(memory(), Number(dest), Number(length)).set(packet);
    events.consumed();
    return packet.length;
  });
  if (output.port) {
    output.port.onmessage = ({data}) => { output.advance(data); advanced = true; wake?.(); };
  }
  mixer = await loadPlayer(program, {
    memory64: true, asyncFrame: true, fs: output.fs, imports: {env},
    args: ['player', '--sound-device', output.port ? 'worklet' : 'scheduled'],
  });
  const running = mixer.runAsync().then(result => {
    if (!stopped) throw new Error(result.abortReason || result.stderr || 'Mixer stopped');
  }).catch(events.error);
  return {
    send(packet, clock) { queue.push({packet, clock}); wake?.(); },
    async stop() { stopped = true; wake?.(); await running; await mixer.dispose(); },
  };
}

function localOutput(context, fs) {
  let next;
  function play(pcm, cushion) {
    const buffer = context.createBuffer(2, pcm.length / 2, context.sampleRate);
    for (let channel = 0; channel < 2; channel++) {
      const samples = buffer.getChannelData(channel);
      for (let i = 0; i < samples.length; i++) samples[i] = pcm[2 * i + channel];
    }
    const node = context.createBufferSource();
    node.buffer = buffer;
    node.connect(context.destination);
    if (next === undefined || next < context.currentTime) next = context.currentTime + cushion / context.sampleRate;
    node.start(next);
    next += buffer.duration;
  }

  return {
    fs, play,
    next: () => next,
    decode: (...args) => decode(context, ...args),
    lead: () => next === undefined ? 0 : Math.round((next - context.currentTime) * context.sampleRate),
  };
}

// Worker host for both AudioWorklet output and the scheduled-buffer fallback.
// Audio assets live in a worker-local MemoryFS snapshot and Ogg Opus decodes
// through WebCodecs AudioDecoder when available, avoiding page-thread hops.
if (typeof DedicatedWorkerGlobalScope !== 'undefined' && self instanceof DedicatedWorkerGlobalScope) {
  let device, reporting = false, nextReq = 1;
  let workerFs = new MemoryFS();
  let schedNow = 0, schedNext, sentSeq = 0;
  const waiting = new Map();
  const ask = (message, transfers = []) => new Promise(resolve => {
    const id = nextReq++;
    waiting.set(id, resolve);
    postMessage({...message, id}, transfers);
  });
  const fsProxy = {
    fileExists: path => workerFs.fileExists(path),
    readFile: (...args) => workerFs.readFile(...args),
    isDir: path => workerFs.isDir(path),
    listDir: path => workerFs.listDir(path),
  };
  const events = {
    error: e => postMessage({error: String(e)}),
    report(meters) {
      // A stalled page needs only the latest meter readings on resumption.
      if (reporting) return;
      reporting = true;
      postMessage({meters}, [meters.buffer]);
    },
    consumed: () => postMessage({consumed: true}),
  };
  function syncClock(clock) {
    if (!clock) return;
    if (clock.time > schedNow) schedNow = clock.time;
    if (clock.ackSeq === sentSeq && clock.next !== undefined) schedNext = clock.next;
  }
  self.onmessage = async ({data}) => {
    try {
      if (data.received) { reporting = false; return; }
      if (data.files && device) { workerFs = new MemoryFS({files: data.files}); return; }
      if (data.packet) return device.send(data.packet, data.clock);
      if ('id' in data && 'reply' in data) {
        const resolve = waiting.get(data.id);
        waiting.delete(data.id);
        return resolve?.(data.reply);
      }
      const {program, port, files, scheduled, sampleRate, time} = data;
      if (files) workerFs = new MemoryFS({files});
      const decodeOpus = async (segment, skip, lanes) => {
        const local = await decodeOpusWorker(segment, skip, lanes);
        if (local !== undefined) return local;
        return ask({segment, skip, lanes}, [segment.buffer]);
      };
      if (port) {
        let lead = 0, starved = false, primed = false;
        function submit(pcm) {
          lead += pcm.length / 2;
          port.postMessage(pcm, [pcm.buffer]);
        }
        device = await startMixer(program, {
          fs: fsProxy,
          port,
          advance(count) {
            if (count < 0) starved = true;
            else lead -= count;
          },
          play(samples, cushion) {
            // Match the scheduled-buffer start time once. When the worklet
            // runs dry it has already played silence. Resume with real PCM.
            if (!primed) {
              primed = true;
              for (let left = cushion * 2; left > 0; left -= samples.length) {
                submit(new Float32Array(Math.min(left, samples.length)));
              }
            }
            submit(samples.slice());
          },
          lead() {
            if (!starved) return lead;
            starved = false;
            return -1;
          },
          decode: decodeOpus,
        }, events);
      } else if (scheduled) {
        schedNow = time ?? 0;
        schedNext = undefined;
        sentSeq = 0;
        device = await startMixer(program, {
          fs: fsProxy,
          play(samples, cushion) {
            const pcm = samples.slice();
            if (schedNext === undefined || schedNext < schedNow) schedNext = schedNow + cushion / sampleRate;
            schedNext += (pcm.length / 2) / sampleRate;
            postMessage({pcm, cushion, seq: ++sentSeq}, [pcm.buffer]);
          },
          lead: () => schedNext === undefined ? 0 : Math.round((schedNext - schedNow) * sampleRate),
          syncClock,
          async syncTime() { syncClock(await ask({pollTime: true})); },
          decode: decodeOpus,
        }, events);
      }
      postMessage({ready: true});
    } catch (error) { events.error(error); }
  };
}

async function startWorker(context, fs, program, events, useWorklet) {
  let node;
  if (useWorklet) {
    await context.audioWorklet.addModule(new URL('./speaker.js', import.meta.url));
    node = new AudioWorkletNode(context, 'pen-speaker', {numberOfInputs: 0, outputChannelCount: [2]});
  }
  const worker = new Worker(import.meta.url, {type: 'module', name: 'pen-mixer'});
  const local = useWorklet ? null : localOutput(context, fs);
  let ackSeq = 0;
  const clockState = () => ({time: context.currentTime, next: local.next(), ackSeq});
  const stop = () => { worker.terminate(); node?.disconnect(); };
  try {
    await new Promise((resolve, reject) => {
      let started = false;
      const fail = error => started ? events.error(error) : reject(error);
      if (node) node.onprocessorerror = e => fail(new Error(e.message || 'Audio device failed'));
      worker.onmessageerror = worker.onerror =
        e => fail(new Error(e.message || 'Audio device failed'));
      worker.onmessage = async ({data}) => {
        try {
          if (data.error) return fail(new Error(data.error));
          if (data.ready) { started = true; resolve(); return; }
          if (data.consumed) return events.consumed();
          if (data.meters) {
            events.report(data.meters);
            return worker.postMessage({received: true});
          }
          if (data.pcm && local) {
            local.play(data.pcm, data.cushion);
            ackSeq = data.seq;
            return;
          }
          if (data.pollTime && local) {
            return worker.postMessage({id: data.id, reply: clockState()});
          }
          if (data.segment) {
            const reply = await decode(context, data.segment, data.skip, data.lanes);
            return worker.postMessage({id: data.id, reply}, reply ? [reply.buffer] : []);
          }
        } catch (error) { fail(error); }
      };
      const snapshot = soundSnapshot(fs);
      const init = node
        ? {program, port: node.port, files: snapshot.files}
        : {program, scheduled: true, sampleRate: context.sampleRate, time: context.currentTime, files: snapshot.files};
      const transfers = node ? [node.port, ...snapshot.transfers] : snapshot.transfers;
      worker.postMessage(init, transfers);
    });
    node?.connect(context.destination);
    return {
      stop,
      sync(snapshot) { worker.postMessage({files: snapshot.files}, snapshot.transfers); },
      send(packet) {
        const message = local ? {packet, clock: clockState()} : {packet};
        worker.postMessage(message, [packet.buffer]);
      },
    };
  } catch (error) { stop(); throw error; }
}

export function soundDevice(context, fs, player) {
  let device, starting, failure, space, meters, pending = 0, syncedRev;
  const events = {
    report(value) { meters = value; },
    consumed() { pending--; space?.(); space = undefined; },
    error(error) { failure = error; space?.(); },
  };
  async function start() {
    const program = player().module;
    syncedRev = assetRevision(fs);
    if (globalThis.Worker) {
      if (context.audioWorklet) {
        try { return await startWorker(context, fs, program, events, true); }
        catch (error) { console.warn('Using scheduled Web Audio buffers', error); }
      }
      try { return await startWorker(context, fs, program, events, false); }
      catch (error) { console.warn('Running audio mixer on page thread', error); }
    }
    return startMixer(program, localOutput(context, fs), events);
  }
  const publish = suspend(async (ptr, count) => {
    if (!device) device = await (starting ??= start());
    if (!failure && pending >= 4) await new Promise(resolve => { space = resolve; });
    if (failure) throw failure;
    const rev = assetRevision(fs);
    if (rev !== syncedRev) {
      syncedRev = rev;
      device.sync?.(soundSnapshot(fs));
    }
    const source = player().instance.exports.memory.buffer;
    pending++;
    device.send(new Float32Array(source, Number(ptr), Number(count)).slice());
  });

  function mixerOnly() { throw new Error('Audio operation outside mixer'); }
  return {
    imports: {
      pen_audio_publish: publish,
      pen_audio_meters(report, length) {
        const memory = player().instance.exports.memory;
        if (meters) new Float64Array(memory.buffer, Number(report), Number(length)).set(meters);
      },
      pen_audio_latency: () => context.baseLatency == null && context.outputLatency == null
        ? -1 : 1000 * ((context.baseLatency ?? 0) + (context.outputLatency ?? 0)),
      pen_decode_opus: mixerOnly, pen_audio_wait: mixerOnly, pen_audio_samples: mixerOnly,
      pen_audio_lead: mixerOnly,
    },
    stop() { return device?.stop(); },
  };
}
