// ETC2 RGBA8 stores a separate EAC alpha word followed by the best of
// planar, differential, individual and two-color (T or H) RGB encodings.
import std;
import binary;
import block_fit;

const EAC_OFFSETS: i64[64] = [
    2,5,8,14, 2,6,9,12, 1,4,7,12, 1,3,5,12,
    2,5,7,11, 2,6,8,10, 3,6,7,10, 2,4,7,10,
    1,5,7,9, 1,4,7,9, 1,3,7,9, 1,4,6,9,
    2,3,6,9, 0,1,2,9, 3,5,7,8, 2,4,6,8,
];
const ETC_INTENSITY: i64[16] = [2,8,5,17,9,29,13,42,18,60,24,80,33,106,47,183];
const ETC_DISTANCES: i64[8] = [3,6,11,16,23,32,41,64];

fn etc_byte(v: i64) -> i64 { return max(0,min(255,v)); }
fn etc_order(i: i64) -> i64 { return 4*(i%4)+i/4; }

fn eac_alpha(t: const TexelBlock&) -> u64 {
    var low: i64 = 255;
    var high: i64 = 0;
    for i in 16 {
        low = min(low,t.data[4*i+3]);
        high = max(high,t.data[4*i+3]);
    }
    if low == high { return ((low as u64)<<56)|0x001d924924924924; }
    var best: i64 = 0x7fffffff;
    var word: u64 = 0;
    for table in 16 {
        let span = (high-low)/(2*EAC_OFFSETS[4*table+3]+1);
        for j in 2 {
            let scale = min(15,max(1,span+j));
            for k in 2 {
                let base = etc_byte((low+high+scale)/2+k);
                var bits = ((base as u64)<<56)|((scale as u64)<<52)|((table as u64)<<48);
                var sum: i64 = 0;
                var codes: i64[8] = [0;8];
                for c in 4 {
                    let shift = EAC_OFFSETS[4*table+c];
                    codes[c] = etc_byte(base-scale*(shift+1));
                    codes[c+4] = etc_byte(base+scale*shift);
                }
                for i in 16 {
                    var least: i64 = 65536;
                    var idx: i64 = 0;
                    for v,n in codes {
                        let d = v-t.data[i*4+3];
                        if d*d < least { least = d*d; idx = n; }
                    }
                    bits |= (idx as u64)<<(45-3*etc_order(i));
                    sum += least;
                    if sum >= best { break; }
                }
                if sum < best { best = sum; word = bits; }
            }
        }
    }
    return word;
}

struct EtcColor {
    rgb: i64[3] = [0;3],
}

struct EtcFit {
    a: EtcColor = EtcColor {}, b: EtcColor = EtcColor {},
    table: i64 = 0, indices: i64[16] = [0;16], error: i64 = 0x7fffffff,
}

struct EtcResult {
    word: u64 = 0, error: i64 = 0x7fffffff,
}

fn etc_selector(i: i64, v: i64) -> u64 {
    let at = etc_order(i);
    return (((v&1) as u64)<<at)|(((v>>1) as u64)<<(16+at));
}

fn etc_expand(v: i64, bits: i64) -> i64 { return (v<<(8-bits))|(v>>(2*bits-8)); }

fn etc_quantize(v: f32, bits: i64) -> i64 {
    let empty: i64[1] = [0];
    let code,_ = block_quantize(BlockLayout { bits: bits },empty,v,0);
    return code;
}

fn etc_shades(t: const TexelBlock&, shades: const i64[:], fit: EtcFit&) {
    fit.error = 0;
    for i in t.count {
        var least: i64 = 0x7fffffff;
        for j in 4 {
            var value: i64 = 0;
            for c in 3 {
                let d = t.data[4*i+c]-shades[4*c+j];
                value += d*d;
            }
            if value < least { least = value; fit.indices[i] = j; }
        }
        fit.error += least;
    }
}

fn etc_shift(table: i64, selector: i64) -> i64 {
    let v = ETC_INTENSITY[2*table+selector%2];
    return if selector < 2 { v } else { -v };
}

// Test all eight intensity tables, keeping the two best when recentering.
fn etc_tables(t: const TexelBlock&, base: EtcColor, bits: i64, best: EtcFit&, second: EtcFit&) {
    for table in 8 {
        var shades: i64[12] = [0;12];
        for c in 3 {
            let v = etc_expand(base.rgb[c],bits);
            for j in 4 { shades[4*c+j] = etc_byte(v+etc_shift(table,j)); }
        }
        var fit = EtcFit { a: base, table: table };
        etc_shades(t,shades,fit);
        if fit.error < best.error { second = best; best = fit; }
        else if fit.error < second.error { second = fit; }
    }
}

