// BC7 and ASTC use the same search for two endpoints and the nearest
// palette indices. The endpoint precision and interpolation differ.
import std;
import math;
import math_ext;
import texture_mips;

struct TexelBlock {
    data: i64[64] = [0;64], count: i64 = 16,
}

struct TextureBits {
    bytes: u8[16] = [0;16], used: i64 = 0,
}

fn block_put(b: TextureBits&, v: i64, n: i64) {
    for k in n {
        b.bytes[b.used/8] |= (((v>>k)&1)<<(b.used%8)) as u8;
        b.used += 1;
    }
}

struct BlockLayout {
    start: i64 = 0, end: i64 = 4,
    bits: i64 = 0, pbits: i64 = 0, index_bits: i64 = 3,
}

struct BlockFit {
    codes: i64[8] = [0;8], pbits: i64[2] = [0;2],
    indices: i64[16] = [0;16], error: i64 = 0x7fffffff,
}

struct BlockLine { values: f32[8] = [0.0;8] }

fn axis_product(matrix: const f32[:], unit: const f32[:], out: f32[:]) {
    for c in 4 {
        let i = c*4;
        out[c] = matrix[i]*unit[0]+matrix[i+1]*unit[1]+matrix[i+2]*unit[2]+matrix[i+3]*unit[3];
    }
}

fn axis_dot(a: const f32[:], b: const f32[:]) -> f32 {
    return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]+a[3]*b[3];
}

fn principal_axis(matrix: const f32[:], steps: i64, unit: f32[:]) -> f32 {
    var start: i64 = 0;
    for i in 4 { if matrix[5*i] > matrix[5*start] { start = i; } }
    var axis: f32[4] = [0.0;4];
    for c in 4 { axis[c] = matrix[4*start+c]; }
    for i in steps+1 {
        let length = sqrt(axis_dot(axis,axis));
        if length <= 0.00000011920928955078125 {
            if i == 0 { unit[start] = 1.0; return 0.0; }
            break;
        }
        for c in 4 { unit[c] = axis[c]/length; }
        axis_product(matrix,unit,axis);
    }
    return axis_dot(unit,axis);
}

fn fit_line(t: const TexelBlock&, l: BlockLayout) -> BlockLine {
    var mean: f32[4] = [0.0;4];
    var scatter: f32[16] = [0.0;16];
    for i in t.count {
        for c in l.start..l.end { mean[c] += t.data[i*4+c] as f32; }
    }
    for &v in mean { v /= t.count as f32; }
    for i in t.count {
        for c in l.start..l.end {
            let a = (t.data[4*i+c] as f32)-mean[c];
            for d in l.start..l.end { scatter[c*4+d] += a*((t.data[4*i+d] as f32)-mean[d]); }
        }
    }
    var axis: f32[4] = [0.0;4];
    let _ = principal_axis(scatter,8,axis);
    var low: f32 = 1.0e20;
    var high: f32 = -1.0e20;
    for i in t.count {
        var along: f32 = 0.0;
        for c in l.start..l.end { along += ((t.data[i*4+c] as f32)-mean[c])*axis[c]; }
        if along < low { low = along; }
        if along > high { high = along; }
    }
    var ends = BlockLine {};
    for c in l.start..l.end {
        ends.values[c] = clamp_f32(mean[c]+low*axis[c],0.0,255.0);
        ends.values[c+4] = clamp_f32(mean[c]+high*axis[c],0.0,255.0);
    }
    return ends;
}

fn block_weight(l: BlockLayout, index: i64) -> i64 {
    if l.index_bits == 2 {
        let w: i64[4] = [0,21,43,64];
        return w[index];
    }
    if l.index_bits == 3 {
        let w: i64[8] = [0,9,18,27,37,46,55,64];
        return w[index];
    }
    if l.bits == 0 {
        let v = (index<<2)|(index>>2);
        return if v > 32 { v+1 } else { v };
    }
    let w: i64[16] = [0,4,9,13,17,21,26,30,34,38,43,47,51,55,60,64];
    return w[index];
}

fn refit_line(t: const TexelBlock&, l: BlockLayout, fit: const BlockFit&, ends: BlockLine&) -> bool {
    var a: f32 = 0.0;
    var b: f32 = 0.0;
    var d: f32 = 0.0;
    var x: f32[4] = [0.0;4];
    var y: f32[4] = [0.0;4];
    for i in t.count {
        let v = (block_weight(l,fit.indices[i]) as f32)/64.0;
        let u = (1.0 as f32)-v;
        a += u*u; b += u*v; d += v*v;
        for c in l.start..l.end {
            x[c] += u*(t.data[4*i+c] as f32);
            y[c] += v*(t.data[4*i+c] as f32);
        }
    }
    let det = a*d-b*b;
    if det <= 0.001*(if a > d { a } else { d }) { return false; }
    for c in l.start..l.end {
        ends.values[c] = clamp_f32((d*x[c]-b*y[c])/det,0.0,255.0);
        ends.values[4+c] = clamp_f32((a*y[c]-b*x[c])/det,0.0,255.0);
    }
    return true;
}

