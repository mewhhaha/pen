// Decode short sounds once and read longer voices through independent,
// bounded PCM windows. Files are opened only by the AOT player.
import std;
import os;
import math;
import binary;
import math_ext;
import window_wire;
import resample;
import ogg;

fn pcm_value(raw: const u8[:], at: i64, width: i64, floating: bool) -> f32 {
    if floating { return binary::f32_of_bits(binary::u32le(raw,at)); }
    if width == 1 { return ((raw[at] as f32)-128.0)/128.0; }
    if width == 2 { return ((binary::u16le(raw,at) as! i16) as f32)/32768.0; }
    let word = if width == 4 { binary::u32le(raw,at) } else {
        (binary::u16le(raw,at) as u32 << 8) | (raw[at+2] as u32 << 24)
    };
    return ((word as! i32) as f32)/2147483648.0;
}

fn wav(raw: const u8[:], samples: f32[>..]&, encoded: u8[>..]&) -> SoundClip {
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
            if encoding == 65534 && n >= 40 { encoding = binary::u16le(raw,off+24) as i64; }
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
            if clip.frames > clip.rate*(STREAM_THRESHOLD/48000) {
                clip.mono = clip.channels == 1;
                clip.encoded_at = encoded.len;
                clip.sample_width = size;
                clip.float_pcm = encoding == 3;
                encoded.append(raw[off..off+n]);
                return clip;
            }
            for i in n/size {
                let value = pcm_value(raw,off+i*size,size,encoding == 3);
                if !is_finite_f32(value) { samples.resize(clip.offset,0.0); return bad; }
                if clip.channels == 2 && i%2 == 1 && samples[samples.len-1] != value { clip.mono = false; }
                samples.push(value);
            }
            return clip;
        }
        off += n+n%2;
    }
    return bad;
}

fn opus_clip<Decode>(web: bool, raw: u8[>..]&, samples: f32[>..]&, encoded: u8[>..]&) -> SoundClip {
    let bad = SoundClip { rate: -1 };
    if raw.len < 4 || raw.len > MAX_OPUS_BYTES || raw[..4] != "OggS" { return bad; }
    if web {
        let frames,mono = ogg_length(raw);
        if frames <= 0 { return bad; }
        if frames > STREAM_THRESHOLD {
            let at = encoded.len;
            encoded.append(raw);
            return SoundClip { rate: 48000, frames: frames, channels: 2, mono: mono,
                               encoded_at: at, ogg_size: raw.len };
        }
        let base = samples.len;
        samples.resize(base+frames*2,0.0);
        if !decode_ogg<Decode>(raw,0,samples[base..]) {
            samples.resize(base,0.0);
            return bad;
        }
        var both = true;
        for i in frames {
            if samples[base+2*i] != samples[base+2*i+1] { both = false; break; }
        }
        return SoundClip { rate: 48000, frames: frames, channels: 2, mono: both, offset: base };
    }
    send_word(WINDOW_OPUS);
    send_word(raw.len as u32);
    write_stdout(raw);
    flush_stdout();
    if !read_exact(raw,4) { return bad; }
    let frames = binary::u32le(raw,0) as i64;
    if frames == 0 || frames > MAX_OPUS_FRAMES { return bad; }
    if frames > STREAM_THRESHOLD {
        if !read_exact(raw,8) { return bad; }
        return SoundClip { rate: 48000, frames: frames, channels: 2,
                           mono: binary::u32le(raw,4) == 1, opus: binary::u32le(raw,0) as i64 };
    }
    if !read_exact(raw,frames*8) { return bad; }
    var clip = SoundClip { offset: samples.len, frames: frames, rate: 48000, channels: 2 };
    for i in clip.frames {
        let l = binary::f32_of_bits(binary::u32le(raw,i*8));
        let r = binary::f32_of_bits(binary::u32le(raw,i*8+4));
        if l != r { clip.mono = false; }
        samples.push(l);
        samples.push(r);
    }
    return clip;
}