fn etc_half(t: const TexelBlock&, bits: i64) -> EtcFit {
    var mean: f32[3] = [0.0;3];
    for i in 8 { for c in 3 { mean[c] += (t.data[4*i+c] as f32)/8.0; } }
    var start = EtcColor {};
    for c in 3 { start.rgb[c] = etc_quantize(mean[c],bits); }
    var best = EtcFit {};
    var second = EtcFit {};
    etc_tables(t,start,bits,best,second);
    let initial: EtcFit[2] = [best,second];
    for fit in initial {
        var shift: f32 = 0.0;
        for i in 8 { shift += (etc_shift(fit.table,fit.indices[i]) as f32)/8.0; }
        var base = EtcColor {};
        for c in 3 { base.rgb[c] = etc_quantize(mean[c]-shift,bits); }
        if base.rgb[..] != start.rgb[..] { etc_tables(t,base,bits,best,second); }
    }
    let center = best.a;
    for j in 2 {
        var base = center;
        var valid = true;
        for &v in base.rgb {
            v += 2*j-1;
            if v < 0 || v >= (1<<bits) { valid = false; }
        }
        if valid { etc_tables(t,base,bits,best,second); }
    }
    return best;
}

fn etc_pixel(flip: i64, half: i64, i: i64) -> i64 {
    return if flip == 1 { i+8*half } else { 4*(i/2)+i%2+half*2 };
}

fn etc_pair(best: EtcResult&, a: const EtcFit&, b: const EtcFit&, flip: i64, differential: bool) {
    if a.error+b.error >= best.error { return; }
    best.error = a.error+b.error;
    var word = ((a.table as u64)<<37)|((b.table as u64)<<34)|((differential as u64)<<33)|((flip as u64)<<32);
    for c in 3 {
        let x = a.a.rgb[c]; let y = b.a.rgb[c];
        let value = if differential { (x<<3)|((y-x)&7) } else { (x<<4)|y };
        word |= (value as u64)<<(56-8*c);
    }
    for i in 8 {
        word |= etc_selector(etc_pixel(flip,0,i),a.indices[i]);
        word |= etc_selector(etc_pixel(flip,1,i),b.indices[i]);
    }
    best.word = word;
}

fn etc_halves(t: const TexelBlock&, flip: i64, best: EtcResult&) {
    var first = TexelBlock { count: 8 };
    var second = TexelBlock { count: 8 };
    for i in 8 {
        for c in 3 {
            first.data[4*i+c] = t.data[4*etc_pixel(flip,0,i)+c];
            second.data[4*i+c] = t.data[4*etc_pixel(flip,1,i)+c];
        }
    }
    let a = etc_half(first,5);
    let b = etc_half(second,5);
    var left = EtcColor {};
    var right = EtcColor {};
    for c in 3 {
        let x = a.a.rgb[c]; let y = b.a.rgb[c];
        left.rgb[c] = min(y+4,max(y-3,x));
        right.rgb[c] = min(x+3,max(x-4,y));
    }
    if right.rgb[..] == b.a.rgb[..] { etc_pair(best,a,b,flip,true); return; }
    var near_a = EtcFit {};
    var near_b = EtcFit {};
    var spare = EtcFit {};
    etc_tables(second,right,5,near_a,spare);
    etc_pair(best,a,near_a,flip,true);
    etc_tables(first,left,5,near_b,spare);
    etc_pair(best,near_b,b,flip,true);
    let x = etc_half(first,4);
    let y = etc_half(second,4);
    etc_pair(best,x,y,flip,false);
}

// The first overflowing differential channel selects T, H or planar.
fn etc_within(byte: i64) -> i64 {
    return if (byte>>3)+(byte&3)-(byte&4) < 0 { byte|128 } else { byte };
}

fn etc_outside(byte: i64) -> i64 {
    return if ((byte>>3)&3)+(byte&3) >= 4 { byte|224 } else { byte|4 };
}

fn plane_error(t: const TexelBlock&, c: i64, bits: i64, codes: const i64[:]) -> i64 {
    let start = etc_expand(codes[0],bits);
    let dx = etc_expand(codes[1],bits)-start;
    let dy = etc_expand(codes[2],bits)-start;
    var error: i64 = 0;
    for i in 16 {
        let d = etc_byte((4*start+dx*(i%4)+dy*(i/4)+2)>>2)-t.data[i*4+c];
        error += d*d;
    }
    return error;
}

