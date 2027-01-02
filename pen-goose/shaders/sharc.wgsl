// Consumers supply sharc_u: SharcUniform (uniform), sharc_keys and sharc_accum
// (read_write storage arrays of atomic<u32>), and sharc_resolved (read storage
// array of vec4f). A query-only entry point needs no accumulation binding.
struct SharcUniform {
    camera_and_voxel: vec4f,
    params: vec4f,
    counts: vec4u,
    pad: vec4u,
}

struct SharcKey {
    home: u32,
    tag: u32,
    fingerprint: u32,
}

const SHARC_PROBE_STEPS: u32 = 8u;
const SHARC_MAX_SAMPLES: u32 = 256u;

fn sharc_level(pos: vec3f, u: SharcUniform) -> u32 {
    let dist = length(pos - u.camera_and_voxel.xyz);
    let near = max(u.camera_and_voxel.w * 8.0, 1e-3);
    return u32(clamp(floor(log2(max(dist / near, 1.0))), 0.0, 12.0));
}

fn sharc_voxel_size(level: u32, u: SharcUniform) -> f32 {
    return u.camera_and_voxel.w * f32(1u << level);
}

fn sharc_normal_face(nrm: vec3f) -> u32 {
    let a = abs(nrm);
    if (a.x >= a.y && a.x >= a.z) {
        return select(0u, 1u, nrm.x < 0.0);
    }
    if (a.y >= a.z) {
        return select(2u, 3u, nrm.y < 0.0);
    }
    return select(4u, 5u, nrm.z < 0.0);
}

fn sharc_hash_mix(value: u32) -> u32 {
    var h = value;
    h = (h ^ (h >> 16u)) * 0x7feb352du;
    h = (h ^ (h >> 15u)) * 0x846ca68bu;
    return h ^ (h >> 16u);
}

fn sharc_hash_cell(cell: vec3u, level: u32, face: u32, seed: u32) -> u32 {
    let x = sharc_hash_mix(seed ^ cell.x);
    let y = sharc_hash_mix(x ^ cell.y);
    let z = sharc_hash_mix(y ^ cell.z);
    return sharc_hash_mix(z ^ (level * 6u + face));
}

fn sharc_cell_key(cell: vec3u, level: u32, face: u32, u: SharcUniform) -> SharcKey {
    let home = sharc_hash_cell(cell, level, face, 0x9e3779b9u) & (u.counts.x - 1u);
    let fingerprint = sharc_hash_cell(cell, level, face, 0x85ebca6bu);
    let second = sharc_hash_cell(cell.yzx, level, face, 0xc2b2ae35u);
    // Preserve the face and reserve zero for empty slots.
    return SharcKey(home, (fingerprint & ~7u) | (face + 1u), max(second, 1u));
}

fn sharc_hash_key(pos: vec3f, nrm: vec3f, u: SharcUniform) -> SharcKey {
    let level = sharc_level(pos, u);
    let safe_cell = clamp(floor(pos / sharc_voxel_size(level, u)), vec3f(-1e8), vec3f(1e8));
    let cell = bitcast<vec3u>(vec3i(safe_cell));
    let face = sharc_normal_face(nrm);
    return sharc_cell_key(cell, level, face, u);
}

// __SHARC_MUTABLE__
// Surface mode estimates one oriented Gaussian per occupied cell and face.
// Neighbors share a tangent plane only when the normals and depth agree.
fn sharc_surface(pos: vec3f, nrm: vec3f) -> vec4f {
    let level = sharc_level(pos, sharc_u);
    let face = sharc_normal_face(nrm);
    let p = clamp(pos / sharc_voxel_size(level, sharc_u), vec3f(-1e8), vec3f(1e8));
    let cell = vec3i(floor(p));
    let side = select(vec3i(-1), vec3i(1), fract(p) >= vec3f(0.5));
    let axis = face >> 1u;
    var dx = vec3i(0);
    var dy = vec3i(0);
    dx[(axis+1u)%3u] = side[(axis+1u)%3u];
    dy[(axis+2u)%3u] = side[(axis+2u)%3u];
    var sum = vec4f(0.0);
    for (var k = 0i; k < 4; k++) {
        let q = cell + (k & 1)*dx + (k >> 1u)*dy;
        let slot = sharc_lookup(sharc_cell_key(bitcast<vec3u>(q),level,face,sharc_u));
        if (slot == sharc_u.counts.x) { continue; }
        let light = sharc_resolved[slot];
        if (light.w < 0.5) { continue; }
        let geom = sharc_resolved[sharc_u.counts.x + slot];
        let normal = normalize(unpack4x8unorm(u32(geom.w)).xyz*2.0-1.0);
        let agreement = dot(normal,nrm);
        if (agreement < 0.8) { continue; }
        let delta = p - vec3f(q) - geom.xyz;
        let h = dot(delta,normal);
        let weight = exp(-1.6*dot(delta,delta) - 48.0*h*h - 8.0*(1.0-agreement));
        sum += weight * vec4f(light.rgb,1.0);
    }
    if (sum.w < 0.01) { return vec4f(0.0); }
    return vec4f(sum.rgb/max(sum.w,0.12),1.0);
}