fn astc_value(code: i64) -> i64 {
    let a = if (code&1) != 0 { 511 } else { 0 };
    let v = (code&63)>>1;
    return (a&128)|(((((code>>6)*5)+((v<<4)|(v>>4)))^a)>>2);
}

fn block_quantize(l: BlockLayout, nearest: const i64[:], x: f32, extra: i64) -> i64, i64 {
    if l.bits == 0 {
        let code = nearest[mip_byte(x)];
        return code,astc_value(code);
    }
    let top = (1<<l.bits)-1;
    var scaled = x*(top as f32)/255.0;
    var bits = l.bits;
    if l.pbits != 0 {
        scaled = (x*((2*top+1) as f32)/255.0-(extra as f32))/2.0;
        bits += 1;
    }
    let guess = min(mip_byte(scaled) as i64,top);
    var best: i64 = 0;
    var value: i64 = 0;
    var error: f32 = 256.0;
    for code in max(0,guess-1)..min(guess+2,top+1) {
        let v = if l.pbits == 0 { code } else { 2*code+extra };
        let expanded = (v<<(8-bits))|(v>>(2*bits-8));
        let distance = abs((expanded as f32)-x);
        if distance < error { best = code; value = expanded; error = distance; }
    }
    return best,value;
}

fn palette_fit(t: const TexelBlock&, l: BlockLayout, ends: const BlockLine&, nearest: const i64[:]) -> BlockFit {
    let top = (1<<l.index_bits)-1;
    var best = BlockFit {};
    for choice in 1<<l.pbits {
        var fit = BlockFit { error: 0 };
        fit.pbits[0] = if l.pbits == 1 { choice } else { choice>>1 };
        fit.pbits[1] = choice&1;
        var colors: i64[8] = [0;8];
        var palette: i64[64] = [0;64];
        var direction: i64[4] = [0;4];
        var length: i64 = 0;
        for c in l.start..l.end {
            for j in 2 {
                let k = 4*j+c;
                let code,decoded = block_quantize(l,nearest,ends.values[k],fit.pbits[j]);
                colors[k] = decoded;
                fit.codes[k] = code;
            }
            for k in top+1 {
                let weight = block_weight(l,k);
                let v = colors[c]*(64-weight)+colors[4+c]*weight;
                palette[k*4+c] = if l.bits == 0 { ((((v*257+32)>>6)*255)+32768)>>16 } else { (v+32)>>6 };
            }
            direction[c] = palette[4*top+c]-palette[c];
            length += direction[c]*direction[c];
        }
        for i in t.count {
            var along: i64 = 0;
            for c in l.start..l.end { along += (t.data[4*i+c]-palette[c])*direction[c]; }
            let guess = if length == 0 { 0 } else { min(top,max(0,(2*along*top+length)/(2*length))) };
            var least: i64 = 0x7fffffff;
            for j in 3 {
                let k = if j == 0 { guess } else if j == 1 { guess-1 } else { guess+1 };
                if k < 0 || k > top { continue; }
                var distance: i64 = 0;
                for c in l.start..l.end {
                    let delta = t.data[4*i+c]-palette[4*k+c];
                    distance += delta*delta;
                }
                if distance < least { least = distance; fit.indices[i] = k; }
            }
            fit.error += least;
        }
        if fit.error < best.error { best = fit; }
    }
    return best;
}

fn fit_texels(t: const TexelBlock&, l: BlockLayout, nearest: const i64[:]) -> BlockFit {
    var ends = fit_line(t,l);
    var best = palette_fit(t,l,ends,nearest);
    for _ in 2 {
        if best.error == 0 || !refit_line(t,l,best,ends) { break; }
        let next = palette_fit(t,l,ends,nearest);
        if next.error >= best.error { break; }
        best = next;
    }
    return best;
}

fn flip_fit(fit: BlockFit&, bits: i64) {
    for c in 4 {
        let tmp = fit.codes[c];
        fit.codes[c] = fit.codes[4+c];
        fit.codes[4+c] = tmp;
    }
    let p = fit.pbits[0];
    fit.pbits[0] = fit.pbits[1];
    fit.pbits[1] = p;
    for &idx in fit.indices { idx = (1<<bits)-1-idx; }
}