fn etc_plane(t: const TexelBlock&) -> EtcResult {
    var v: i64[9] = [0;9];
    var error: i64 = 0;
    for c in 3 {
        let bits = if c == 1 { 7 } else { 6 };
        var mean: f32 = 0.0;
        var dx: f32 = 0.0;
        var dy: f32 = 0.0;
        for i in 16 {
            let x = t.data[4*i+c] as f32;
            mean += x/16.0;
            dx += (((i%4) as f32)-1.5)*x/20.0;
            dy += (((i/4) as f32)-1.5)*x/20.0;
        }
        let start = mean-(1.5 as f32)*(dx+dy);
        var codes: i64[3] = [etc_quantize(start,bits),etc_quantize(start+4.0*dx,bits),etc_quantize(start+4.0*dy,bits)];
        var least = plane_error(t,c,bits,codes);
        var changed = true;
        while changed {
            changed = false;
            for j in 3 {
                for k in 2 {
                    let next = codes[j]+2*k-1;
                    if next < 0 || next >= (1<<bits) { continue; }
                    var near = codes;
                    near[j] = next;
                    let score = plane_error(t,c,bits,near);
                    if score < least { codes = near; least = score; changed = true; }
                }
            }
        }
        error += least;
        for i in 3 { v[i*3+c] = codes[i]; }
    }
    let bytes: i64[8] = [
        etc_within((v[0]<<1)|(v[1]>>6)),etc_within(((v[1]&63)<<1)|(v[2]>>5)),
        etc_outside((((v[2]>>3)&3)<<3)|((v[2]>>1)&3)),((v[2]&1)<<7)|((v[3]>>1)<<2)|2|(v[3]&1),
        (v[4]<<1)|(v[5]>>5),((v[5]&31)<<3)|(v[6]>>3),((v[6]&7)<<5)|(v[7]>>2),((v[7]&3)<<6)|v[8],
    ];
    var word: u64 = 0;
    for b in bytes { word = (word<<8)|(b as u64); }
    return EtcResult { word,error };
}

fn etc_split(t: const TexelBlock&) -> i64 {
    var total: i64[3] = [0;3];
    var squares: f32 = 0.0;
    for i in 16 {
        for c in 3 {
            let v = t.data[i*4+c];
            total[c] += v;
            squares += (v*v) as f32;
        }
    }
    var scatter: f32[16] = [0.0;16];
    for i in 16 {
        for c in 3 {
            let x = (t.data[4*i+c] as f32)-(total[c] as f32)/16.0;
            for d in 3 { scatter[c*4+d] += x*((t.data[4*i+d] as f32)-(total[d] as f32)/16.0); }
        }
    }
    var axis: f32[4] = [0.0;4];
    let _ = principal_axis(scatter,8,axis);
    var order: i64[16] = [0;16];
    var along: f32[16] = [0.0;16];
    for i in 16 {
        for c in 3 { along[i] += axis[c]*((t.data[4*i+c] as f32)-(total[c] as f32)/16.0); }
        var j = i;
        while j > 0 && along[order[j-1]] > along[i] { order[j] = order[j-1]; j -= 1; }
        order[j] = i;
    }
    var sum: i64[3] = [0;3];
    var mask: i64 = 0;
    var best: i64 = 0;
    var least: f32 = 1.0e20;
    var partial: f32 = 0.0;
    for j in 15 {
        let i = order[j];
        mask |= 1<<i;
        var a: i64 = 0;
        var b: i64 = 0;
        for c in 3 {
            let x = t.data[4*i+c];
            partial += (x*x) as f32;
            sum[c] += x;
            a += sum[c]*sum[c];
            let rest = total[c]-sum[c];
            b += rest*rest;
        }
        let score = partial-(a as f32)/((j+1) as f32)+(squares-partial)-(b as f32)/((15-j) as f32);
        if score < least { least = score; best = mask; }
    }
    return best;
}

fn etc_color_key(v: EtcColor) -> i64 { return (v.rgb[0]<<8)|(v.rgb[1]<<4)|v.rgb[2]; }

fn etc_pair_offset(t_mode: bool, j: i64, d: i64) -> i64, i64 {
    if t_mode {
        if j == 0 { return 0,0; }
        return 1,(2-j)*d;
    }
    return j/2,if j%2 == 0 { d } else { -d };
}

