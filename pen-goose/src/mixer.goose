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

struct SoundClip {
    offset: i64 = 0,
    frames: i64 = 0,
    rate: i64 = 0,
    channels: i64 = 1,
    mono: bool = true,
}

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

struct FilterState {
    x1: f64 = 0.0, x2: f64 = 0.0, y1: f64 = 0.0, y2: f64 = 0.0,
}

struct Lowpass {
    b: f64 = 1.0, a1: f64 = 0.0, a2: f64 = 0.0,
    open: bool = true,
    channels: FilterState[2] = [FilterState {}; 2],
}

fn set_cutoff(filter: Lowpass&, hz: f64) {
    filter.open = hz >= AUDIO_OPEN;
    if filter.open { return; }
    if hz <= 0.0 { filter.b = 0.0; filter.a1 = 0.0; filter.a2 = 0.0; return; }
    let theta = PI*hz/24000.0;
    let alpha = sin_pure(theta)*0.7071067811865476;
    let k = 1.0/(1.0+alpha);
    let c = cos_pure(theta);
    filter.b = (1.0-c)*0.5*k;
    filter.a1 = -2.0*c*k;
    filter.a2 = (1.0-alpha)*k;
}

fn filtered(filter: Lowpass&, ch: i64, x: f64) -> f64 {
    let s = filter.channels[ch];
    let y = if filter.open { x } else {
        filter.b*(x+2.0*s.x1+s.x2)-filter.a1*s.y1-filter.a2*s.y2
    };
    filter.channels[ch] = FilterState { x,s.x1,y,s.y1 };
    return y;
}

struct Playback {
    id: i64 = -1, clip: i64 = 0, bus: i64 = 0,
    seen: bool = false, looping: bool = false,
    position: f64 = 0.0, step: f64 = 0.0,
    gain: f64 = 0.0, target: f64 = 0.0, pan: f64 = 0.0,
    fade: f64 = 1.0, change: f64 = 0.0, release: f64 = 0.03,
    filter: Lowpass = Lowpass {},
}

root struct Mixer {
    revision: i64 = 0,
    web: bool = false,
    clips: SoundClip[>..] = [],
    samples: f32[>..] = [],
    playing: Playback[>..] = [],
    filters: Lowpass[MAX_BUSES] = [Lowpass {}; MAX_BUSES],
    volumes: f64[MAX_BUSES] = [1.0; MAX_BUSES],
    buses: f64[>..] = [],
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
        if m.clips[id].rate < 0 { write_stderr(str("cannot decode sound ",file,"\n")); }
    }
    return m.clips[id].rate > 0;
}

// A voice with the same id, clip and bus keeps its cursor between packets.
// An absent id fades out. A sound is a new playback on each published frame.
fn schedule_clip(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:], persistent: bool) {
    let base: i64 = if persistent { 1 } else { 0 };
    let clip = p[base+LANE_SOUND_CLIP] as i64;
    let bus = p[base+LANE_SOUND_BUS] as i64;
    if !load_sound(m,assets,cat,clip) { return; }
    let rate = m.clips[clip].rate;
    let id: i64 = if persistent { p[LANE_VOICE_ID] as i64 } else { -1 };
    var idx = m.playing.len;
    if persistent {
        for &v,i in m.playing {
            if v.id == id {
                if v.seen { return; }
                if v.clip == clip && v.bus == bus { idx = i; }
                else { v.id = -2; }
                break;
            }
        }
    }
    let gain = p[base+LANE_SOUND_GAIN] as f64;
    if idx == m.playing.len {
        if idx >= MAX_VOICES*2+MAX_SOUNDS*2 { return; }
        var fresh = Playback { id: id, clip: clip, bus: bus, gain: gain };
        if persistent {
            fresh.position = max_f64(0.0,p[LANE_VOICE_START])*rate;
            if p[LANE_VOICE_FADE_IN] > 0.0 {
                fresh.fade = 0.0;
                fresh.change = 1.0/(p[LANE_VOICE_FADE_IN]*48000.0);
            }
        }
        m.playing.push(fresh);
    }
    var v = m.playing[idx];
    v.seen = true;
    v.target = gain;
    v.step = max_f64(0.0,p[base+LANE_SOUND_PITCH])*rate/48000.0;
    v.pan = clamp_f64(p[base+LANE_SOUND_PAN],-1.0,1.0);
    set_cutoff(v.filter,p[base+LANE_SOUND_LOWPASS]);
    if persistent {
        v.looping = p[LANE_VOICE_LOOPING] == 1.0;
        v.release = max_f64(0.03,p[LANE_VOICE_FADE_OUT]);
        if v.change < 0.0 { v.change = (1.0-v.fade)/(48000.0*max_f64(0.03,p[LANE_VOICE_FADE_IN])); }
    }
    m.playing[idx] = v;
}

