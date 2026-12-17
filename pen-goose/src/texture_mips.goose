// The file variants share a mip pyramid. Color is straight sRGB, so
// average RGB in linear light with coverage and retain hidden colors in
// fully transparent regions. Data textures average each byte independently.
import std;
import math_ext;

struct MipTables {
    linear: f32[256] = [0.0;256],
    srgb: f32[4097] = [0.0;4097],
}

fn mip_tables(t: MipTables&) {
    for &entry,i in t.linear {
        let v = (i as f32)/255.0;
        entry = if v <= 0.04045 { v/12.92 } else {
            pow_pure(((v+0.055)/1.055) as f64,(2.4 as f32) as f64) as! f32
        };
    }
    for &entry,i in t.srgb {
        let v = (i as f32)/4096.0;
        let s = if v <= 0.0031308 { v*12.92 } else {
            1.055*(pow_pure(v as f64,((1.0 as f32)/2.4) as f64) as! f32)-0.055
        };
        entry = s*255.0;
    }
}

fn mip_byte(v: f32) -> u8 {
    if v <= 0.0 { return 0; }
    if v >= 255.0 { return 255; }
    return ((v as f64)+0.5) as! u8;
}

fn mip_color(t: const MipTables&, v: f32) -> u8 {
    if v <= 0.0031308 { return mip_byte(v*(12.92*255.0)); }
    let x = clamp_f32(v,0.0,1.0)*4096.0;
    let i = min(4095,x as! i64);
    return mip_byte(t.srgb[i]+(t.srgb[i+1]-t.srgb[i])*(x-(i as f32)));
}

struct MipAxis { count: i64, weights: f32[3] }

fn mip_axis(size: i64, index: i64) -> MipAxis {
    if size == 1 { return MipAxis { 1,[1.0,0.0,0.0] }; }
    if size%2 == 0 { return MipAxis { 2,[0.5,0.5,0.0] }; }
    let half = size/2;
    let n = size as f32;
    return MipAxis { 3,[((half-index) as f32)/n,(half as f32)/n,((index+1) as f32)/n] };
}

fn next_mip(t: const MipTables&, src: const u8[:], w: i64, h: i64, color: bool, out: u8[:]) {
    let width = max(1,w/2);
    let even = w%2 == 0 && h%2 == 0;
    for y in max(1,h/2) {
        let row = mip_axis(h,y);
        for x in width {
            let column = mip_axis(w,x);
            var sum: f32[4] = [0.0;4];
            var plain: f32[3] = [0.0;3];
            for dy in row.count {
                for dx in column.count {
                    let at = ((2*y+dy)*w+2*x+dx)*4;
                    let weight = row.weights[dy]*column.weights[dx];
                    if !color {
                        for k in 4 { sum[k] += weight*(src[at+k] as f32); }
                        continue;
                    }
                    let alpha = if even { src[at+3] as f32 } else { weight*(src[at+3] as f32)/255.0 };
                    for k in 3 {
                        let value = t.linear[src[at+k]];
                        sum[k] += alpha*value;
                        plain[k] += weight*value;
                    }
                    sum[3] += alpha;
                }
            }
            let dest = 4*(y*width+x);
            if !color {
                for k in 4 { out[dest+k] = mip_byte(sum[k]); }
                continue;
            }
            for k in 3 {
                let v = if sum[3] == 0.0 { plain[k] } else if even {
                    sum[k]*(1.0/sum[3])
                } else { sum[k]/sum[3] };
                out[dest+k] = mip_color(t,v);
            }
            out[dest+3] = mip_byte(if even { sum[3]*0.25 } else { sum[3]*255.0 });
        }
    }
}
