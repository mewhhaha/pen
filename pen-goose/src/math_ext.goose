// Pure-Goose math and 3D linear algebra helpers with zero external libm imports
// so standalone wtime-aot (--backend x64 / --backend aarch64) binaries link cleanly.
import math;
import binary;

const HALF_PI: f64 = 1.57079632679489661923;
const LN2: f64 = 0.69314718055994530942;

fn is_nan_f64(x: f64) -> bool {
    return x != x;
}

fn is_inf_f64(x: f64) -> bool {
    let bits = binary::bits_of_f64(x) & 0x7fff_ffff_ffff_ffff;
    return bits == 0x7ff0_0000_0000_0000;
}

fn is_finite_f64(x: f64) -> bool {
    let bits = binary::bits_of_f64(x) & 0x7ff0_0000_0000_0000;
    return bits != 0x7ff0_0000_0000_0000;
}

fn is_finite_f32(x: f32) -> bool {
    let bits = binary::bits_of_f32(x) & 0x7f80_0000;
    return bits != 0x7f80_0000;
}

fn clamp_f64(x: f64, lo: f64, hi: f64) -> f64 {
    if x < lo { return lo; }
    if x > hi { return hi; }
    return x;
}

fn clamp_f32(x: f32, lo: f32, hi: f32) -> f32 {
    if x < lo { return lo; }
    if x > hi { return hi; }
    return x;
}

fn abs_f64(x: f64) -> f64 {
    if x < 0.0 { return -x; }
    return x;
}

fn min_f64(a: f64, b: f64) -> f64 {
    if a < b { return a; }
    return b;
}

fn max_f64(a: f64, b: f64) -> f64 {
    if a > b { return a; }
    return b;
}

// Pure-Goose sin(x) accurate to ~1e-13 across all finite doubles.
fn sin_pure(x_in: f64) -> f64 {
    if !is_finite_f64(x_in) { return 0.0; }
    var x = x_in;
    // Reduce to [-PI, PI]
    let k = floor((x + PI) / TAU);
    x -= k * TAU;
    var sign = 1.0;
    if x < 0.0 {
        x = -x;
        sign = -1.0;
    }
    if x > HALF_PI {
        x = PI - x;
    }
    let x2 = x * x;
    // Small rotations of long-lived oscillators require an accurate
    // cosine close to 1. Keep the sine series through degree 19.
    var r = 1.0 / 121645100408832000.0;
    r = r * x2 - 1.0 / 355687428096000.0;
    r = r * x2 + 1.0 / 1307674368000.0;
    r = r * x2 - 1.0 / 6227020800.0;
    r = r * x2 + 1.0 / 39916800.0;
    r = r * x2 - 1.0 / 362880.0;
    r = r * x2 + 1.0 / 5040.0;
    r = r * x2 - 1.0 / 120.0;
    r = r * x2 + 1.0 / 6.0;
    r = r * x2 - 1.0;
    return sign * (-x * r);
}

fn cos_pure(x: f64) -> f64 {
    return sin_pure(x + HALF_PI);
}

fn tan_pure(x: f64) -> f64 {
    let c = cos_pure(x);
    if abs_f64(c) < 1.0e-15 { return 0.0; }
    return sin_pure(x) / c;
}

// Pure-Goose exp(x) via range reduction x = k * ln(2) + r
fn exp_pure(x: f64) -> f64 {
    if x > 709.0 { return 1.0e308; }
    if x < -745.0 { return 0.0; }
    let k_f = floor(x / LN2 + 0.5);
    let k = k_f as! i64;
    let r = x - k_f * LN2;
    var p = 1.0 / 3628800.0;
    p = p * r + 1.0 / 362880.0;
    p = p * r + 1.0 / 40320.0;
    p = p * r + 1.0 / 5040.0;
    p = p * r + 1.0 / 720.0;
    p = p * r + 1.0 / 120.0;
    p = p * r + 1.0 / 24.0;
    p = p * r + 1.0 / 6.0;
    p = p * r + 0.5;
    p = p * r + 1.0;
    p = p * r + 1.0;
    // Multiply by 2^k via IEEE 754 exponent bits
    if k >= -1022 && k <= 1023 {
        let scale_bits = ((k + 1023) as! u64) << 52;
        return p * binary::f64_of_bits(scale_bits);
    }
    var out = p;
    var kk = k;
    while kk > 1023 {
        out *= binary::f64_of_bits((1023 as u64 + 1023) << 52);
        kk -= 1023;
    }
    while kk < -1022 {
        out *= binary::f64_of_bits(1 << 52);
        kk += 1022;
    }
    let scale_bits = ((kk + 1023) as! u64) << 52;
    return out * binary::f64_of_bits(scale_bits);
}

