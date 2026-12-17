// Blackman-windowed sinc at the lower Nyquist frequency. The clip stays
// at its source rate. Read just the 32 taps around a requested output
// sample so a short sound in a long file does not convert the entire file.
import std;
import math;
import math_ext;
import audio_dsp;

const SINC_TAPS: i64 = 32;
const SINC_PHASES: i64 = 32;

struct SoundClip {
    offset: i64 = 0,
    frames: i64 = 0,
    rate: i64 = 0,
    channels: i64 = 1,
    mono: bool = true,
    source_frames: i64 = 0,
    ratio: f64 = 1.0,
    kernel: i64 = 0,
    converted: i64 = -1,
    // Short sounds use the session sample pool. A longer file stores
    // either a device track number or a span in the encoded audio.
    opus: i64 = -1, ogg_size: i64 = 0,
    encoded_at: i64 = 0, sample_width: i64 = 0, float_pcm: bool = false,
}

fn prepare_rate(clip: SoundClip&, kernels: f32[>..]&) {
    clip.source_frames = clip.frames;
    if clip.rate <= 0 || clip.frames <= 0 { clip.rate = -1; return; }
    if clip.rate == 48000 { return; }
    clip.ratio = clip.rate/MIX_RATE;
    clip.frames = (clip.source_frames/clip.ratio) as! i64;
    if clip.frames == 0 { clip.rate = -1; return; }
    clip.kernel = kernels.len;
    let scale = 0.9*min_f64(1.0,1.0/clip.ratio);
    for phase in SINC_PHASES+1 {
        let shift = (phase as f64)/SINC_PHASES;
        for i in SINC_TAPS {
            let angle = scale*PI*(i-SINC_TAPS/2-shift);
            let sinc = if angle == 0.0 { scale } else { scale*sin_pure(angle)/angle };
            let x = TAU*(i-shift)/SINC_TAPS;
            let window = 0.42-0.5*cos_pure(x)+0.08*cos_pure(2.0*x);
            kernels.push((sinc*window) as! f32);
        }
    }
}

struct Stereo {
    l: f32 = 0.0, r: f32 = 0.0,
}

fn sample_at(clip: const SoundClip&, data: const f32[:], kernels: const f32[:], index: i64) -> Stereo {
    if clip.ratio == 1.0 {
        let off = clip.offset+index*clip.channels;
        return Stereo { data[off], data[off+clip.channels-1] };
    }
    let position = index*clip.ratio;
    let base = floor(position);
    let at = (base as! i64)-SINC_TAPS/2;
    let frac = (position-base)*SINC_PHASES;
    let phase = min_f64(frac,SINC_PHASES-1) as! i64;
    let mix = frac-phase;
    let first = clip.kernel+phase*SINC_TAPS;
    var l1: f32 = 0.0; var l2: f32 = 0.0;
    var r1: f32 = 0.0; var r2: f32 = 0.0;
    for i in SINC_TAPS {
        if at+i < 0 || at+i >= clip.source_frames { continue; }
        let p = clip.offset+(at+i)*clip.channels;
        let a = kernels[first+i];
        let b = kernels[first+i+SINC_TAPS];
        l1 += data[p]*a;
        l2 += data[p]*b;
        if !clip.mono {
            r1 += data[p+1]*a;
            r2 += data[p+1]*b;
        }
    }
    let l = ((1.0-mix)*l1+mix*l2) as! f32;
    return Stereo { l, if clip.mono { l } else { ((1.0-mix)*r1+mix*r2) as! f32 } };
}
