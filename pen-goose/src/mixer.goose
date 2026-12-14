// Session ticks feed 48 kHz interleaved stereo PCM on both
// platforms. The cache and all playback state belong to this session.
import std;
import os;
import math;
import binary;
import packets;
import protocol;
import text_util;
import math_ext;
import window_wire;
import recipe;

import audio_dsp;
import resample;
import rooms;
import reverb;
import convolution;
import synth;
import spatial_audio;

import audio_source;
import audio_monitor;

struct Fade {
    initial: f64 = 1.0, goal: f64 = 1.0,
    start: i64 = 0, samples: f64 = 0.0,
}

fn fade_value(f: const Fade&, now: i64) -> f64 {
    let n = now-f.start;
    if n >= f.samples { return f.goal; }
    return f.initial+(f.goal-f.initial)*(n/f.samples);
}

struct Playback {
    id: i64 = -1, clip: i64 = 0, bus: i64 = 0,
    seen: bool = false, looping: bool = false, ended: bool = false,
    position: f64 = 0.0, pitch: Glide = Glide {},
    gain: Glide = Glide {}, pan: Glide = Glide {}, send: Glide = Glide {},
    panned: f32 = -2.0, gains: PanGains = PanGains {},
    spatial: Placement = Placement {},
    fade: Fade = Fade {}, release: f64 = 0.03,
    filter: Lowpass = Lowpass {},
    // Pitch modulation often reads the last interpolant again.
    stream: AudioStream = AudioStream {},
    cached: i64 = -1, sample: Stereo = Stereo {},
}

root struct Mixer {
    monitor: AudioMonitor = AudioMonitor {},
    revision: i64 = 0,
    web: bool = false,
    opus_available: bool = true,
    missing_codec: bool = false,
    clips: SoundClip[>..] = [],
    samples: f32[>..] = [],
    cached_lanes: i64 = 0,
    encoded: u8[>..] = [],
    windows: f32[>..] = [],
    claimed: bool[STREAM_SLOTS] = [false; STREAM_SLOTS],
    kernels: f32[>..] = [],
    playing: Playback[>..] = [],
    synths: Synth[>..] = [],
    buses: MixBus[>..] = [],
    reverb: Reverb = Reverb {},
    room_a: Complex[>..] = [], room_b: Complex[>..] = [],
    now: i64 = 0,
    taken: i64 = MIX_QUANTUM,
}

fn load_sound<Decode>(m: Mixer&, assets: const u8[:], cat: const Catalog&, id: i64) -> bool {
    if id < 0 || id >= m.clips.len { return false; }
    if m.clips[id].rate == 0 {
        let file = catalog_str(cat,cat.sounds[id]);
        var raw: u8[>..] = [];
        m.clips[id].rate = -1;
        if safe_relative(file) && read_file(str(assets,"/",file),raw) {
            if ends_with(file,".sound") {
                let base = m.samples.len;
                let rate = render_recipe(raw,m.samples);
                m.clips[id] = SoundClip { offset: base, frames: m.samples.len-base, rate: rate };
            } else if ends_with(file,".ogg") {
                if !m.opus_available {
                    write_stderr("recording Ogg Opus needs the audio device from --audio or --desktop\n");
                    m.missing_codec = true;
                    return false;
                }
                m.clips[id] = opus_clip<Decode>(m.web,raw,m.samples,m.encoded);
            } else { m.clips[id] = wav(raw,m.samples,m.encoded); }
        }
        prepare_rate(m.clips[id],m.kernels);
        if m.clips[id].rate < 0 { write_stderr(str("cannot decode sound ",file,"\n")); }
    } else {
        // Repeated plays can share the expensive sinc interpolation.
        // Limit the session cache to 8 MiB and never expand a stream.
        let clip = m.clips[id];
        if clip.rate > 0 && clip.ratio != 1.0 && clip.converted < 0 && clip.sample_width == 0 && clip.frames <= STREAM_THRESHOLD {
            let lanes = ((clip.frames+MIX_QUANTUM-1)/MIX_QUANTUM)*(MIX_STEREO+1);
            if m.cached_lanes+lanes <= 2097152 {
                m.clips[id].converted = m.samples.len;
                m.samples.resize(m.samples.len+lanes,0.0);
                m.cached_lanes += lanes;
            }
        }
    }
    return m.clips[id].rate > 0;
}

