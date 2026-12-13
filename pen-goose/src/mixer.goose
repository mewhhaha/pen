// Fixed 60 Hz session ticks feed 48 kHz interleaved stereo PCM on both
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

fn wav(raw: const u8[:], samples: f32[>..]&) -> SoundClip {
    let bad = SoundClip { rate: -1 };
    if raw.len < 12 || raw[..4] != "RIFF" || raw[8..12] != "WAVE" { return bad; }
    var off: i64 = 12;
    var clip = SoundClip { offset: samples.len };
    var bits: i64 = 0;
    var encoding: i64 = 0;
    while off+8 <= raw.len {
        let tag = raw[off..off+4];
        let n = binary::u32le(raw,off+4) as i64;
        off += 8;
        if off+n > raw.len { return bad; }
        if tag == "fmt " && n >= 16 {
            encoding = binary::u16le(raw,off) as i64;
            clip.channels = binary::u16le(raw,off+2) as i64;
            clip.rate = binary::u32le(raw,off+4) as i64;
            bits = binary::u16le(raw,off+14) as i64;
        }
        if tag == "data" && clip.rate > 0 && n > 0 {
            if clip.channels < 1 || clip.channels > 2 { return bad; }
            if !(encoding == 1 && (bits == 8 || bits == 16 || bits == 24 || bits == 32)) &&
               !(encoding == 3 && bits == 32) { return bad; }
            let size = bits/8;
            if n%(size*clip.channels) != 0 { return bad; }
            clip.frames = n/size/clip.channels;
            for i in n/size {
                let p = off+i*size;
                var value: f32 = 0.0;
                if encoding == 3 {
                    value = binary::f32_of_bits(binary::u32le(raw,p));
                    if !is_finite_f32(value) { samples.resize(clip.offset,0.0); return bad; }
                } else if bits == 16 {
                    value = ((binary::u16le(raw,p) as! i16) as f32)/32768.0;
                } else if bits == 8 {
                    value = ((raw[p] as f32)-128.0)/128.0;
                } else {
                    let word = if bits == 32 { binary::u32le(raw,p) } else {
                        (binary::u16le(raw,p) as u32 << 8) | (raw[p+2] as u32 << 24)
                    };
                    value = ((word as! i32) as f32)/2147483648.0;
                }
                if clip.channels == 2 && i%2 == 1 && samples[samples.len-1] != value { clip.mono = false; }
                samples.push(value);
            }
            return clip;
        }
        off += n+n%2;
    }
    return bad;
}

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
    cached: i64 = -1, sample: Stereo = Stereo {},
}

root struct Mixer {
    revision: i64 = 0,
    web: bool = false,
    clips: SoundClip[>..] = [],
    samples: f32[>..] = [],
    kernels: f32[>..] = [],
    playing: Playback[>..] = [],
    synths: Synth[>..] = [],
    buses: MixBus[>..] = [],
    reverb: Reverb = Reverb {},
    room_a: Complex[>..] = [], room_b: Complex[>..] = [],
    now: i64 = 0,
    taken: i64 = MIX_QUANTUM,
}

fn opus_clip(web: bool, raw: u8[>..]&, samples: f32[>..]&) -> SoundClip {
    let bad = SoundClip { rate: -1 };
    if !web {
        if raw.len < 4 || raw.len > MAX_OPUS_BYTES || raw[..4] != "OggS" { return bad; }
        send_word(WINDOW_OPUS);
        send_word(raw.len as u32);
        write_stdout(raw);
        flush_stdout();
        if !read_exact(raw,4) { return bad; }
        let frames = binary::u32le(raw,0) as i64;
        if frames == 0 || frames > MAX_OPUS_FRAMES || !read_exact(raw,frames*8) { return bad; }
    }
    if raw.len == 0 || raw.len%8 != 0 || raw.len/8 > MAX_OPUS_FRAMES { return bad; }
    var clip = SoundClip { offset: samples.len, frames: raw.len/8, rate: 48000, channels: 2 };
    for i in clip.frames {
        let l = binary::f32_of_bits(binary::u32le(raw,i*8));
        let r = binary::f32_of_bits(binary::u32le(raw,i*8+4));
        if l != r { clip.mono = false; }
        samples.push(l);
        samples.push(r);
    }
    return clip;
}