fn sharc_query(pos: vec3f, nrm: vec3f) -> vec4f {
    if (sharc_u.counts.z == 0u) { return vec4f(0.0); }
    if (sharc_u.counts.w != 0u) { return sharc_surface(pos,nrm); }
    let slot = sharc_lookup(sharc_hash_key(pos,nrm,sharc_u));
    if (slot == sharc_u.counts.x) { return vec4f(0.0); }
    return sharc_resolved[slot];
}

// __SHARC_LOOKUP__
fn sharc_lookup(key: SharcKey) -> u32 {
    let mask = sharc_u.counts.x - 1u;
    for (var probe = 0u; probe < min(SHARC_PROBE_STEPS, sharc_u.counts.x); probe += 1u) {
        let slot = (key.home + probe) & mask;
        if (atomicLoad(&sharc_keys[slot * 2u]) == key.tag
            && atomicLoad(&sharc_keys[slot * 2u + 1u]) == key.fingerprint) {
            return slot;
        }
    }
    return sharc_u.counts.x;
}

fn sharc_finite_nonnegative(v: f32, limit: f32) -> f32 {
    return select(clamp(v, 0.0, limit), 0.0, (bitcast<u32>(v) & 0x7f800000u) == 0x7f800000u);
}

fn sharc_find_or_claim(key: SharcKey) -> u32 {
    let capacity = sharc_u.counts.x;
    let mask = capacity - 1u;
    for (var attempt = 0u; attempt <= SHARC_PROBE_STEPS; attempt += 1u) {
        var empty = capacity;
        var pending = false;
        // Eviction makes holes in probe chains. Search all slots before claiming.
        for (var probe = 0u; probe < min(SHARC_PROBE_STEPS, capacity); probe += 1u) {
            let slot = (key.home + probe) & mask;
            let tag = atomicLoad(&sharc_keys[slot * 2u]);
            if (tag == key.tag) {
                let fingerprint = atomicLoad(&sharc_keys[slot * 2u + 1u]);
                if (fingerprint == key.fingerprint) {
                    return slot;
                }
                pending = pending || fingerprint == 0u;
            }
            if (tag == 0u && empty == capacity) {
                empty = slot;
            }
        }
        // A matching reservation can still be publishing its fingerprint.
        if (pending) {
            continue;
        }
        if (empty == capacity) {
            return capacity;
        }
        let claim = atomicCompareExchangeWeak(&sharc_keys[empty * 2u], 0u, key.tag);
        if (claim.exchanged) {
            atomicStore(&sharc_keys[empty * 2u + 1u], key.fingerprint);
            return empty;
        }
        // Retry after a spurious failure or a competing claim. During a
        // consumer pass, a slot can only transition from empty to occupied.
    }
    return capacity;
}

fn sharc_accumulate(pos: vec3f, nrm: vec3f, radiance: vec3f) {
    if (sharc_u.counts.z == 0u) {
        return;
    }
    let limit = sharc_u.params.z;
    let safe_rad = vec3f(
        sharc_finite_nonnegative(radiance.x, limit),
        sharc_finite_nonnegative(radiance.y, limit),
        sharc_finite_nonnegative(radiance.z, limit),
    );
    let slot = sharc_find_or_claim(sharc_hash_key(pos, nrm, sharc_u));
    if (slot == sharc_u.counts.x) {
        return;
    }

    let base = slot * 4u;
    // Wait-free ticket reservation: at most SHARC_MAX_SAMPLES invocations
    // accumulate into the fixed-point sums before the next sharc_resolve pass.
    if (atomicLoad(&sharc_accum[base + 3u]) >= SHARC_MAX_SAMPLES) {
        return;
    }
    let ticket = atomicAdd(&sharc_accum[base + 3u], 1u);
    if (ticket >= SHARC_MAX_SAMPLES) {
        return;
    }
    if (sharc_u.counts.w != 0u) {
        // Each atomic sums two byte lanes. At most 256*255 fits in 16 bits.
        let voxel = sharc_voxel_size(sharc_level(pos,sharc_u),sharc_u);
        let offset = vec3u(round(fract(pos/voxel)*255.0));
        let normal = vec3u(round(saturate(nrm*0.5+0.5)*255.0));
        let geom = sharc_u.counts.x*4u + slot*3u;
        for (var i = 0u; i < 3u; i++) {
            atomicAdd(&sharc_accum[geom+i], offset[i] | (normal[i]<<16u));
        }
    }
    let fixed = vec3u(safe_rad * sharc_u.params.y);
    atomicAdd(&sharc_accum[base], fixed.x);
    atomicAdd(&sharc_accum[base + 1u], fixed.y);
    atomicAdd(&sharc_accum[base + 2u], fixed.z);
}