struct AudioSource {
    samples: f32[:], kernels: const f32[:],
    encoded: const u8[:], windows: f32[:],
}

struct AudioStream {
    slot: i64 = -1, first: i64 = 0, end: i64 = 0, failed: bool = false,
}

fn claim_stream(claimed: bool[:], windows: f32[>..]&) -> i64 {
    for &used,i in claimed {
        if used { continue; }
        used = true;
        let need = (i+1)*STREAM_WINDOW*2;
        if windows.len < need { windows.resize(need,0.0); }
        return i;
    }
    return -1;
}

fn fill_window<Decode>(v: AudioStream&, clip: const SoundClip&, src: AudioSource&, start: i64) -> bool {
    v.first = start;
    let left = clip.source_frames-start;
    let n = if left < STREAM_WINDOW { left } else { STREAM_WINDOW };
    let dest = v.slot*STREAM_WINDOW*2;
    if clip.opus >= 0 {
        var bytes: u8[>..] = [];
        binary::write_u32le(bytes,WINDOW_OPUS_READ);
        binary::write_u32le(bytes,clip.opus as u32);
        binary::write_u32le(bytes,v.slot as u32);
        binary::write_u32le(bytes,start as u32);
        binary::write_u32le(bytes,n as u32);
        write_stdout(bytes); flush_stdout();
        if !read_exact(bytes,4) || binary::u32le(bytes,0) != n || !read_exact(bytes,n*8) { return false; }
        for i in n*2 { src.windows[dest+i] = binary::f32_of_bits(binary::u32le(bytes,i*4)); }
    } else if clip.ogg_size > 0 {
        let data = src.encoded[clip.encoded_at..clip.encoded_at+clip.ogg_size];
        if !decode_ogg<Decode>(data,start,src.windows[dest..dest+2*n]) { return false; }
    } else {
        let base = clip.encoded_at+start*clip.channels*clip.sample_width;
        for i in n*clip.channels {
            let x = pcm_value(src.encoded,base+i*clip.sample_width,clip.sample_width,clip.float_pcm);
            if !is_finite_f32(x) { return false; }
            src.windows[dest+i] = x;
        }
    }
    v.end = start+n;
    return true;
}

fn stream_sample<Decode>(v: AudioStream&, clip: const SoundClip&, src: AudioSource&, index: i64) -> Stereo {
    if v.slot < 0 {
        if clip.converted < 0 { return sample_at(clip,src.samples,src.kernels,index); }
        // Each cached block has one presence flag followed by stereo PCM.
        // Fill only the blocks that a playhead actually visits.
        let chunk_index = index/MIX_QUANTUM;
        let at = clip.converted+chunk_index*(MIX_STEREO+1);
        let first = chunk_index*MIX_QUANTUM;
        if src.samples[at] == 0.0 {
            for i in min(MIX_QUANTUM,clip.frames-first) {
                let s = sample_at(clip,src.samples,src.kernels,first+i);
                src.samples[at+1+2*i] = s.l;
                src.samples[at+2+2*i] = s.r;
            }
            src.samples[at] = 1.0;
        }
        let pos = at+1+2*(index-first);
        return Stereo { src.samples[pos],src.samples[pos+1] };
    }
    if v.failed { return Stereo {}; }
    let center = floor(index*clip.ratio) as! i64;
    let radius = if clip.ratio == 1.0 { 0 } else { SINC_TAPS/2 };
    let lo = if center > radius { center-radius } else { 0 };
    let hi = if radius == 0 { center+1 } else { center+radius };
    if lo < v.first || (hi > v.end && v.end != clip.source_frames) {
        if !fill_window<Decode>(v,clip,src,lo) {
            v.failed = true;
            write_stderr("could not read audio stream\n");
            return Stereo {};
        }
    }
    // sample_at indexes in source coordinates, including the filter taps
    // on either side. Shift the origin so it reads only this voice's PCM.
    var view = clip;
    view.offset = v.slot*STREAM_WINDOW*2-v.first*clip.channels;
    return sample_at(view,src.windows,src.kernels,index);
}
