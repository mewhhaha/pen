// Procedural voices stay alive by ID. Oscillator phases, envelopes, filter
// state and overlapping grains all run on the audio clock.
import std;
import math;
import math_ext;
import audio_dsp;
import packets;

const SYNTH_SINE: i64 = 0;
const SYNTH_SAW: i64 = 1;
const SYNTH_SQUARE: i64 = 2;
const SYNTH_TRIANGLE: i64 = 3;
const SYNTH_NOISE: i64 = 4;
const SYNTH_GRANULAR: i64 = 5;

const ENV_ATTACK: i64 = 0;
const ENV_DECAY: i64 = 1;
const ENV_SUSTAIN: i64 = 2;
const ENV_RELEASE: i64 = 3;
const ENV_DONE: i64 = 4;

struct Envelope {
    stage: i64 = ENV_ATTACK, level: f64 = 0.0, retrigger: bool = false,
    attack: f64 = 0.0, decay: f64 = 0.0, sustain: f64 = 0.0, release: f64 = 0.0,
    follow: f64 = 0.0, from_level: f64 = 0.0, release_at: f64 = 0.0,
}

fn envelope_rates(e: Envelope&, p: const f32[:], fresh: bool) {
    let attack = clamp_f64(p[LANE_SYNTH_VOICE_ATTACK],0.0,10.0);
    let decay = clamp_f64(p[LANE_SYNTH_VOICE_DECAY],0.0,10.0);
    let release = clamp_f32(p[LANE_SYNTH_VOICE_RELEASE],0.005,10.0) as f64;
    let instant = attack <= 1e-4;
    if fresh && instant {
        e.stage = ENV_DECAY;
        e.level = 1.0;
    } else if e.stage >= ENV_RELEASE {
        // Even zero-attack retriggers ramp over 3 ms to avoid a click.
        e.stage = ENV_ATTACK;
        e.retrigger = instant;
    }
    let duration = if e.retrigger { max_f64(0.003,attack) } else { attack };
    e.attack = 1.0/max_f64(1.0,duration*MIX_RATE);
    e.sustain = clamp_f64(p[LANE_SYNTH_VOICE_SUSTAIN],0.0,1.0);
    e.decay = if decay <= 1e-4 { 1.0 } else { (1.0-e.sustain)/max_f64(1.0,decay*MIX_RATE) };
    e.follow = 1.0-exp_pure(-1.0/(0.015*MIX_RATE));
    e.release = 1.0/(release*MIX_RATE);
}

fn envelope_sample(e: Envelope&) -> f64 {
    if e.stage == ENV_ATTACK {
        e.level += e.attack;
        if e.level >= 1.0 { e.level = 1.0; e.retrigger = false; e.stage = ENV_DECAY; }
    } else if e.stage == ENV_DECAY {
        e.level -= e.decay;
        if e.level <= e.sustain { e.level = e.sustain; e.stage = ENV_SUSTAIN; }
    } else if e.stage == ENV_SUSTAIN {
        e.level += (e.sustain-e.level)*e.follow;
    } else if e.stage == ENV_RELEASE {
        e.release_at += e.release;
        if e.release_at >= 1.0 { e.level = 0.0; e.stage = ENV_DONE; }
        else { e.level = e.from_level*(1.0-e.release_at); }
    }
    return e.level;
}

// State-variable lowpass with zero-delay feedback.
struct SynthFilter {
    a1: f64 = 0.0, a2: f64 = 0.0, a3: f64 = 0.0,
    s1: f64[2] = [0.0; 2], s2: f64[2] = [0.0; 2],
}

fn synth_filter_set(f: SynthFilter&, p: const f32[:]) {
    let hz = p[LANE_SYNTH_VOICE_CUTOFF];
    let q = p[LANE_SYNTH_VOICE_RESONANCE];
    let cutoff = if hz > 0.0 { clamp_f64(hz,20.0,AUDIO_OPEN) } else { AUDIO_OPEN as f64 };
    let resonance = if q > 0.0 { clamp_f64(q,0.5,20.0) } else { 0.7071067690849304 };
    let g = tan_pure(PI*clamp_f64(cutoff/MIX_RATE,1e-4,0.48));
    f.a1 = 1.0/(1.0+g*(g+1.0/resonance));
    f.a2 = g*f.a1;
    f.a3 = g*f.a2;
}

fn synth_filter_sample(f: SynthFilter&, ch: i64, v: f64) -> f64 {
    let a = f.s1[ch]; let b = f.s2[ch];
    let x = f.a1*a+f.a2*(v-b);
    let y = b+f.a2*a+f.a3*(v-b);
    f.s1[ch] = if abs_f64(2.0*x-a) < 1e-30 { 0.0 } else { 2.0*x-a };
    f.s2[ch] = if abs_f64(2.0*y-b) < 1e-30 { 0.0 } else { 2.0*y-b };
    return y;
}