fn fade_out(v: Playback&, now: i64) {
    v.fade = Fade { fade_value(v.fade,now),0.0,now,v.release*MIX_RATE };
}

fn ensure_bus(m: Mixer&, index: i64) {
    while m.buses.len <= index { m.buses.push(MixBus {}); }
}

// A voice with the same id, clip and bus keeps its cursor between packets.
// An absent id fades out. A sound is a new playback on each published frame.
fn schedule_clip<Decode>(m: Mixer&, assets: const u8[:], cat: const Catalog&, frame: const f32[:],
                 lay: const PacketLayout&, space: const Acoustics&, i: i64, persistent: bool) {
    let at = if persistent { lay.voices_start+i*VOICE_FLOATS } else { lay.sounds_start+i*SOUND_FLOATS };
    let p = frame[at..];
    let base: i64 = if persistent { 1 } else { 0 };
    let clip = p[base+LANE_SOUND_CLIP] as i64;
    let bus = p[base+LANE_SOUND_BUS] as i64;
    if !load_sound<Decode>(m,assets,cat,clip) { return; }
    ensure_bus(m,bus);
    let id: i64 = if persistent { p[LANE_VOICE_ID] as i64 } else { -1 };
    let placement = find_panner(frame,lay,id,if persistent { -1 } else { i });
    let release = if persistent { max_f64(AUDIO_FADE_MS/1000.0,p[LANE_VOICE_FADE_OUT]) } else { 0.0 };
    var idx = m.playing.len;
    if persistent {
        for &v,i in m.playing {
            if v.id == id {
                if v.seen { return; }
                if v.clip == clip && v.bus == bus && v.spatial.enabled == (placement >= 0) { idx = i; }
                else {
                    v.id = -1;
                    v.release = release;
                    fade_out(v,m.now);
                }
                break;
            }
        }
    }
    let fresh = idx == m.playing.len;
    if fresh {
        if idx >= MAX_VOICES*2+MAX_SOUNDS*2 { return; }
        m.playing.push(Playback { id: id, clip: clip, bus: bus });
    }
    let v: Playback& = m.playing[idx];
    v.seen = true;
    if fresh && (m.clips[clip].opus >= 0 || m.clips[clip].sample_width > 0 || m.clips[clip].ogg_size > 0) {
        v.stream.slot = claim_stream(m.claimed,m.windows);
        v.ended = v.stream.slot < 0;
    }
    glide_to(v.gain,p[base+LANE_SOUND_GAIN],fresh);
    glide_to(v.pitch,max_f64(0.0,p[base+LANE_SOUND_PITCH]),fresh);
    glide_to(v.pan,clamp_f64(p[base+LANE_SOUND_PAN],-1.0,1.0),fresh);
    glide_to(v.send,p[base+LANE_SOUND_REVERB],fresh);
    var hz = clamp_f64(p[base+LANE_SOUND_LOWPASS],0.0,24000.0);
    if placement >= 0 {
        let cutoff = set_placement(v.spatial,frame[placement..],space,frame[lay.reverb_start..]);
        hz = min_f64(hz,cutoff);
    }
    glide_to(v.filter.cutoff,hz,fresh);
    if persistent {
        v.looping = p[LANE_VOICE_LOOPING] == 1.0;
        v.release = release;
        let attack = p[LANE_VOICE_FADE_IN] as f64;
        if fresh {
            let length = m.clips[clip].frames as f64;
            let position = (p[LANE_VOICE_START] as f64)*MIX_RATE;
            v.position = if v.looping { position-floor(position/length)*length } else { max_f64(0.0,position) };
            if attack > 0.0 { v.fade = Fade { 0.0,1.0,m.now,attack*MIX_RATE }; }
        } else if v.fade.goal == 0.0 {
            let seconds = max_f64(AUDIO_FADE_MS/1000.0,attack);
            v.fade = Fade { fade_value(v.fade,m.now),1.0,m.now,seconds*MIX_RATE };
        }
    }
}

fn read_playhead<Decode>(v: Playback&, clip: const SoundClip&, src: AudioSource&) -> Stereo {
    let index = v.position as! i64;
    let frac = v.position-index;
    let a = if v.cached == index { v.sample } else { stream_sample<Decode>(v.stream,clip,src,index) };
    if frac == 0.0 { return a; }
    let next = if index+1 < clip.frames { index+1 } else if v.looping { 0 } else { index };
    let b = stream_sample<Decode>(v.stream,clip,src,next);
    v.cached = next;
    v.sample = b;
    return Stereo { (a.l*(1.0-frac)+b.l*frac) as! f32, (a.r*(1.0-frac)+b.r*frac) as! f32 };
}

