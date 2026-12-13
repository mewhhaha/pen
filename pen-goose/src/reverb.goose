// Deterministic room responses are generated on the first nonzero send.
// Changing room fades in the new response over the tail of the old one.
import std;
import math;
import math_ext;
import audio_dsp;
import convolution;
import rooms;

const DB_SIXTY: f64 = -6.907755278982137;

// Each early reflection has independent low, middle and high gain.
// Fractional delays place the direct impulse between two adjacent samples.
struct ReflectedBands {
    low: f64 = 0.0, mid: f64 = 0.0, high: f64 = 0.0,
}

fn early_reflections(room: const Room&, longest: f64, early: Complex[>..]&) -> f64 {
    let n = (ceil((longest+0.001)*MIX_RATE) as! i64)+2;
    let a = 1.0-exp_pure(-TAU*450.0/MIX_RATE);
    let b = 1.0-exp_pure(-TAU*2400.0/MIX_RATE);
    var energy = 0.0;
    for ch in 2 {
        var taps: ReflectedBands[>..] = [];
        taps.resize(n,ReflectedBands {});
        for i in room.count {
            let t = room.taps[i];
            let angle = ((t.pan as f64)+1.0)*0.5*HALF_PI;
            let gain = (room.early as f64)*(if ch == 0 { cos_pure(angle) } else { sin_pure(angle) });
            let delta = 0.00065*t.pan;
            let at = ((t.delay as f64)+max_f64(0.0,if ch == 0 { delta } else { -delta }))*MIX_RATE;
            let idx = floor(at) as! i64;
            let frac = at-idx;
            for k in 2 {
                let w = gain*(if k == 0 { 1.0-frac } else { frac });
                taps[idx+k].low += w*t.low;
                taps[idx+k].mid += w*t.mid;
                taps[idx+k].high += w*t.high;
            }
        }
        var lo = 0.0; var m_lo = 0.0; var m_hi = 0.0; var hi = 0.0;
        for i in early.len {
            let tap = if i < n { taps[i] } else { ReflectedBands {} };
            lo += a*(tap.low-lo);
            m_lo += a*(tap.mid-m_lo);
            m_hi += b*(tap.mid-m_hi);
            hi += b*(tap.high-hi);
            let value = lo+(m_hi-m_lo)+(tap.high-hi);
            if i >= n && abs_f64(value) < 1e-18 && abs_f64(lo) < 1e-18 && abs_f64(m_lo) < 1e-18 { break; }
            if ch == 0 { early[i].re = value; } else { early[i].im = value; }
            energy += value*value;
        }
    }
    let peak = max_f64(0.25,room.early);
    let limit = 2.0*peak*peak;
    return if energy > limit { sqrt(limit/energy) } else { 1.0 };
}

fn room_impulse(room: const Room&, impulse: Complex[>..]&) {
    let rt = if room.decay > 0.0 { clamp_f64(room.decay,0.15,6.0) } else { 1.5 };
    let delay = if room.traced { room.predelay as f64 } else { 0.012 };
    let onset = if room.traced { 125.0 } else { 250.0 };
    var longest = 0.0;
    for i in room.count { longest = max_f64(longest,room.taps[i].delay); }
    let seconds = if room.traced { clamp_f64(max_f64(delay+rt+0.12,longest+0.08),0.25,6.2) } else { rt+0.1 };
    let length = floor(seconds*MIX_RATE+0.5) as! i64;
    let damp = room.damping as f64;
    let lower = if room.traced || damp > 0.0 { 2400.0-2000.0*damp } else { 1200.0 };
    let span = if room.traced || damp > 0.0 { 9000.0*(1.0-0.7*damp) } else { 7000.0 };
    let time_hf = if room.traced || damp > 0.0 { 0.55-0.42*damp } else { 0.3 };
    let hf_step = exp_pure(-1.0/MIX_RATE/time_hf);
    let env_step = exp_pure(DB_SIXTY/MIX_RATE/rt);
    var seed_l: u32 = 0x2545f491;
    var seed_r: u32 = 0x9e3779b9;
    var low_l = 0.0; var low_r = 0.0;
    var energy = 0.0;
    var hf = 1.0; var env = 0.0;
    impulse.resize(length,Complex {});
    for i in length {
        let t = i*(1.0/MIX_RATE);
        if (i & 4095) == 0 { hf = exp_pure(-t/time_hf); }
        let alpha = 1.0-exp_pure(-TAU/MIX_RATE*(lower+span*hf));
        hf *= hf_step;
        low_l += alpha*(audio_random(seed_l)-low_l);
        low_r += alpha*(audio_random(seed_r)-low_r);
        let since = t-delay;
        if since < 0.0 { continue; }
        if env == 0.0 || (i & 4095) == 0 { env = exp_pure(DB_SIXTY*since/rt); }
        let level = env*min_f64(1.0,since*onset)*min_f64(1.0,(seconds-t)*12.5);
        env *= env_step;
        let l = low_l*level;
        let r = low_r*level;
        impulse[i] = Complex { l,r };
        energy += l*l+r*r;
    }
    var scale = if energy > 0.0 { sqrt(2.0/energy) } else { 1.0 };
    if room.traced { scale *= (room.late as f64)*(1.0-0.78*room.outdoor); }
    var early: Complex[>..] = [];
    var cap = 0.0;
    if room.count > 0 && room.early > 0.0 {
        early.resize(length,Complex {});
        cap = early_reflections(room,longest,early);
    }
    for &v,i in impulse {
        let t = if cap == 0.0 { Complex {} } else { early[i] };
        v.re = ((v.re*scale+t.re*cap) as! f32) as f64;
        v.im = ((v.im*scale+t.im*cap) as! f32) as f64;
    }
}

struct Reverb {
    current: Room = Room {},
    requested: Room = Room {},
    latest: i64 = 0,
    fade: f64 = 1.0,
    stages: Convolver[2] = [Convolver {}; 2],
}

fn change_room(r: Reverb&, room: const Room&) {
    if !room_changed(r.current,room) { return; }
    r.requested = room;
    if r.fade < 1.0 { return; }
    r.latest = 1-r.latest;
    r.stages[r.latest] = Convolver {};
    r.current = room;
    r.fade = 0.0;
}

fn reverb_block(r: Reverb&, incoming: Complex[>..]&, outgoing: Complex[>..]&, send: f32[:]) {
    let c: Convolver& = r.stages[r.latest];
    for x in send {
        if x != 0.0 {
            if c.length == 0 {
                var response: Complex[>..] = [];
                room_impulse(r.current,response);
                convolver_init(c,response,incoming);
            }
            // Flush the final delayed FFT before suspending a silent room.
            c.remaining = c.length+2*TAIL_BLOCK;
            break;
        }
    }
    var wet: f32[MIX_STEREO] = [0.0; MIX_STEREO];
    convolve_quantum(c,incoming,send,wet);
    if r.fade < 1.0 {
        convolve_quantum(r.stages[1-r.latest],outgoing,wet[..0],send);
        for i in MIX_QUANTUM {
            let k = r.fade as! f32;
            for ch in 2 {
                let j = 2*i+ch;
                send[j] = wet[j]*k+send[j]*(1.0-k);
            }
            r.fade = min_f64(1.0,r.fade+1.0/(0.25*MIX_RATE));
        }
        if r.fade >= 1.0 {
            let pending = r.requested;
            change_room(r,pending);
        }
    } else {
        for i in MIX_STEREO { send[i] = wet[i]; }
    }
}
