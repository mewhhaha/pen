// Partitioned, zero-latency stereo convolution. Each transform packs the
// left and right channels into the real and imaginary parts. The head runs
// every audio quantum. The longer partitions are due one tail block later.
import std;
import math;
import math_ext;
import audio_dsp;

const TAIL_BLOCK: i64 = 2048;

struct Complex {
    re: f64 = 0.0, im: f64 = 0.0,
}

struct Partition {
    width: i64 = 0, count: i64 = 0, cursor: i64 = 0,
    twiddle: i64 = 0, scratch: i64 = 0, history: i64 = 0,
    response: i64 = 0, overlap: i64 = 0, sums: i64 = 0,
}

struct Convolver {
    head: Partition = Partition {},
    tail: Partition = Partition {},
    tail_at: i64 = 0, tail_io: i64 = 0,
    length: i64 = 0, remaining: i64 = 0,
}

fn audio_fft(arena: Complex[:], plan: const Partition&, inverse: bool) {
    let n = plan.width*2;
    let x = arena[plan.scratch..plan.scratch+n];
    var reversed: i64 = 0;
    for i in 1..n {
        var bit = plan.width;
        while (reversed & bit) != 0 { reversed ^= bit; bit >>= 1; }
        reversed ^= bit;
        if reversed > i {
            let swap = x[i];
            x[i] = x[reversed];
            x[reversed] = swap;
        }
    }
    var half: i64 = 1;
    while half < n {
        let stride = plan.width/half;
        var start: i64 = 0;
        while start < n {
            for j in half {
                let w = arena[plan.twiddle+j*stride];
                let wi = if inverse { -w.im } else { w.im };
                let a = x[start+j];
                let b = x[start+j+half];
                let r = b.re*w.re-b.im*wi;
                let t = b.re*wi+b.im*w.re;
                x[start+j] = Complex { a.re+r,a.im+t };
                x[start+j+half] = Complex { a.re-r,a.im-t };
            }
            start += 2*half;
        }
        half *= 2;
    }
}

// Split a packed stereo spectrum into two Hermitian spectra. Only the
// nonnegative frequencies (including Nyquist) participate in the products.
fn stereo_spectrum(arena: Complex[:], p: const Partition&, to: i64) {
    audio_fft(arena,p,false);
    let n = 2*p.width;
    for k in p.width+1 {
        let a = arena[p.scratch+k];
        let b = arena[p.scratch+((n-k)&(n-1))];
        arena[to+2*k] = Complex { 0.5*(a.re+b.re),0.5*(a.im-b.im) };
        arena[to+2*k+1] = Complex { 0.5*(a.im+b.im),0.5*(b.re-a.re) };
    }
}

fn make_partition(width: i64, impulse: const Complex[:], data: Complex[>..]&) -> Partition {
    let n = width*2;
    let count = (impulse.len+width-1)/width;
    var plan = Partition { width: width, count: count, twiddle: data.len };
    for i in width {
        let angle = -TAU*i/n;
        data.push(Complex { cos_pure(angle),sin_pure(angle) });
    }
    // One array per convolver keeps the complete delay line alive across
    // callbacks. Each region has an offset stable across array growth.
    plan.scratch = data.len;
    plan.overlap = plan.scratch+n;
    plan.sums = plan.overlap+width;
    plan.response = plan.sums+n+2;
    plan.history = plan.response+count*(n+2);
    data.resize(plan.history+count*(n+2),Complex {});
    for part in count {
        for j in n {
            let i = part*width+j;
            data[plan.scratch+j] = if j < width && i < impulse.len { impulse[i] } else { Complex {} };
        }
        stereo_spectrum(data,plan,plan.response+part*(n+2));
    }
    return plan;
}

fn convolver_init(c: Convolver&, impulse: const Complex[:], data: Complex[>..]&) {
    data.clear();
    c.length = impulse.len;
    c.tail_at = 0;
    let split = if impulse.len < TAIL_BLOCK { impulse.len } else { TAIL_BLOCK };
    c.head = make_partition(MIX_QUANTUM,impulse[..split],data);
    c.tail = make_partition(TAIL_BLOCK,impulse[split..],data);
    c.tail_io = data.len;
    data.resize(data.len+TAIL_BLOCK,Complex {});
}

fn convolve_block(plan: Partition&, data: Complex[:]) {
    let n = plan.width*2;
    let x = plan.scratch;
    for j in plan.width { data[x+plan.width+j] = Complex {}; }
    stereo_spectrum(data,plan,plan.history+plan.cursor*(n+2));
    let out = plan.sums;
    for j in n+2 { data[out+j] = Complex {}; }
    var offset = plan.cursor;
    for i in plan.count {
        let h = plan.response+i*(n+2);
        let b = plan.history+offset*(n+2);
        for j in n+2 {
            let a = data[h+j];
            let v = data[b+j];
            data[out+j].re += a.re*v.re-a.im*v.im;
            data[out+j].im += a.re*v.im+a.im*v.re;
        }
        offset = if offset == 0 { plan.count-1 } else { offset-1 };
    }
    plan.cursor = (plan.cursor+1)%plan.count;
    for k in plan.width+1 {
        let l = data[out+2*k];
        let r = data[out+2*k+1];
        data[x+k] = Complex { l.re-r.im,l.im+r.re };
        if k != 0 && k != plan.width {
            data[x+n-k] = Complex { l.re+r.im,r.re-l.im };
        }
    }
    audio_fft(data,plan,true);
    let norm = 1.0/n;
    for j in plan.width {
        let a = data[x+j];
        let b = data[x+plan.width+j];
        let extra = data[plan.overlap+j];
        data[x+j] = Complex { a.re*norm+extra.re,a.im*norm+extra.im };
        data[plan.overlap+j] = Complex { b.re*norm,b.im*norm };
    }
}

fn convolve_quantum(c: Convolver&, data: Complex[:], input: const f32[:], result: f32[:]) {
    if c.remaining <= 0 {
        for i in MIX_STEREO { result[i] = 0.0; }
        return;
    }
    c.remaining -= MIX_QUANTUM;
    for i in MIX_QUANTUM {
        data[c.head.scratch+i] = if input.len == 0 { Complex {} } else { Complex { input[i*2],input[i*2+1] } };
    }
    convolve_block(c.head,data);
    for i in MIX_QUANTUM {
        let a = data[c.head.scratch+i];
        let b = data[c.tail_io+c.tail_at+i];
        result[2*i] = (a.re+b.re) as! f32;
        result[2*i+1] = (a.im+b.im) as! f32;
        data[c.tail.scratch+c.tail_at+i] = if input.len == 0 { Complex {} } else { Complex { input[i*2],input[i*2+1] } };
    }
    c.tail_at += MIX_QUANTUM;
    if c.tail_at == TAIL_BLOCK {
        c.tail_at = 0;
        if c.tail.count > 0 {
            convolve_block(c.tail,data);
            for j in TAIL_BLOCK { data[c.tail_io+j] = data[c.tail.scratch+j]; }
        }
    }
}
