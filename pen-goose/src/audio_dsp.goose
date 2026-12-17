// Sample-accurate bus processing shared by the desktop and browser players.
// Device buffers need not divide evenly into the 128-frame render quantum.
import std;
import math;
import math_ext;
import packets;

const MIX_RATE: f64 = 48000.0;
const MIX_QUANTUM: i64 = 128;
const MIX_STEREO: i64 = MIX_QUANTUM*2;

struct Glide {
    value: f64 = 0.0, target: f64 = 0.0,
}

fn glide_to(g: Glide&, goal: f64, start: bool) {
    if start { g.value = goal; }
    g.target = goal;
}

fn glide_step(g: Glide&, step: f64) -> f32 {
    let v = g.value;
    if v != g.target {
        let n = v+(g.target-v)*step;
        let tolerance = if g.target == 0.0 { 1e-20 } else { 1.5e-6*abs_f64(g.target) };
        g.value = if abs_f64(n-g.target) < tolerance { g.target } else { n };
    }
    return v as! f32;
}

struct FilterState {
    x1: f64 = 0.0, x2: f64 = 0.0, y1: f64 = 0.0, y2: f64 = 0.0,
}

struct Biquad {
    b0: f64 = 1.0, b1: f64 = 0.0, b2: f64 = 0.0, a1: f64 = 0.0, a2: f64 = 0.0,
    active: bool = false,
    parameter: f64 = 0.0,
}

fn biquad(b: Biquad&, b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64) {
    b.b0 = b0/a0;
    b.b1 = b1/a0;
    b.b2 = b2/a0;
    b.a1 = a1/a0;
    b.a2 = a2/a0;
}

fn biquad_run(b: const Biquad&, s: FilterState&, x: f64) -> f32 {
    var y = x;
    if b.active {
        y = b.b0*x+b.b1*s.x1+b.b2*s.x2-b.a1*s.y1-b.a2*s.y2;
        if abs_f64(y) < 1e-30 { y = 0.0; }
    }
    s.x2 = s.x1; s.x1 = x;
    s.y2 = s.y1; s.y1 = y;
    return y as! f32;
}

// Voice input has two channels. Bus lowpasses also filter both sends.
struct Lowpass {
    cutoff: Glide = Glide {},
    filter: Biquad = Biquad { parameter: -1.0 },
    channels: FilterState[4] = [FilterState {}; 4],
}

fn lowpass_step(f: Lowpass&, step: f64) {
    let hz = glide_step(f.cutoff,step) as f64;
    if hz == f.filter.parameter { return; }
    f.filter.parameter = hz;
    f.filter.active = hz < AUDIO_OPEN;
    if !f.filter.active { return; }
    let theta = TAU*hz/MIX_RATE;
    let alpha = sin_pure(theta)*0.7071067811865476;
    let c = if hz <= 0.0 { 1.0 } else { cos_pure(theta) };
    let beta = (1.0-c)*0.5;
    if hz <= 0.0 { biquad(f.filter,0.0,0.0,0.0,1.0,0.0,0.0); }
    else { biquad(f.filter,beta,2.0*beta,beta,1.0+alpha,-2.0*c,1.0-alpha); }
}

fn filtered(f: Lowpass&, ch: i64, x: f32) -> f32 {
    return biquad_run(f.filter,f.channels[ch],x);
}

struct EqBand {
    filter: Biquad = Biquad {},
    channels: FilterState[2] = [FilterState {}; 2],
}

// A low shelf, a Q=1 peaking filter and a high shelf, in series.
fn set_band(b: Biquad&, index: i64, db: f64) {
    let gain = clamp_f64(db,-24.0,24.0);
    if b.parameter == gain { return; }
    b.parameter = gain;
    b.active = abs_f64(gain) >= 1e-4;
    if !b.active { return; }
    let hz = if index == 0 { 200.0 } else if index == 1 { 1000.0 } else { 4000.0 };
    let theta = TAU*hz/MIX_RATE;
    let c = cos_pure(theta);
    let s = sin_pure(theta);
    let a = pow_pure(10.0,gain/40.0);
    if index == 1 {
        let alpha = s*0.5;
        biquad(b,1.0+alpha*a,-2.0*c,1.0-alpha*a,1.0+alpha/a,-2.0*c,1.0-alpha/a);
    } else {
        let sign = if index == 0 { -1.0 } else { 1.0 };
        let t = s*sqrt(2.0*a);
        let b0 = a+1.0+sign*(a-1.0)*c;
        let a0 = a+1.0-sign*(a-1.0)*c;
        biquad(b,a*(b0+t),-2.0*a*(sign*(a-1.0)+(a+1.0)*c),a*(b0-t),
               a0+t,2.0*(sign*(a-1.0)-(a+1.0)*c),a0-t);
    }
}