struct Phasor {
    x: f64 = 1.0, y: f64 = 0.0, dx: f64 = 1.0, dy: f64 = 0.0,
}

fn rotate_phase(p: Phasor&) {
    let x = p.x;
    p.x = x*p.dx-p.y*p.dy;
    p.y = p.y*p.dx+x*p.dy;
}

struct Grain {
    remaining: i64 = 0,
    tone: Phasor = Phasor {}, window: Phasor = Phasor {},
    harmonic: f64 = 0.0, left: f64 = 0.0, right: f64 = 0.0,
}

struct Synth {
    id: i64 = 0, mode: i64 = 0, bus: i64 = 0, seen: bool = false,
    frequency: f64 = 0.0, detune: f64 = 0.0, gain: f64 = 0.0, pan: f64 = 0.0,
    wet: f32 = 0.0, left: f64 = 0.0, right: f64 = 0.0,
    phase: f64 = 0.0, step: f64 = 0.0, rng: u32 = 0,
    env: Envelope = Envelope {}, filter: SynthFilter = SynthFilter {},
    grain_samples: i64 = 0, grain_pitch: f64 = 1.0,
    hop: i64 = 0, cooldown: i64 = 0, grains: Grain[8] = [Grain {}; 8],
}

fn synth_params(v: Synth&, p: const f32[:], fresh: bool) {
    v.seen = true;
    v.id = p[LANE_SYNTH_VOICE_ID] as i64;
    if fresh { v.rng = (((v.id*2654435761) as! u32) ^ 0x517cc1b7 ^ 0x9e3779b9) | 1; }
    v.mode = p[LANE_SYNTH_VOICE_MODE] as i64;
    v.bus = p[LANE_SYNTH_VOICE_BUS] as i64;
    v.frequency = clamp_f64(p[LANE_SYNTH_VOICE_FREQUENCY],10.0,20000.0);
    v.detune = clamp_f64(p[LANE_SYNTH_VOICE_DETUNE],-2400.0,2400.0);
    v.step = clamp_f64(v.frequency*pow_pure(2.0,v.detune/1200.0),10.0,MIX_RATE*0.48)/MIX_RATE;
    v.gain = clamp_f64(p[LANE_SYNTH_VOICE_GAIN],0.0,4.0);
    v.pan = clamp_f64(p[LANE_SYNTH_VOICE_PAN],-1.0,1.0);
    let theta = (v.pan+1.0)*HALF_PI*0.5;
    v.left = cos_pure(theta); v.right = sin_pure(theta);
    v.wet = clamp_f32(p[LANE_SYNTH_VOICE_REVERB],0.0,2.0);
    let size = p[LANE_SYNTH_VOICE_GRAIN_SIZE];
    let pitch = p[LANE_SYNTH_VOICE_GRAIN_PITCH];
    let duration: f32 = if size > 0.0 { clamp_f32(size,0.01,0.5) } else { 0.06 };
    v.grain_pitch = if pitch > 0.0 { clamp_f64(pitch,0.25,4.0) } else { 1.0 };
    v.grain_samples = floor((duration as f64)*MIX_RATE+0.5) as! i64;
    v.hop = floor((duration as f64)*MIX_RATE*0.25+0.5) as! i64;
    envelope_rates(v.env,p,fresh);
    synth_filter_set(v.filter,p);
}

fn synth_grain(v: Synth&) {
    for &g in v.grains {
        if g.remaining > 0 { continue; }
        let cents = audio_random(v.rng)*max_f64(15.0,abs_f64(v.detune));
        let hz = clamp_f64(v.frequency*v.grain_pitch*pow_pure(2.0,cents/1200.0),20.0,MIX_RATE*0.45);
        let pan = clamp_f64(v.pan+audio_random(v.rng)*0.35,-1.0,1.0);
        let theta = (pan+1.0)*HALF_PI*0.5;
        let phase = TAU*(audio_random(v.rng)*0.5+0.5);
        let step = TAU*(hz/MIX_RATE);
        let window = TAU/v.grain_samples;
        g.remaining = v.grain_samples;
        g.harmonic = 0.25*clamp_f64((0.46*MIX_RATE-2.0*hz)/(0.08*MIX_RATE),0.0,1.0);
        g.left = cos_pure(theta); g.right = sin_pure(theta);
        g.tone = Phasor { cos_pure(phase),sin_pure(phase),cos_pure(step),sin_pure(step) };
        g.window = Phasor { 1.0,0.0,cos_pure(window),sin_pure(window) };
        break;
    }
}