// Pure-Goose ln(x) for x > 0
fn log_pure(x: f64) -> f64 {
    if x <= 0.0 { return -1.0e308; }
    let bits = binary::bits_of_f64(x);
    let exp_raw = ((bits >> 52) & 0x7ff) as! i64;
    let e = exp_raw - 1023;
    let m_bits = (bits & 0x000f_ffff_ffff_ffff) | (1023 as u64 << 52);
    var m = binary::f64_of_bits(m_bits);
    var e_adj = e;
    if m > 1.4142135623730951 {
        m *= 0.5;
        e_adj += 1;
    }
    let t = (m - 1.0) / (m + 1.0);
    let t2 = t * t;
    var s = 1.0 / 13.0;
    s = s * t2 + 1.0 / 11.0;
    s = s * t2 + 1.0 / 9.0;
    s = s * t2 + 1.0 / 7.0;
    s = s * t2 + 1.0 / 5.0;
    s = s * t2 + 1.0 / 3.0;
    s = s * t2 + 1.0;
    return 2.0 * t * s + (e_adj as f64) * LN2;
}

fn pow_pure(base: f64, exp_val: f64) -> f64 {
    if exp_val == 0.0 { return 1.0; }
    if base == 0.0 { return 0.0; }
    if base < 0.0 { return 0.0; }
    return exp_pure(exp_val * log_pure(base));
}

// Clear-only frames bypass the full HDR pass. Apply the same shoulder
// as shaders/toned.wgsl before compositing display-space sprites.
fn tone_clear(v: f32) -> f32 {
    if v <= 0.9 { return v; }
    let shoulder: f32 = 0.9;
    let d: f32 = 1.0-shoulder;
    return 1.0-d*d/(v+d-shoulder);
}

// Linear-to-sRGB channel conversion (0..1 -> 0..255)
fn linear_to_srgb_u8(v: f64) -> u8 {
    let c = clamp_f64(v, 0.0, 1.0);
    var s = 0.0;
    if c <= 0.0031308 {
        s = c * 12.92;
    } else {
        s = 1.055 * pow_pure(c, 1.0 / 2.4) - 0.055;
    }
    let n = floor(clamp_f64(s, 0.0, 1.0) * 255.0 + 0.5) as! i64;
    if n < 0 { return 0; }
    if n > 255 { return 255; }
    return n as! u8;
}

// 3D vector
struct Vec3 {
    x: f64,
    y: f64,
    z: f64,
}

fn v3(x: f64, y: f64, z: f64) -> Vec3 { return Vec3 { x: x, y: y, z: z }; }
fn v3_add(a: Vec3, b: Vec3) -> Vec3 { return Vec3 { x: a.x + b.x, y: a.y + b.y, z: a.z + b.z }; }
fn v3_sub(a: Vec3, b: Vec3) -> Vec3 { return Vec3 { x: a.x - b.x, y: a.y - b.y, z: a.z - b.z }; }
fn v3_scale(a: Vec3, s: f64) -> Vec3 { return Vec3 { x: a.x * s, y: a.y * s, z: a.z * s }; }
fn v3_dot(a: Vec3, b: Vec3) -> f64 { return a.x * b.x + a.y * b.y + a.z * b.z; }
fn v3_cross(a: Vec3, b: Vec3) -> Vec3 {
    return Vec3 {
        x: a.y * b.z - a.z * b.y,
        y: a.z * b.x - a.x * b.z,
        z: a.x * b.y - a.y * b.x,
    };
}
fn v3_len(a: Vec3) -> f64 { return sqrt(a.x * a.x + a.y * a.y + a.z * a.z); }
fn v3_norm(a: Vec3) -> Vec3 {
    let l = v3_len(a);
    if l <= 1.0e-12 { return Vec3 { x: 0.0, y: 1.0, z: 0.0 }; }
    return v3_scale(a, 1.0 / l);
}

// Column-major 4x4 matrix (WGSL / Pen packet convention: m[col * 4 + row])
struct Mat4 {
    m: f64[16],
}

fn mat4_identity() -> Mat4 {
    var out = Mat4 { m: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0] };
    out.m[0] = 1.0;
    out.m[5] = 1.0;
    out.m[10] = 1.0;
    out.m[15] = 1.0;
    return out;
}

fn mat4_from_f32(lanes: const f32[:], off: i64) -> Mat4 {
    var out = Mat4 { m: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0] };
    for i in 16 {
        out.m[i] = lanes[off + i];
    }
    return out;
}