// __SHARC_ENTRYPOINTS__
@group(0) @binding(0) var<uniform> sharc_u: SharcUniform;
@group(0) @binding(1) var<storage, read_write> sharc_keys: array<atomic<u32>>;
@group(0) @binding(2) var<storage, read_write> sharc_accum: array<atomic<u32>>;
@group(0) @binding(3) var<storage, read_write> sharc_resolved: array<vec4f>;

fn sharc_clear_key(slot: u32) {
    atomicStore(&sharc_keys[slot * 2u], 0u);
    atomicStore(&sharc_keys[slot * 2u + 1u], 0u);
}

@compute @workgroup_size(64)
fn sharc_resolve(@builtin(global_invocation_id) id: vec3u) {
    let slot = id.x;
    if (slot >= sharc_u.counts.x || sharc_u.counts.z == 0u) {
        return;
    }
    let base = slot * 4u;
    let count_peek = atomicLoad(&sharc_accum[base + 3u]);
    let prev = sharc_resolved[slot];
    if (count_peek > 0u) {
        let r = atomicExchange(&sharc_accum[base], 0u);
        let g = atomicExchange(&sharc_accum[base + 1u], 0u);
        let b = atomicExchange(&sharc_accum[base + 2u], 0u);
        let count = atomicExchange(&sharc_accum[base + 3u], 0u);
        let accepted = min(count, SHARC_MAX_SAMPLES);
        let avg = vec3f(f32(r), f32(g), f32(b)) / (sharc_u.params.y * f32(accepted));
        var reuse = prev.a > 0.5;
        if (sharc_u.counts.w != 0u) {
            let geom = sharc_u.counts.x*4u + slot*3u;
            var sums = vec3u(0);
            for (var i = 0u; i < 3u; i++) {
                sums[i] = atomicExchange(&sharc_accum[geom+i],0u);
            }
            let scale = 1.0/(255.0*f32(accepted));
            let offset = vec3f(sums & vec3u(65535))*scale;
            let n = normalize(vec3f(sums >> vec3u(16))*scale*2.0-1.0);
            let dest = sharc_u.counts.x+slot;
            let old = sharc_resolved[dest];
            let old_n = normalize(unpack4x8unorm(u32(old.w)).xyz*2.0-1.0);
            reuse = reuse && dot(old_n,n) > 0.9 && abs(dot(offset-old.xyz,n)) < 0.15;
            let packed = pack4x8unorm(vec4f(n*0.5+0.5,0.0));
            sharc_resolved[dest] = vec4f(offset,f32(packed));
        }
        let filtered = select(avg, mix(prev.rgb, avg, sharc_u.params.x), reuse);
        sharc_resolved[slot] = vec4f(filtered, 1.0);
    } else if (prev.a > 0.5) {
        let age = prev.a + 1.0;
        if (age > f32(sharc_u.counts.y)) {
            sharc_resolved[slot] = vec4f(0.0);
            sharc_clear_key(slot);
        } else {
            sharc_resolved[slot] = vec4f(prev.rgb, age);
        }
    } else if (atomicLoad(&sharc_keys[slot * 2u]) != 0u) {
        sharc_clear_key(slot);
    }
}

@compute @workgroup_size(64)
fn sharc_clear(@builtin(global_invocation_id) id: vec3u) {
    let slot = id.x;
    if (slot >= sharc_u.counts.x) {
        return;
    }
    let base = slot * 4u;
    if (sharc_u.counts.w != 0u) {
        for (var i = 0u; i < 3u; i++) {
            atomicStore(&sharc_accum[sharc_u.counts.x*4u+slot*3u+i],0u);
        }
        sharc_resolved[sharc_u.counts.x+slot] = vec4f(0.0);
    }
    sharc_clear_key(slot);
    atomicStore(&sharc_accum[base], 0u);
    atomicStore(&sharc_accum[base + 1u], 0u);
    atomicStore(&sharc_accum[base + 2u], 0u);
    atomicStore(&sharc_accum[base + 3u], 0u);
    sharc_resolved[slot] = vec4f(0.0);
}
