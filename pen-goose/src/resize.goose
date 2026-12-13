// Separable RGB Lanczos3 resampling for the embedded source of a texture
// recipe. Keep the vertical result at f32 precision and stream one row at a
// time. A very wide source and tall target need no full intermediate image.
import std;
import math;
import math_ext;

struct FilterWindow {
    first: i64,
    count: i64,
    start: i64,
}

// Only needed over the Lanczos window [-3 pi, 3 pi]. Use the Arm
// optimized-routines sinf polynomial coefficients (also used by glibc)
// so rounding near half-texel values agrees with the native image crate.
fn filter_sine(angle: f64) -> f32 {
    let quarter = floor(angle/HALF_PI+0.5);
    let quadrant = (quarter as! i64) & 3;
    let x = angle-quarter*HALF_PI;
    let square = x*x;
    var value: f64 = 0.0;
    if (quadrant & 1) != 0 {
        let q = -0.001388676379437604+square*0.00002439044879627741;
        value = 1.0+square*(-0.49999999725108224+square*(0.041666623324344516+square*q));
    } else {
        let q = 0.008332178146138854-square*0.00019517298981385725;
        value = x+x*square*(-0.16666654943701084+square*q);
    }
    return if quadrant >= 2 { (-value) as! f32 } else { value as! f32 };
}

fn image_sinc(t: f32) -> f32 {
    if t == 0.0 { return 1.0; }
    let a = t*(PI as! f32);
    return filter_sine(a)/a;
}

fn lanczos_weights(input: i64, size: i64, taps: FilterWindow[>..]&, weights: f32[>..]&) {
    let ratio = (input as f32)/(size as f32);
    let scale = max(ratio,1.0 as f32);
    let support = scale*3.0;
    for i in size {
        let center = ((i as f32)+0.5)*ratio;
        let left = max(0,min(input-1,floor(center-support) as! i64));
        let right = max(left+1,min(input,ceil(center+support) as! i64));
        let start = weights.len;
        taps.push(FilterWindow {left,right-left,start});
        var sum: f32 = 0.0;
        for j in left..right {
            let t = ((j as f32)-(center-0.5))/scale;
            var w: f32 = 0.0;
            if t > -3.0 && t < 3.0 { w = image_sinc(t)*image_sinc(t/3.0); }
            weights.push(w);
            sum += w;
        }
        for j in start..weights.len { weights[j] /= sum; }
    }
}

fn resize_rgb(rgba: const u8[:], iw: i64, ih: i64, w: i64, h: i64, output: f64[:]) {
    if iw == w && ih == h {
        for i in w*h {
            for c in 3 { output[i*3+c] = (rgba[i*4+c] as f64)/255.0; }
        }
        return;
    }
    var horizontal: FilterWindow[>..] = [];
    var vertical: FilterWindow[>..] = [];
    var weights: f32[>..] = [];
    lanczos_weights(iw,w,horizontal,weights);
    lanczos_weights(ih,h,vertical,weights);
    var row: f32[>..] = [];
    row.resize(3*iw,0.0);
    for v,y in vertical {
        for x in iw {
            var r: f32 = 0.0;
            var g: f32 = 0.0;
            var b: f32 = 0.0;
            var pos = (v.first*iw+x)*4;
            for k in v.count {
                let weight = weights[v.start+k];
                r += (rgba[pos] as f32)*weight;
                g += (rgba[pos+1] as f32)*weight;
                b += (rgba[pos+2] as f32)*weight;
                pos += 4*iw;
            }
            row[x*3] = r;
            row[x*3+1] = g;
            row[x*3+2] = b;
        }
        for u,x in horizontal {
            for c in 3 {
                var value: f32 = 0.0;
                for k in u.count { value += row[(u.first+k)*3+c]*weights[u.start+k]; }
                output[(y*w+x)*3+c] = floor(clamp_f64(value,0.0,255.0)+0.5)/255.0;
            }
        }
    }
}