struct MixBus {
    gain: Glide = Glide { 1.0,1.0 },
    reverb: Glide = Glide {},
    lowpass: Lowpass = Lowpass { cutoff: Glide { 24000.0,24000.0 } },
    eq: EqBand[3] = [EqBand {}; 3],
    eq_on: bool = false,
    threshold: f64 = 0.0, exponent: f64 = 0.0,
    duck: i64 = 0, amount: f64 = 0.0,
    envelope: f64 = 0.0, reduction: f64 = 1.0,
    rms: f64 = 0.0,
    dry: f32[MIX_STEREO] = [0.0; MIX_STEREO],
    send: f32[MIX_STEREO] = [0.0; MIX_STEREO],
}

fn bus_settings(b: MixBus&, p: const f32[:], master: bool, start: bool) {
    let plain = p.len == 0;
    let gain: f64 = if plain { 1.0 } else { p[LANE_BUS_GAIN] as f64 };
    let hz: f64 = if plain { 24000.0 } else { clamp_f64(p[LANE_BUS_LOWPASS],0.0,24000.0) };
    let wet: f64 = if !plain { p[LANE_BUS_REVERB] as f64 } else if master { 1.0 } else { 0.0 };
    glide_to(b.gain,gain,start);
    glide_to(b.lowpass.cutoff,hz,start);
    glide_to(b.reverb,wet,start);
    let ratio = if plain { 1.0 } else { max_f64(1.0,p[LANE_BUS_COMP_RATIO]) };
    b.threshold = if plain { 0.0 } else { clamp_f64(p[LANE_BUS_COMP_THRESHOLD],0.0,4.0) };
    b.exponent = if b.threshold > 0.0 { 1.0/ratio-1.0 } else { 0.0 };
    b.duck = if plain { 0 } else { p[LANE_BUS_DUCK_BUS] as i64 };
    b.amount = if plain { 0.0 } else { clamp_f64(p[LANE_BUS_DUCK_AMOUNT],0.0,1.0) };
    b.eq_on = false;
    for i in 3 {
        set_band(b.eq[i].filter,i,if plain { 0.0 } else { p[LANE_BUS_EQ_LOW_DB+i] as f64 });
        if b.eq[i].filter.active { b.eq_on = true; }
    }
}

fn bus_eq(b: MixBus&, channel: i64, input: f32) -> f32 {
    var x = input;
    if b.eq_on {
        for &band in b.eq {
            if band.filter.active { x = biquad_run(band.filter,band.channels[channel],x); }
        }
    }
    return x;
}

fn bus_dynamics(b: MixBus&, peak: f64, sidechain: f64, attack: f64, release: f64) -> f32 {
    if b.exponent == 0.0 && b.amount == 0.0 { b.reduction = 1.0; return 1.0; }
    b.envelope += (peak-b.envelope)*(if peak > b.envelope { attack } else { release });
    var target = 1.0-b.amount*clamp_f64(sidechain*2.0,0.0,1.0);
    if b.exponent != 0.0 && b.envelope > b.threshold {
        target *= pow_pure(b.envelope/b.threshold,b.exponent);
    }
    b.reduction += (target-b.reduction)*(if target < b.reduction { attack } else { release });
    return b.reduction as! f32;
}

// For each submix the send pickoff precedes EQ and compression. The
// master's reverb control is a return level, before its own filter and EQ.
fn process_bus(b: MixBus&, master: bool, step: f64, sidechain: f64) {
    let attack = 1.0-exp_pure(-1.0/(0.010*MIX_RATE));
    let release = 1.0-exp_pure(-1.0/(0.120*MIX_RATE));
    var energy = 0.0;
    for i in MIX_QUANTUM {
        let j = 2*i;
        lowpass_step(b.lowpass,step);
        let gain = glide_step(b.gain,step);
        let wet = glide_step(b.reverb,step);
        if master {
            b.dry[j] += b.send[j]*wet;
            b.dry[j+1] += b.send[j+1]*wet;
        }
        let low_l = filtered(b.lowpass,0,b.dry[j]);
        let low_r = filtered(b.lowpass,1,b.dry[j+1]);
        let l = bus_eq(b,0,low_l);
        let r = bus_eq(b,1,low_r);
        let peak = max_f64(abs_f64(l),abs_f64(r))*abs_f64(gain);
        let k = bus_dynamics(b,peak,sidechain,attack,release);
        let left = l*gain*k;
        let right = r*gain*k;
        energy += (left as f64)*left+(right as f64)*right;
        b.dry[j] = left;
        b.dry[j+1] = right;
        if !master {
            b.send[j] = filtered(b.lowpass,2,b.send[j])*gain+left*wet;
            b.send[j+1] = filtered(b.lowpass,3,b.send[j+1])*gain+right*wet;
        }
    }
    b.rms = sqrt(energy/MIX_STEREO);
}

fn audio_random(state: u32&) -> f64 {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return (state as f64)*(2.0/4294967296.0)-1.0;
}
