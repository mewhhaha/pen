// Linearly transformed cosines for area light shading. Each table has
// 64 roughness columns and 64 rows spaced uniformly in sqrt(1 - N.V).
import std;
import math;
import math_ext;

const LTC_SIDE: i64 = 64;
const LTC_SAMPLES: i64 = 128;
const LTC_LANES: i64 = LTC_SIDE*LTC_SIDE*4;

struct LtcSample {
    x: f64 = 0.0,
    y: f64 = 0.0,
    z: f64 = 0.0,
    weight: f64 = 0.0,
}

fn ltc_mask(cosine: f64, a2: f64) -> f64 {
    return 2.0*cosine/max(cosine+sqrt(a2+(1.0-a2)*cosine*cosine),1.0e-7);
}

// Generate the inverse matrix and the two Fresnel endpoints together.
// Half-vectors depend only on roughness and repeat across the viewing angles.
fn ltc_tables(table: f32[>..]&) {
    table.resize(2*LTC_LANES,0.0);
    var points: LtcSample[LTC_SAMPLES] = [LtcSample {};LTC_SAMPLES];
    var half: LtcSample[LTC_SAMPLES] = [LtcSample {};LTC_SAMPLES];
    var rays: LtcSample[LTC_SAMPLES] = [LtcSample {};LTC_SAMPLES];
    for i in LTC_SAMPLES {
        let angle = TAU*((i+0.5)/LTC_SAMPLES);
        var t = i;
        var rad: f64 = 0.0;
        var bit = 0.5;
        while t > 0 {
            if (t&1) != 0 { rad += bit; }
            bit *= 0.5;
            t >>= 1;
        }
        points[i] = LtcSample { x: cos_pure(angle), y: sin_pure(angle), z: rad };
    }

    for x in LTC_SIDE {
        let rough = max(0.04,(x as f64)/(LTC_SIDE-1));
        let alpha = max(0.0016,rough*rough);
        let a2 = alpha*alpha;
        for pt,i in points {
            let z = sqrt((1.0-pt.z)/(1.0+(a2-1.0)*pt.z));
            let r = sqrt(max(0.0,1.0-z*z));
            half[i] = LtcSample { x: r*pt.x, y: r*pt.y, z: z };
        }
        for y in LTC_SIDE {
            let q = (y as f64)/(LTC_SIDE-1);
            let vz = max(0.01,1.0-q*q);
            let vx = sqrt(1.0-vz*vz);
            let view_mask = ltc_mask(vz,a2);
            var count: i64 = 0;
            var scale = 0.0;
            var bias = 0.0;
            var mx = 0.0;
            var mz = 0.0;
            var total = 0.0;
            for h in half {
                let vdh = vx*h.x+vz*h.z;
                let lz = 2.0*vdh*h.z-vz;
                if lz <= 1.0e-5 || vdh <= 1.0e-5 { continue; }
                let lx = 2.0*vdh*h.x-vx;
                let ly = 2.0*vdh*h.y;
                let w = min(4.0,view_mask*ltc_mask(lz,a2)*vdh/max(vz*h.z,1.0e-6));
                let fc = 1.0-vdh;
                let fresnel = (fc*fc)*(fc*fc)*fc;
                scale += (1.0-fresnel)*w;
                bias += fresnel*w;
                mx += lx*w;
                mz += lz*w;
                total += w;
                rays[count] = LtcSample { lx,ly,lz,w };
                count += 1;
            }
            var rx = 0.0;
            var rz = 1.0;
            var dx = 0.0;
            var dy = 0.0;
            if total > 1.0e-6 {
                let size = max(sqrt(mx*mx+mz*mz),1.0e-6);
                rx = clamp_f64(mx/size,-0.98,0.98);
                rz = clamp_f64(mz/size,0.05,1.0);
                let length = sqrt(rx*rx+rz*rz);
                rx /= length;
                rz /= length;
                for l in rays[..count] {
                    let px = l.x*rz-l.z*rx;
                    dx += l.weight*px*px;
                    dy += l.weight*l.y*l.y;
                }
                dx /= total;
                dy /= total;
            }
            let sx = clamp_f64(max(2.0*sqrt(dx),alpha*0.5),0.015,1.0);
            let sy = clamp_f64(max(2.0*sqrt(dy),alpha*0.5),0.015,1.0);
            let i = (y*LTC_SIDE+x)*4;
            table[i] = (rz*sy/sx) as! f32;
            table[i+1] = (rx*sy) as! f32;
            table[i+2] = (-rx*sy/sx) as! f32;
            table[i+3] = (rz*sy) as! f32;
            let mag = clamp_f64((scale+bias)/LTC_SAMPLES,0.0,1.0);
            let f = clamp_f64(bias/LTC_SAMPLES,0.0,mag);
            table[i+LTC_LANES] = (mag-f) as! f32;
            table[i+LTC_LANES+1] = f as! f32;
            table[i+LTC_LANES+2] = mag as! f32;
            table[i+LTC_LANES+3] = 1.0;
        }
    }
}