fn load_sound(m: Mixer&, assets: const u8[:], cat: const Catalog&, id: i64) -> bool {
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
                m.clips[id] = opus_clip(m.web,raw,m.samples);
            } else { m.clips[id] = wav(raw,m.samples); }
        }
        prepare_rate(m.clips[id],m.kernels);
        if m.clips[id].rate < 0 { write_stderr(str("cannot decode sound ",file,"\n")); }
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
fn schedule_clip(m: Mixer&, assets: const u8[:], cat: const Catalog&, frame: const f32[:],
                 lay: const PacketLayout&, space: const Acoustics&, i: i64, persistent: bool) {
    let at = if persistent { lay.voices_start+i*VOICE_FLOATS } else { lay.sounds_start+i*SOUND_FLOATS };
    let p = frame[at..];
    let base: i64 = if persistent { 1 } else { 0 };
    let clip = p[base+LANE_SOUND_CLIP] as i64;
    let bus = p[base+LANE_SOUND_BUS] as i64;
    if !load_sound(m,assets,cat,clip) { return; }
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

fn read_playhead(v: Playback&, clip: const SoundClip&, data: const f32[:], kernels: const f32[:]) -> Stereo {
    let index = v.position as! i64;
    let frac = v.position-index;
    let a = if v.cached == index { v.sample } else { sample_at(clip,data,kernels,index) };
    if frac == 0.0 { return a; }
    let next = if index+1 < clip.frames { index+1 } else if v.looping { 0 } else { index };
    let b = sample_at(clip,data,kernels,next);
    v.cached = next;
    v.sample = b;
    return Stereo { (a.l*(1.0-frac)+b.l*frac) as! f32, (a.r*(1.0-frac)+b.r*frac) as! f32 };
}

fn play_block(v: Playback&, clip: const SoundClip&, data: const f32[:], kernels: const f32[:],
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
        let x = read_playhead(v,clip,data,kernels);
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

fn mix_quantum(m: Mixer&) {
    let glide = 1.0-exp_pure(-1.0/(48.0*AUDIO_GLIDE_MS));
    let quantum_glide = 1.0-exp_pure(-MIX_QUANTUM/(48.0*AUDIO_GLIDE_MS));
    var rms: f64[MAX_BUSES] = [0.0; MAX_BUSES];
    for &bus,i in m.buses {
        rms[i] = bus.rms;
        for j in MIX_STEREO { bus.dry[j] = 0.0; bus.send[j] = 0.0; }
    }
    for &v in m.playing {
        play_block(v,m.clips[v.clip],m.samples,m.kernels,m.buses[v.bus],m.now,glide,quantum_glide);
    }
    if m.synths.len > 0 { synth_block(m.synths,m.buses); }
    m.now += MIX_QUANTUM;
    var at: i64 = 0;
    while at < m.playing.len {
        let v: Playback& = m.playing[at];
        let leaving = v.fade.goal == 0.0;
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
    m.taken = 0;
}

fn mix_frame(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:], lay: const PacketLayout&, pcm: u8[>..]&) {
    if m.revision != cat.revision {
        m.revision = cat.revision;
        m.clips.clear();
        m.samples.clear();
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
    for i in lay.voices_count { schedule_clip(m,assets,cat,p,lay,space,i,true); }
    for &v in m.playing {
        if v.id >= 0 && !v.seen && v.fade.goal != 0.0 { fade_out(v,m.now); }
    }
    for i in lay.sounds_count { schedule_clip(m,assets,cat,p,lay,space,i,false); }

    let last_bus = synth_apply(m.synths,p[lay.synth_start..],p[HDR_SYNTH_COUNT] as i64);
    ensure_bus(m,last_bus);
    pcm.clear();
    for i in WINDOW_SAMPLES {
        if m.taken == MIX_QUANTUM { mix_quantum(m); }
        for ch in 2 {
            binary::write_f32le(pcm,clamp_f32(m.buses[0].dry[m.taken*2+ch],-1.0,1.0));
        }
        m.taken += 1;
    }
}