fn granular_sample(v: Synth&, gain: f64) -> f32, f32 {
    if v.cooldown == 0 { synth_grain(v); v.cooldown = v.hop; }
    else { v.cooldown -= 1; }
    var l = 0.0; var r = 0.0;
    for &g in v.grains {
        if g.remaining == 0 { continue; }
        let wave = (1.0-g.harmonic)*g.tone.y+g.harmonic*(2.0*g.tone.y*g.tone.x);
        let x = wave*(1.0-g.window.x)*0.25;
        l += x*g.left; r += x*g.right;
        rotate_phase(g.tone);
        rotate_phase(g.window);
        g.remaining -= 1;
    }
    let left = synth_filter_sample(v.filter,0,l);
    let right = synth_filter_sample(v.filter,1,r);
    return (left*gain) as! f32,(right*gain) as! f32;
}

// Correct discontinuities in the wave (BLEP) or its slope (BLAMP).
fn synth_edge(t: f64, dt: f64) -> f64 {
    if t < dt { let x = t/dt; return x+x-x*x-1.0; }
    if t > 1.0-dt { let x = (t-1.0)/dt; return x*x+x+x+1.0; }
    return 0.0;
}

fn synth_corner(t: f64, dt: f64) -> f64 {
    if t < dt { let x = t/dt-1.0; return -x*x*x/3.0; }
    if t > 1.0-dt { let x = (t-1.0)/dt+1.0; return x*x*x/3.0; }
    return 0.0;
}

fn synth_sample(v: Synth&) -> f32, f32 {
    let level = envelope_sample(v.env);
    if level <= 0.0 { return 0.0,0.0; }
    let gain = level*v.gain;
    if v.mode == SYNTH_GRANULAR { return granular_sample(v,gain); }
    let t = v.phase; let dt = v.step;
    let half = if t >= 0.5 { t-0.5 } else { t+0.5 };
    var x = 0.0;
    if v.mode == SYNTH_SINE { x = sin_pure(TAU*t); }
    else if v.mode == SYNTH_SAW { x = 2.0*t-1.0-synth_edge(t,dt); }
    else if v.mode == SYNTH_SQUARE {
        x = (if t < 0.5 { 1.0 } else { -1.0 })+synth_edge(t,dt)-synth_edge(half,dt);
    } else if v.mode == SYNTH_TRIANGLE {
        let triangle = 1.0-4.0*abs_f64(t-0.5);
        x = clamp_f64(triangle+4.0*dt*(synth_corner(t,dt)-synth_corner(half,dt)),-1.0,1.0);
    } else if v.mode == SYNTH_NOISE { x = audio_random(v.rng); }
    v.phase = if t+dt >= 1.0 { t+dt-1.0 } else { t+dt };
    let value = synth_filter_sample(v.filter,0,x)*gain;
    return (value*v.left) as! f32,(value*v.right) as! f32;
}

fn synth_apply(voices: Synth[>..]&, records: const f32[:], count: i64) -> i64 {
    var last_bus: i64 = 0;
    for &v in voices { v.seen = false; }
    for i in count {
        let p = records[i*SYNTH_VOICE_FLOATS..];
        let id = p[LANE_SYNTH_VOICE_ID] as i64;
        let bus = p[LANE_SYNTH_VOICE_BUS] as i64;
        if bus > last_bus { last_bus = bus; }
        if id == 0 { continue; }
        var found = false;
        for &v in voices {
            if v.id == id {
                if !v.seen { synth_params(v,p,false); }
                found = true; break;
            }
        }
        if found { continue; }
        // Leave room for release tails. At capacity steal the quietest
        // retiring voice so a burst of new ids always gets a slot.
        if voices.len == MAX_SYNTHS*2 {
            var quiet: i64 = -1;
            for &v,j in voices {
                if (!v.seen || v.env.stage >= ENV_RELEASE) &&
                   (quiet < 0 || v.env.level < voices[quiet].env.level) { quiet = j; }
            }
            if quiet < 0 { continue; }
            voices[quiet] = voices[voices.len-1];
            voices.resize(voices.len-1,Synth {});
        }
        voices.push(Synth {});
        synth_params(voices[voices.len-1],p,true);
    }
    for &v in voices {
        if !v.seen && v.env.stage < ENV_RELEASE {
            v.env.stage = ENV_RELEASE;
            v.env.from_level = v.env.level;
            v.env.release_at = 0.0;
        }
    }
    return last_bus;
}

fn synth_block(voices: Synth[>..]&, buses: MixBus[:]) {
    var kept: i64 = 0;
    for &v,index in voices {
        let b: MixBus& = buses[v.bus];
        for i in MIX_QUANTUM {
            let l,r = synth_sample(v);
            b.dry[2*i] += l;
            b.dry[2*i+1] += r;
            b.send[2*i] += l*v.wet;
            b.send[2*i+1] += r*v.wet;
        }
        if v.env.stage != ENV_DONE {
            if kept != index { voices[kept] = v; }
            kept += 1;
        }
    }
    if kept < voices.len { voices.resize(kept,Synth {}); }
}