fn etc_paint(t: const TexelBlock&, a: EtcColor, b: EtcColor, t_mode: bool) -> EtcFit {
    var best = EtcFit {};
    for d,table in ETC_DISTANCES {
        if !t_mode && table%2 == 0 && etc_color_key(a) == etc_color_key(b) { continue; }
        var shades: i64[12] = [0;12];
        for j in 4 {
            let which,delta = etc_pair_offset(t_mode,j,d);
            for c in 3 {
                let v = if which == 0 { a.rgb[c] } else { b.rgb[c] };
                shades[4*c+j] = etc_byte(17*v+delta);
            }
        }
        var candidate = EtcFit { a: a,b: b,table: table };
        etc_shades(t,shades,candidate);
        if candidate.error < best.error { best = candidate; }
    }
    return best;
}

fn etc_center(t: const TexelBlock&, fit: const EtcFit&, t_mode: bool) -> EtcFit {
    var sums: EtcColor[2] = [EtcColor {};2];
    var counts: i64[2] = [0;2];
    for idx,i in fit.indices {
        let which,delta = etc_pair_offset(t_mode,idx,ETC_DISTANCES[fit.table]);
        for c in 3 { sums[which].rgb[c] += t.data[i*4+c]-delta; }
        counts[which] += 1;
    }
    var bases: EtcColor[2] = [fit.a,fit.b];
    for n in 2 {
        if counts[n] == 0 { continue; }
        for c in 3 { bases[n].rgb[c] = etc_quantize((sums[n].rgb[c] as f32)/(counts[n] as f32),4); }
    }
    return etc_paint(t,bases[0],bases[1],t_mode);
}

fn etc_two_colors(t: const TexelBlock&, best: EtcResult&) {
    let mask = etc_split(t);
    var bases: EtcColor[2] = [EtcColor {};2];
    var counts: i64[2] = [0;2];
    for i in 16 {
        let side = 1-((mask>>i)&1);
        for c in 3 { bases[side].rgb[c] += t.data[4*i+c]; }
        counts[side] += 1;
    }
    for j in 2 {
        let inv = (1.0 as f32)/(max(1,counts[j]) as f32);
        for &v in bases[j].rgb { v = etc_quantize((v as f32)*inv,4); }
    }
    for attempt in 3 {
        let t_mode = attempt != 2;
        var fit = etc_paint(t,bases[attempt%2],bases[1-attempt%2],t_mode);
        for _ in 2 {
            let next = etc_center(t,fit,t_mode);
            if next.error >= fit.error { break; }
            fit = next;
        }
        if fit.error >= best.error { continue; }
        let d = fit.table;
        if !t_mode && ((d%2 == 1) != (etc_color_key(fit.a) >= etc_color_key(fit.b))) {
            let tmp = fit.a; fit.a = fit.b; fit.b = tmp;
            for &idx in fit.indices { idx ^= 2; }
        }
        let x = fit.a.rgb; let y = fit.b.rgb;
        var bytes: i64[4] = [0;4];
        if t_mode {
            bytes[0] = etc_outside(((x[0]>>2)<<3)|(x[0]&3));
            bytes[1] = (x[1]<<4)|x[2];
            bytes[2] = (y[0]<<4)|y[1];
            bytes[3] = (y[2]<<4)|((d>>1)<<2)|2|(d&1);
        } else {
            bytes[0] = etc_within((x[0]<<3)|(x[1]>>1));
            bytes[1] = etc_outside(((x[1]&1)<<4)|((x[2]>>3)<<3)|((x[2]>>1)&3));
            bytes[2] = ((x[2]&1)<<7)|(y[0]<<3)|(y[1]>>1);
            bytes[3] = ((y[1]&1)<<7)|(y[2]<<3)|(d&4)|2|((d>>1)&1);
        }
        var word: u64 = 0;
        for v in bytes { word = (word<<8)|(v as u64); }
        word <<= 32;
        for v,i in fit.indices { word |= etc_selector(i,v); }
        best.word = word;
        best.error = fit.error;
    }
}

fn etc2_block(t: const TexelBlock&, out: u8[>..]&) {
    binary::write_u64be(out,eac_alpha(t));
    var best = etc_plane(t);
    for flip in 2 { etc_halves(t,flip,best); }
    if best.error > 192 { etc_two_colors(t,best); }
    binary::write_u64be(out,best.word);
}
