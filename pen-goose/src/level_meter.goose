// BS.1770 gated loudness and inter-sample peak. Filter and interpolation
// history cross decoder windows. Retain one energy value per 100 ms hop.
import std;
import math;
import math_ext;

struct KFilter {
    b0: f64 = 0.0, b1: f64 = 0.0, b2: f64 = 0.0,
    a1: f64 = 0.0, a2: f64 = 0.0,
    x1: f64 = 0.0, x2: f64 = 0.0, y1: f64 = 0.0, y2: f64 = 0.0,
}

fn k_stage(rate: f64, shelf: bool) -> KFilter {
    let freq = if shelf { 1681.974450955533 } else { 38.13547087602444 };
    let q = if shelf { 0.7071752369554196 } else { 0.5003270373238773 };
    let k = tan_pure(2.0*HALF_PI*freq/rate);
    let z = 1.0+k/q+k*k;
    var f = KFilter { b0: 1.0, b1: -2.0, b2: 1.0, a1: 2.0*(k*k-1.0)/z, a2: (1.0-k/q+k*k)/z };
    if shelf {
        let vh = pow_pure(10.0,3.999843853973347/20.0);
        let vb = pow_pure(vh,0.4996667741545416);
        f.b0 = (vh+vb*k/q+k*k)/z;
        f.b1 = 2.0*(k*k-vh)/z;
        f.b2 = (vh-vb*k/q+k*k)/z;
    }
    return f;
}

fn k_sample(f: KFilter&, x: f64) -> f64 {
    let y = f.b0*x+f.b1*f.x1+f.b2*f.x2-f.a1*f.y1-f.a2*f.y2;
    f.x2 = f.x1; f.x1 = x; f.y2 = f.y1; f.y1 = y;
    return y;
}

struct MeterChannel {
    shelf: KFilter = KFilter {}, high: KFilter = KFilter {},
    history: f64[16] = [0.0;16],
}

root struct LevelMeter {
    filters: MeterChannel[2] = [MeterChannel {};2],
    taps: f64[48] = [0.0;48],
    phases: i64 = 0,
    peak: f64 = 0.0,
    at: i64 = 0, span: i64 = 0, step: i64 = 0,
    blocks: f64[>..] = [],
}

fn meter_init(m: LevelMeter&, rate: i64, frames: i64) {
    for &side in m.filters {
        side.shelf = k_stage(rate as f64,true);
        side.high = k_stage(rate as f64,false);
    }
    m.span = min(frames,max(1,(4*rate+5)/10));
    m.step = max(1,(rate+5)/10);
    m.blocks.resize(1+(frames-m.span)/m.step,0.0);
    let factor = if rate < 96000 { 4 } else if rate < 192000 { 2 } else { 1 };
    m.phases = factor-1;
    for phase in m.phases {
        let fraction = ((phase+1) as f64)/(factor as f64);
        var sum = 0.0;
        for i in 16 {
            let x = (i as f64)-7.0-fraction;
            let a = 2.0*HALF_PI*x;
            let w = 4.0*HALF_PI*(x+8.0)/16.0;
            let tap = sin_pure(a)/a*(0.42-0.5*cos_pure(w)+0.08*cos_pure(2.0*w));
            m.taps[16*phase+i] = tap;
            sum += tap;
        }
        for i in 16 { m.taps[16*phase+i] /= sum; }
    }
}

fn peak_sample(m: LevelMeter&, ch: i64, sample: f64) {
    m.peak = max_f64(m.peak,abs_f64(sample));
    let side: MeterChannel& = m.filters[ch];
    side.history[m.at&15] = sample;
    if m.at < 8 { return; }
    // With eight samples of lookahead this point is at frame at-8.
    for phase in m.phases {
        var y = 0.0;
        for i in 16 { y += side.history[(m.at+1+i)&15]*m.taps[16*phase+i]; }
        m.peak = max_f64(m.peak,abs_f64(y));
    }
}

fn meter_samples(m: LevelMeter&, data: const f32[:], stride: i64, channels: i64) -> bool {
    for i in data.len/stride {
        var energy = 0.0;
        for c in channels {
            let x = data[i*stride+c] as f64;
            if !is_finite_f64(x) { return false; }
            peak_sample(m,c,x);
            let f: MeterChannel& = m.filters[c];
            let y = k_sample(f.high,k_sample(f.shelf,x));
            energy += y*y;
        }
        var b = min(m.at/m.step,m.blocks.len-1);
        while b >= 0 && b*m.step+m.span > m.at {
            m.blocks[b] += energy;
            b -= 1;
        }
        m.at += 1;
    }
    return true;
}

fn lufs(power: f64) -> f64 { return -0.691+10.0*log_pure(power)/log_pure(10.0); }

fn meter_result(m: LevelMeter&, channels: i64) -> f64, f64, bool {
    for _ in 8 {
        for c in channels { peak_sample(m,c,0.0); }
        m.at += 1;
    }
    let peak = if m.peak == 0.0 { -1.0e300 } else { 20.0*log_pure(m.peak)/log_pure(10.0) };
    var gate = -70.0;
    var level = 0.0;
    for _ in 2 {
        var sum = 0.0;
        var count: i64 = 0;
        for total in m.blocks {
            let energy = total/(m.span as f64);
            if energy > 0.0 && lufs(energy) > gate { sum += energy; count += 1; }
        }
        if count == 0 { return 0.0,peak,false; }
        level = lufs(sum/(count as f64));
        gate = max_f64(-70.0,level-10.0);
    }
    return level,peak,true;
}