fn mat4_mul(a: const Mat4&, b: const Mat4&) -> Mat4 {
    var out = Mat4 { m: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0] };
    for c in 4 {
        for r in 4 {
            // Starting with the first product preserves an all-negative
            // zero dot product in joint matrices.
            var sum = a.m[r]*b.m[c*4];
            for k in 1..4 {
                sum += a.m[k * 4 + r] * b.m[c * 4 + k];
            }
            out.m[c * 4 + r] = sum;
        }
    }
    return out;
}

struct Vec4 {
    x: f64,
    y: f64,
    z: f64,
    w: f64,
}

fn mat4_mul_v4(m: const Mat4&, x: f64, y: f64, z: f64, w: f64) -> Vec4 {
    return Vec4 {
        x: m.m[0] * x + m.m[4] * y + m.m[8] * z + m.m[12] * w,
        y: m.m[1] * x + m.m[5] * y + m.m[9] * z + m.m[13] * w,
        z: m.m[2] * x + m.m[6] * y + m.m[10] * z + m.m[14] * w,
        w: m.m[3] * x + m.m[7] * y + m.m[11] * z + m.m[15] * w,
    };
}

fn mat4_mul_point(m: const Mat4&, p: Vec3) -> Vec3 {
    let r = mat4_mul_v4(m, p.x, p.y, p.z, 1.0);
    return Vec3 { x: r.x, y: r.y, z: r.z };
}

fn mat4_mul_dir(m: const Mat4&, d: Vec3) -> Vec3 {
    let r = mat4_mul_v4(m, d.x, d.y, d.z, 0.0);
    return Vec3 { x: r.x, y: r.y, z: r.z };
}

// Invert the view or projection by pivoting on the largest remaining
// column element. Matrices and their products use column-major order.
fn mat4_try_inverse(m: const Mat4&, tolerance: f64) -> Mat4,bool {
    var a = m;
    var out = mat4_identity();
    for col in 4 {
        var pivot = col;
        for row in col+1..4 {
            if abs_f64(a.m[col*4+row]) > abs_f64(a.m[col*4+pivot]) { pivot = row; }
        }
        let divisor = a.m[col*4+pivot];
        if divisor == 0.0 || !is_finite_f64(divisor) || abs_f64(divisor) < tolerance { return mat4_identity(),false; }
        for j in 4 {
            let from_idx = j*4+pivot;
            let to_idx = j*4+col;
            let x = a.m[from_idx];
            let y = out.m[from_idx];
            a.m[from_idx] = a.m[to_idx];
            out.m[from_idx] = out.m[to_idx];
            a.m[to_idx] = x/divisor;
            out.m[to_idx] = y/divisor;
        }
        for row in 4 {
            if row == col { continue; }
            let scale = a.m[col*4+row];
            for j in 4 {
                a.m[j*4+row] -= scale*a.m[j*4+col];
                out.m[j*4+row] -= scale*out.m[j*4+col];
            }
        }
    }
    return out,true;
}

fn mat4_inverse(m: const Mat4&) -> Mat4 {
    let inverted,_ = mat4_try_inverse(m,1.0e-14);
    return inverted;
}

fn mat4_normal(m: const Mat4&) -> Mat4 {
    let a = v3(m.m[0],m.m[1],m.m[2]);
    let b = v3(m.m[4],m.m[5],m.m[6]);
    let c = v3(m.m[8],m.m[9],m.m[10]);
    let bc = v3_cross(b,c);
    let det = v3_dot(a,bc);
    if abs_f64(det) < 1.0e-20 { return mat4_identity(); }
    let columns: Vec3[3] = [bc,v3_cross(c,a),v3_cross(a,b)];
    var out = mat4_identity();
    for v,i in columns {
        out.m[i*4] = v.x/det;
        out.m[i*4+1] = v.y/det;
        out.m[i*4+2] = v.z/det;
    }
    return out;
}

// Reduce to the first octant and halve the angle twice. The series then
// runs over [0,tan(pi/16)], including directions near the coordinate axes.
fn atan2_pure(y: f64, x: f64) -> f64 {
    let a = abs_f64(y); let b = abs_f64(x);
    if a == 0.0 && b == 0.0 { return 0.0; }
    var t = min_f64(a,b)/max_f64(a,b);
    for _ in 2 { t /= 1.0+sqrt(1.0+t*t); }
    let sq = t*t;
    var s = 1.0/21.0;
    for i in 10 { s = 1.0/(19.0-2.0*i)-s*sq; }
    var angle = 4.0*t*s;
    if a > b { angle = HALF_PI-angle; }
    if x < 0.0 { angle = PI-angle; }
    return if y < 0.0 { -angle } else { angle };
}