fn play_block<Decode>(v: Playback&, clip: const SoundClip&, src: AudioSource&,
              out: MixBus&, now: i64, glide: f64, quantum_glide: f64) {
    if v.ended { return; }
    let placed = v.spatial.enabled;
    let doppler = if placed { glide_step(v.spatial.doppler,quantum_glide) as f64 } else { 1.0 };
    let step = (glide_step(v.pitch,quantum_glide) as f64)*doppler;
    for i in MIX_QUANTUM {
        if v.position >= clip.frames {
            if !v.looping { v.ended = true; return; }
            v.position -= floor(v.position/clip.frames)*clip.frames;
        }
        if v.position < 0.0 || v.position >= clip.frames { v.position = 0.0; }
        let x = read_playhead<Decode>(v,clip,src);
        if v.stream.failed { v.ended = true; return; }
        v.position += step;
        lowpass_step(v.filter,glide);
        let fade = fade_value(v.fade,now+i) as! f32;
        let gain = glide_step(v.gain,glide);
        let pan = glide_step(v.pan,glide);
        let wet = glide_step(v.send,glide);
        var direct = gain;
        if placed {
            spatial_step(v.spatial,clip.mono,glide,i == 0);
            let occ = glide_step(v.spatial.obstruction,glide);
            direct *= v.spatial.gain*occ;
            v.gains = v.spatial.pan;
        } else if pan != v.panned {
            v.panned = pan;
            let phase: f32 = if clip.mono { (pan+1.0)*0.5 } else if pan <= 0.0 { pan+1.0 } else { pan };
            let angle = phase*(HALF_PI as! f32);
            v.gains = PanGains { cos_pure(angle) as! f32,sin_pure(angle) as! f32,pan > 0.0 };
        }
        let l = filtered(v.filter,0,x.l)*fade*direct;
        let r = if clip.mono { l } else { filtered(v.filter,1,x.r)*fade*direct };
        var left = if clip.mono || v.gains.rightward { l*v.gains.left } else { l+r*v.gains.left };
        var right = if clip.mono || !v.gains.rightward { r*v.gains.right } else { r+l*v.gains.right };
        if v.spatial.head.active {
            let w = v.spatial.head.cursor;
            left = ear_sample(v.spatial.head.left,w,left);
            right = ear_sample(v.spatial.head.right,w,right);
            v.spatial.head.cursor = (w+1)&63;
        }
        out.dry[i*2] += left;
        out.dry[i*2+1] += right;
        if placed {
            // The room receives the undirected signal before obstruction
            // and ear filtering, so the reflections retain both channels.
            let mono: f32 = if clip.mono { x.l } else { (x.l+x.r)*0.5 };
            let send: f32 = mono*fade*(gain*v.spatial.gain)*0.70710678*(wet*v.spatial.wet_scale);
            out.send[i*2] += send;
            out.send[i*2+1] += send;
        } else {
            out.send[i*2] += left*wet;
            out.send[i*2+1] += right*wet;
        }
    }
}

