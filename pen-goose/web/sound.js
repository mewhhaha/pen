// The audio device has its own instance, file access and data stack. It
// shares only the compiled module and virtual files with the game. Wake
// its suspended Goose mixer for packet changes or a Web Audio deadline.
import {loadGoose} from './index.js';

export function openSound() {
  const hint = new URLSearchParams(location.search).get('audio-latency');
  const options = {sampleRate: 48000};
  if (['interactive', 'balanced', 'playback'].includes(hint)) options.latencyHint = hint;
  else if (hint && hint.trim() && Number.isFinite(+hint) && +hint >= 0) options.latencyHint = +hint;
  return new AudioContext(options);
}

export function soundDevice(context, fs, player) {
  const queue = [];
  let mixer, starting, running, failure, wake, space, meters, stopped = false;
  let next;
  const memory = () => mixer.instance.exports.memory.buffer;
  const decode = new WebAssembly.Suspending(async (ptr, size, skip, out, lanes) => {
    try {
      const segment = new Uint8Array(memory(), Number(ptr), Number(size)).slice();
      const clip = await context.decodeAudioData(segment.buffer);
      const offset = Number(skip);
      if (offset + Number(lanes) / 2 > clip.length) return 0;
      const pcm = new Float32Array(memory(), Number(out), Number(lanes));
      for (let ch = 0; ch < 2; ch++) {
        const samples = clip.getChannelData(Math.min(ch, clip.numberOfChannels - 1));
        for (let i = 0; i < pcm.length / 2; i++) pcm[i * 2 + ch] = samples[offset + i];
      }
      return 1;
    } catch (error) {
      console.warn(error);
      return 0;
    }
  });

  function play(ptr, size, cushion) {
    const pcm = new Float32Array(memory(), Number(ptr), Number(size) / 4);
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

  const wait = new WebAssembly.Suspending(async (ms, dest, length, report, count) => {
    if (!meters) meters = new Float64Array(Number(count));
    meters.set(new Float64Array(memory(), Number(report), Number(count)));
    if (!queue.length && !stopped) {
      await new Promise(resolve => {
        let timer;
        wake = () => { clearTimeout(timer); wake = undefined; resolve(); };
        if (ms >= 0) timer = setTimeout(wake, ms);
      });
    }
    if (stopped) return -1;
    if (!queue.length) return 0;
    const packet = queue.shift();
    new Float32Array(memory(), Number(dest), Number(length)).set(packet);
    space?.();
    space = undefined;
    return packet.length;
  });

  async function start() {
    const program = player().module;
    const env = {gs_os_realpath: () => -1n};
    for (const {name} of WebAssembly.Module.imports(program)) {
      if (name.startsWith('pen_') || name.startsWith('wgpu_')) {
        env[name] = () => { throw new Error('Device unavailable in mixer: ' + name); };
      }
    }
    env.pen_audio_wait = wait;
    env.pen_audio_lead = () => next === undefined ? 0 : Math.round((next - context.currentTime) * context.sampleRate);
    env.pen_audio_samples = play;
    env.pen_decode_opus = decode;
    mixer = await loadGoose(program, {
      memory64: true, asyncFrame: true, fs, imports: {env},
      args: ['player', '--sound-device', ''],
    });
    running = mixer.runAsync().then(result => {
      if (!stopped) throw new Error(result.abortReason || result.stderr || 'Mixer stopped');
    }).catch(error => {
      failure = error;
      space?.();
    });
  }

  const publish = new WebAssembly.Suspending(async (ptr, count) => {
    if (!mixer) await (starting ??= start());
    if (!failure && queue.length >= 4) await new Promise(resolve => { space = resolve; });
    if (failure) throw failure;
    const source = player().instance.exports.memory.buffer;
    queue.push(new Float32Array(source, Number(ptr), Number(count)).slice());
    wake?.();
  });

  return {
    imports: {
      pen_audio_publish: publish,
      pen_audio_meters(report, length) {
        const memory = player().instance.exports.memory;
        if (meters) new Float64Array(memory.buffer, Number(report), Number(length)).set(meters);
      },
      pen_audio_latency: () => context.baseLatency == null && context.outputLatency == null
        ? -1 : 1000 * ((context.baseLatency ?? 0) + (context.outputLatency ?? 0)),
      pen_decode_opus: decode, pen_audio_wait: wait, pen_audio_samples: play,
      pen_audio_lead: () => 0,
    },
    async stop() {
      stopped = true;
      wake?.();
      await running;
      await mixer?.dispose();
    },
  };
}