fn play_block(v: Playback&, clip: const SoundClip&, data: const f32[:], out: f64[:]) -> bool {
    if !v.seen && v.id != -1 && v.change >= 0.0 { v.change = -v.fade/(48000.0*v.release); }
    let angle = if clip.mono { (v.pan+1.0)*HALF_PI*0.5 } else if v.pan <= 0.0 { (v.pan+1.0)*HALF_PI } else { v.pan*HALF_PI };
    let left = cos_pure(angle);
    let right = sin_pure(angle);
    let glide = 1.0-exp_pure(-1.0/(48.0*AUDIO_GLIDE_MS));
    for i in WINDOW_SAMPLES {
        if v.fade <= 0.0 && v.change < 0.0 { return false; }
        if v.position >= clip.frames {
            if !v.looping { return v.seen && v.id >= 0; }
            v.position -= floor(v.position/clip.frames)*clip.frames;
            if v.position < 0.0 || v.position >= clip.frames { v.position = 0.0; }
        }
        let pos = v.position as! i64;
        let frac = v.position-pos;
        let next = if pos+1 < clip.frames { pos+1 } else if v.looping { 0 } else { pos };
        let a = clip.offset+pos*clip.channels;
        let b = clip.offset+next*clip.channels;
        let l = filtered(v.filter,0,data[a]*(1.0-frac)+data[b]*frac);
        let r = if clip.mono { l } else { filtered(v.filter,1,data[a+1]*(1.0-frac)+data[b+1]*frac) };
        let gain = v.gain*v.fade;
        out[i*2] += gain*(if clip.mono || v.pan > 0.0 { l*left } else { l+r*left });
        out[i*2+1] += gain*(if clip.mono || v.pan <= 0.0 { r*right } else { r+l*right });
        v.gain += (v.target-v.gain)*glide;
        v.position += v.step;
        v.fade = min_f64(1.0,v.fade+v.change);
    }
    return true;
}

fn mix_frame(m: Mixer&, assets: const u8[:], cat: const Catalog&, p: const f32[:], lay: const PacketLayout&, pcm: u8[>..]&) {
    if m.revision != cat.revision {
        m.revision = cat.revision;
        m.clips.clear();
        m.samples.clear();
        m.playing.clear();
    }
    if m.clips.len == 0 { m.clips.resize(cat.sounds.len,SoundClip {}); }
    for &v in m.playing { v.seen = false; }
    for i in lay.voices_count { schedule_clip(m,assets,cat,p[lay.voices_start+i*VOICE_FLOATS..],true); }
    for i in lay.sounds_count { schedule_clip(m,assets,cat,p[lay.sounds_start+i*SOUND_FLOATS..],false); }
    let stride = WINDOW_SAMPLES*2;
    var count = lay.buses_count;
    for v in m.playing { if v.bus >= count { count = v.bus+1; } }
    m.buses.clear();
    m.buses.resize(stride*count,0.0);
    var kept: i64 = 0;
    for v in m.playing {
        var current = v;
        if play_block(current,m.clips[v.clip],m.samples,m.buses[v.bus*stride..(v.bus+1)*stride]) {
            m.playing[kept] = current;
            kept += 1;
        }
    }
    m.playing.resize(kept,Playback {});
    for i in lay.buses_count {
        let at = lay.buses_start+i*BUS_FLOATS;
        m.volumes[i] = p[at+LANE_BUS_GAIN];
        set_cutoff(m.filters[i],p[at+LANE_BUS_LOWPASS]);
    }
    pcm.clear();
    for i in stride {
        var sum = 0.0;
        for bus in count {
            sum += m.volumes[bus]*filtered(m.filters[bus],i%2,m.buses[bus*stride+i]);
        }
        binary::write_f32le(pcm,clamp_f64(sum,-1.0,1.0) as! f32);
    }
}