fn mix_quantum<Decode>(m: Mixer&) {
    let glide = 1.0-exp_pure(-1.0/(48.0*AUDIO_GLIDE_MS));
    let quantum_glide = 1.0-exp_pure(-MIX_QUANTUM/(48.0*AUDIO_GLIDE_MS));
    var rms: f64[MAX_BUSES] = [0.0; MAX_BUSES];
    for &bus,i in m.buses {
        rms[i] = bus.rms;
        for j in MIX_STEREO { bus.dry[j] = 0.0; bus.send[j] = 0.0; }
    }
    var src = AudioSource { m.samples,m.kernels,m.encoded,m.windows };
    for &v in m.playing {
        let failed = v.stream.failed;
        play_block<Decode>(v,m.clips[v.clip],src,m.buses[v.bus],m.now,glide,quantum_glide);
        if !failed && v.stream.failed { m.monitor.underruns += 1; }
    }
    if m.synths.len > 0 { synth_block(m.synths,m.buses); }
    m.now += MIX_QUANTUM;
    var at: i64 = 0;
    while at < m.playing.len {
        let v: Playback& = m.playing[at];
        let leaving = v.fade.goal == 0.0;
        if v.stream.slot >= 0 && (v.ended || (leaving && m.now-v.fade.start >= v.fade.samples)) {
            m.claimed[v.stream.slot] = false;
            v.stream.slot = -1;
        }
        if (leaving && m.now-v.fade.start >= v.fade.samples) || (v.ended && (leaving || v.id < 0)) {
            m.playing[at] = m.playing[m.playing.len-1];
            m.playing.resize(m.playing.len-1,Playback {});
        } else { at += 1; }
    }
    let master: MixBus& = m.buses[0];
    for i in 1..m.buses.len {
        let b: MixBus& = m.buses[i];
        process_bus(b,false,glide,rms[b.duck]);
        for j in MIX_STEREO {
            master.dry[j] += b.dry[j];
            master.send[j] += b.send[j];
        }
    }
    if m.reverb.latest == 0 { reverb_block(m.reverb,m.room_a,m.room_b,master.send); }
    else { reverb_block(m.reverb,m.room_b,m.room_a,master.send); }
    process_bus(master,true,glide,rms[master.duck]);
    if m.monitor.buffer > 0 {
        m.monitor.used = m.buses.len;
        m.monitor.voices = m.playing.len+m.synths.len;
        var streams: i64 = 0;
        for v in m.playing { if v.stream.slot >= 0 { streams += 1; } }
        m.monitor.streams = streams;
        for &bus,i in m.buses { meter_bus(m.monitor.meters[i],bus.dry); }
    }
    m.taken = 0;
}

fn mix_frame(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:], lay: const PacketLayout&, pcm: u8[>..]&) {
    mix_using(m,assets,cat,p,lay,pcm) { raw, start, dst => false };
}

fn mix_using<Decode>(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:],
                     lay: const PacketLayout&, pcm: u8[>..]&) {
    mix_schedule<Decode>(m,assets,cat,p,lay);
    mix_samples<Decode>(m,WINDOW_SAMPLES,pcm);
}

fn mix_schedule<Decode>(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:], lay: const PacketLayout&) {
    if m.revision != cat.revision {
        m.revision = cat.revision;
        for clip in m.clips { if clip.opus >= 0 { send_word(WINDOW_OPUS_RESET); break; } }
        for i in STREAM_SLOTS { m.claimed[i] = false; }
        m.encoded.clear();
        m.clips.clear();
        m.samples.clear();
        m.cached_lanes = 0;
        m.kernels.clear();
        m.playing.clear();
    }
    if m.clips.len == 0 { m.clips.resize(cat.sounds.len,SoundClip {}); }
    // The master already exists at unity when a game declares its first mix.
    if m.buses.len == 0 { m.buses.push(MixBus { reverb: Glide { 1.0,1.0 } }); }
    let space = room_at_listener(p,lay);
    change_room(m.reverb,space.room);
    let active = m.buses.len;
    ensure_bus(m,lay.buses_count-1);
    for &bus,i in m.buses {
        if i < lay.buses_count {
            bus_settings(bus,p[lay.buses_start+i*BUS_FLOATS..],i == 0,i >= active);
        } else { bus_settings(bus,p[..0],i == 0,false); }
    }
    for &v in m.playing { v.seen = false; }
    for i in lay.voices_count { schedule_clip<Decode>(m,assets,cat,p,lay,space,i,true); }
    for &v in m.playing {
        if v.id >= 0 && !v.seen && v.fade.goal != 0.0 { fade_out(v,m.now); }
    }
    for i in lay.sounds_count { schedule_clip<Decode>(m,assets,cat,p,lay,space,i,false); }

    let last_bus = synth_apply(m.synths,p[lay.synth_start..],p[HDR_SYNTH_COUNT] as i64);
    ensure_bus(m,last_bus);
    // Each bus receives its authored target above. Apply the monitor
    // after implicit voice and synth buses exist, before their first block.
    if m.monitor.muted != 0 || m.monitor.soloed != 0 {
        for &bus,i in m.buses {
            if !audible(m.monitor,i) { glide_to(bus.gain,0.0,i >= active); }
        }
    }
}

fn mix_samples<Decode>(m: Mixer&, count: i64, pcm: u8[>..]&) {
    pcm.clear();
    for i in count {
        if m.taken == MIX_QUANTUM { mix_quantum<Decode>(m); }
        for ch in 2 {
            binary::write_f32le(pcm,clamp_f32(m.buses[0].dry[m.taken*2+ch],-1.0,1.0));
        }
        m.taken += 1;
    }
}
