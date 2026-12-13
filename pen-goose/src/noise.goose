// Port of pen-runtime/src/simulation/noise.rs. Keep intermediate values
// in f64 and round only when writing a service response.
import math;
import math_ext;
import protocol;

const NOISE_HEIGHTFIELD: i64 = 0;
const NOISE_SAMPLE: i64 = 1;

fn lattice_hash(x: u32, y: u32, seed: u32) -> u32 {
    var h = (x * 0x8da6b343) ^ (y * 0xd8163841) ^ (seed * 0xcb1ab31f);
    h = (h ^ (h >> 15)) * 0x2c1b3c6d;
    h = (h ^ (h >> 12)) * 0x297a2d39;
    return h ^ (h >> 15);
}

fn lattice_cell(x: f64) -> u32 {
    return (x - floor(x / 4294967296.0) * 4294967296.0) as! u32;
}

fn noise_corner(x: f64, y: f64, i: f64, j: f64, seed: u32) -> f64 {
    let falloff = 0.5 - x * x - y * y;
    if !(falloff > 0.0) { return 0.0; }
    let gx: f64[12] = [1,-1,1,-1,1,-1,1,-1,0,0,0,0];
    let gy: f64[12] = [1,1,-1,-1,0,0,0,0,1,-1,1,-1];
    let k = (lattice_hash(lattice_cell(i), lattice_cell(j), seed) % 12) as i64;
    let sq = falloff * falloff;
    return sq * sq * (gx[k] * x + gy[k] * y);
}

fn noise_simplex(x: f64, y: f64, seed: u32) -> f64 {
    let skew = (x + y) * 0.3660254037844386;
    let i = floor(x + skew);
    let j = floor(y + skew);
    let u = 0.2113248654051871;
    let unskew = (i + j) * u;
    let dx = x - (i - unskew);
    let dy = y - (j - unskew);
    let di = if dx > dy { 1.0 } else { 0.0 };
    let dj = 1.0 - di;
    var total = noise_corner(dx, dy, i, j, seed);
    total += noise_corner(dx - di + u, dy - dj + u, i + di, j + dj, seed);
    total += noise_corner(dx - 1.0 + 2.0 * u, dy - 1.0 + 2.0 * u, i + 1.0, j + 1.0, seed);
    return clamp_f64(70.0 * total, -1.0, 1.0);
}

fn noise_height(x: f64, z: f64, seed: u32, octaves: i64, v: const f32[:]) -> f32 {
    var frequency = v[0] as f64;
    var weight = 1.0;
    var total = 0.0;
    var weights = 0.0;
    for octave in octaves {
        var n = noise_simplex(x * frequency, z * frequency, lattice_hash(seed, octave as! u32, 0x5eed));
        if v[4] == 1.0 {
            let crest = 1.0 - abs_f64(n);
            n = crest * crest * 2.0 - 1.0;
        }
        total += weight * n;
        weights += weight;
        frequency *= v[2] as f64;
        weight *= v[3] as f64;
    }
    return ((v[1] as f64) * total / weights) as! f32;
}

fn noise_answer(req: ServiceReqEntry, v: const f32[:], out: f32[>..]&) -> i64 {
    if req.operation != NOISE_HEIGHTFIELD && req.operation != NOISE_SAMPLE { return SVC_STATUS_UNKNOWN; }
    let octaves, ok = whole_nonneg(req.d);
    if !ok || octaves < 1 || octaves > 16 || req.c < 0.0 || req.c >= 4294967296.0 ||
       floor(req.c) != req.c || v.len < 5 || v[0] <= 0.0 || v[2] <= 0.0 || v[3] <= 0.0 ||
       (v[4] != 0.0 && v[4] != 1.0) { return SVC_STATUS_FAILED; }
    let seed = req.c as! u32;
    if req.operation == NOISE_HEIGHTFIELD {
        let cols, col_ok = whole_nonneg(req.a);
        let rows, row_ok = whole_nonneg(req.b);
        if !col_ok || !row_ok || cols * rows > MAX_SERVICE_DATA || v.len != 8 || v[7] <= 0.0 {
            return SVC_STATUS_FAILED;
        }
        let spacing = v[7] as f64;
        for idx in cols * rows {
            let x = (v[5] as f64) + ((idx % cols) as f64) * spacing;
            let z = (v[6] as f64) + ((idx / cols) as f64) * spacing;
            out.push(noise_height(x, z, seed, octaves, v));
        }
    } else {
        if (v.len - 5) % 2 != 0 { return SVC_STATUS_FAILED; }
        for idx in (v.len - 5) / 2 {
            out.push(noise_height(v[5 + idx*2] as f64, v[6 + idx*2] as f64, seed, octaves, v));
        }
    }
    return SVC_STATUS_OK;
}
