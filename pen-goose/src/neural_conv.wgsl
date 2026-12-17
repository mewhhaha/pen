// A workgroup covers 8 x 8 pixels and up to 32 output channels. Each lane
// accumulates a 2 x 2 square for four outputs, reusing each weight four times.
struct Layer {
    size: vec2u,
    first: u32,
    inputs: u32,
    outputs: u32,
    offset: u32,
    modes: vec2u,
    ratios: vec4f,
}
@group(0) @binding(0) var<uniform> cfg: Layer;
@group(0) @binding(1) var<storage, read> weights: array<vec4u>;
@group(0) @binding(2) var<storage, read> src_a: array<u32>;
@group(0) @binding(3) var<storage, read> src_b: array<u32>;
@group(0) @binding(4) var<storage, read_write> dst: array<u32>;

var<workgroup> tile: array<u32, 800>;

fn read4(second: bool, index: u32) -> u32 {
    if second { return src_b[index]; }
    return src_a[index];
}

fn source(p: vec2u, group: u32) -> u32 {
    if any(p >= cfg.size) { return 0u; }
    let second = group >= cfg.first;
    let mode = select(cfg.modes.x, cfg.modes.y, second);
    let stride = select(cfg.first, cfg.inputs - cfg.first, second);
    let c = select(group, group - cfg.first, second);
    var xy = p;
    var width = cfg.size.x;
    if mode == 2u {
        xy /= 2u;
        width /= 2u;
    } else if mode == 1u {
        xy *= 2u;
        width *= 2u;
    }
    let base = (xy.y * width + xy.x) * stride + c;
    let v = read4(second, base);
    let ratio = select(cfg.ratios.x, cfg.ratios.y, second);
    if mode != 1u && ratio == 1.0 { return v; }
    var q = unpack4xI8(v);
    if mode == 1u {
        let below = base + width * stride;
        q = max(max(q, unpack4xI8(read4(second, base + stride))),
                max(unpack4xI8(read4(second, below)), unpack4xI8(read4(second, below + stride))));
    }
    return pack4xI8(vec4i(clamp(round(vec4f(q) * ratio), vec4f(-127), vec4f(127))));
}

fn mac(v: u32, w: vec4u) -> vec4i {
    return vec4i(dot4I8Packed(v, w.x), dot4I8Packed(v, w.y),
                 dot4I8Packed(v, w.z), dot4I8Packed(v, w.w));
}

fn store(p: vec2u, lane: u32, acc: vec4i, k: vec4f, bias: vec4f) {
    if any(p >= cfg.size) { return; }
    let pixel = p.y * cfg.size.x + p.x;
    let result = vec4f(acc) * k + bias;
    if cfg.ratios.z == 0.0 {
        for (var i = 0u; i < 4u; i++) {
            dst[4u * pixel + i] = bitcast<u32>(result[i]);
        }
    } else {
        let quantized = clamp(round(result * cfg.ratios.z), vec4f(0), vec4f(127));
        dst[pixel * cfg.outputs + lane] = pack4xI8(vec4i(quantized));
    }
}

@compute @workgroup_size(8, 4, 4)
fn conv(@builtin(workgroup_id) wg: vec3u, @builtin(local_invocation_id) id: vec3u,
        @builtin(local_invocation_index) tid: u32) {
    let origin = wg.xy * 8u;
    let lane = wg.z * 8u + id.x;
    let start = (id.z * 20u + id.y * 2u) * 8u;
    var a = vec4i(0);
    var b = vec4i(0);
    var c = vec4i(0);
    var d = vec4i(0);
    for (var block = 0u; block < cfg.inputs; block += 8u) {
        for (var i = tid; i < 800u; i += 128u) {
            let p = origin + vec2u(i / 8u % 10u, i / 80u) - 1u;
            tile[i] = source(p, block + i % 8u);
        }
        workgroupBarrier();
        if lane < cfg.outputs {
            for (var t = 0u; t < 9u; t++) {
                let base = start + (t / 3u * 10u + t % 3u) * 8u;
                let wi = cfg.offset + (t * cfg.inputs + block) * cfg.outputs + lane;
                for (var g = 0u; g < 8u; g++) {
                    let w = weights[wi + g * cfg.outputs];
                    let k = base + g;
                    a += mac(tile[k], w);
                    b += mac(tile[k + 8u], w);
                    c += mac(tile[k + 80u], w);
                    d += mac(tile[k + 88u], w);
                }
            }
        }
        workgroupBarrier();
    }
    if lane >= cfg.outputs { return; }
    let tail = cfg.offset + 9u * cfg.inputs * cfg.outputs + lane;
    let scale = bitcast<vec4f>(weights[tail]);
    let bias = bitcast<vec4f>(weights[tail + cfg.outputs]);
    let p = origin + id.yz * 2u;
    store(p, lane, a, scale, bias);
    store(p + vec2u(1, 0), lane, b, scale, bias);
    store(p + vec2u(0, 1), lane, c, scale, bias);
    store(p + vec2u(1, 1), lane, d, scale, bias);
}
