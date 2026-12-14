// Only the Goose mixer interprets packet lanes and produces samples. On a
// secure origin its worker sends PCM directly to the audio rendering thread.
import {loadGoose} from './index.js';
import {createMemoryAccess} from './memory.js';

export function openSound() {
  const hint = new URLSearchParams(location.search).get('audio-latency');
  const options = {sampleRate: 48000};
  if (['interactive', 'balanced', 'playback'].includes(hint)) options.latencyHint = hint;
  else if (hint && hint.trim() && Number.isFinite(+hint) && +hint >= 0) options.latencyHint = +hint;
  return new AudioContext(options);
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
  env.pen_decode_opus = new WebAssembly.Suspending(async (ptr, size, skip, out, lanes) => {
    const segment = new Uint8Array(memory(), Number(ptr), Number(size)).slice();
    const pcm = await output.decode(segment, Number(skip), Number(lanes));
    if (!pcm) return 0;
    new Float32Array(memory(), Number(out), Number(lanes)).set(pcm);
    return 1;
  });
  env.pen_audio_samples = (ptr, size, cushion) =>
    output.play(new Float32Array(memory(), Number(ptr), Number(size) / 4), cushion);
  env.pen_audio_lead = output.lead;
  env.pen_audio_wait = new WebAssembly.Suspending(async (ms, dest, length, report, count) => {
    events.report(new Float64Array(memory(), Number(report), Number(count)).slice());
    if (!queue.length && !stopped && !advanced) {
      await new Promise(resolve => {
        let timer;
        wake = () => { clearTimeout(timer); wake = undefined; resolve(); };
        if (ms >= 0 && !output.port) timer = setTimeout(wake, ms);
      });
    }
    advanced = false;
    if (stopped) return -1;
    if (!queue.length) return 0;
    const packet = queue.shift();
    new Float32Array(memory(), Number(dest), Number(length)).set(packet);
    events.consumed();
    return packet.length;
  });
  if (output.port) {
    // Only the requested file crosses the thread boundary. The game archive
    // stays on the page, including any live changes to development assets.
    env.gs_os_file_exists = new WebAssembly.Suspending(async (...args) => {
      const access = createMemoryAccess(mixer.host.state);
      return +(await output.read(access.readSlice(args).bytes.slice(), true));
    });
    env.gs_os_read_file = new WebAssembly.Suspending(async (...args) => {
      const access = createMemoryAccess(mixer.host.state);
      const path = access.readSlice(args);
      const bytes = await output.read(path.bytes.slice());
      if (!bytes) return 0;
      access.appendBuilder(args[path.next], bytes);
      return 1;
    });
    output.port.onmessage = ({data}) => { output.advance(data); advanced = true; wake?.(); };
  }
  mixer = await loadGoose(program, {
    memory64: true, asyncFrame: true, fs: output.fs, imports: {env},
    args: ['player', '--sound-device', ''],
  });
  const running = mixer.runAsync().then(result => {
    if (!stopped) throw new Error(result.abortReason || result.stderr || 'Mixer stopped');
  }).catch(events.error);
  return {
    send(packet) { queue.push(packet); wake?.(); },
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
    decode: (...args) => decode(context, ...args),
    lead: () => next === undefined ? 0 : Math.round((next - context.currentTime) * context.sampleRate),
  };
}

// A single suspended mixer invocation can have at most one file read or
// codec request outstanding. Control packets remain ordered while it waits.
if (typeof DedicatedWorkerGlobalScope !== 'undefined' && self instanceof DedicatedWorkerGlobalScope) {
  let device, resume, reporting = false;
  const ask = (message, bytes) => new Promise(resolve => {
    resume = resolve;
    postMessage(message, [bytes.buffer]);
  });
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
  self.onmessage = async ({data}) => {
    try {
      if (data.received) { reporting = false; return; }
      if (data.packet) return device.send(data.packet);
      if ('reply' in data) return resume(data.reply);
      const {program, port} = data;
      let lead = 0, starved = false;
      function submit(pcm) {
        lead += pcm.length / 2;
        port.postMessage(pcm, [pcm.buffer]);
      }
      device = await startMixer(program, {
        port,
        advance(count) {
          if (count < 0) starved = true;
          else lead -= count;
        },
        play(samples, cushion) {
          // Match the scheduled-buffer start time. Acknowledge the initial
          // silence in blocks so new control packets take effect on time.
          if (!lead) {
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
        read: (path, exists) => ask({path, exists}, path),
        decode: (segment, skip, lanes) => ask({segment, skip, lanes}, segment),
      }, events);
      postMessage({ready: true});
    } catch (error) { events.error(error); }
  };
}

async function startWorker(context, fs, program, events) {
  await context.audioWorklet.addModule(new URL('./speaker.js', import.meta.url));
  const worker = new Worker(import.meta.url, {type: 'module', name: 'pen-mixer'});
  let node;
  const stop = () => { worker.terminate(); node?.disconnect(); };
  try {
    node = new AudioWorkletNode(context, 'pen-speaker', {numberOfInputs: 0, outputChannelCount: [2]});
    await new Promise((resolve, reject) => {
      let started = false;
      const fail = error => started ? events.error(error) : reject(error);
      node.onprocessorerror = worker.onmessageerror = worker.onerror =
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
          if (data.exists) return worker.postMessage({reply: fs.fileExists(data.path)});
          const reply = data.path ? fs.readFile(data.path)
            : await decode(context, data.segment, data.skip, data.lanes);
          worker.postMessage({reply}, reply ? [reply.buffer] : []);
        } catch (error) { fail(error); }
      };
      worker.postMessage({program, port: node.port}, [node.port]);
    });
    node.connect(context.destination);
    return {stop, send: packet => worker.postMessage({packet}, [packet.buffer])};
  } catch (error) { stop(); throw error; }
}

export function soundDevice(context, fs, player) {
  let device, starting, failure, space, meters, pending = 0;
  const events = {
    report(value) { meters = value; },
    consumed() { pending--; space?.(); space = undefined; },
    error(error) { failure = error; space?.(); },
  };
  async function start() {
    const program = player().module;
    if (context.audioWorklet && globalThis.Worker) {
      try { return await startWorker(context, fs, program, events); }
      catch (error) { console.warn('Using scheduled Web Audio buffers', error); }
    }
    return startMixer(program, localOutput(context, fs), events);
  }
  const publish = new WebAssembly.Suspending(async (ptr, count) => {
    if (!device) device = await (starting ??= start());
    if (!failure && pending >= 4) await new Promise(resolve => { space = resolve; });
    if (failure) throw failure;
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
