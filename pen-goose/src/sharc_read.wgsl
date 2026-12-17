// Read-only lookup for the portable tracer. Matches the SHaRC query in pen-render.

fn sharc_query_ro(pos: vec3f, nrm: vec3f) -> vec4f {
    if (sharc_u.counts.z == 0u) {
        return vec4f(0.0);
    }
    let key = sharc_hash_key(pos, nrm, sharc_u);
    let mask = sharc_u.counts.x - 1u;
    for (var probe = 0u; probe < min(SHARC_PROBE_STEPS, sharc_u.counts.x); probe += 1u) {
        let slot = (key.home + probe) & mask;
        if (sharc_keys[slot * 2u] == key.tag && sharc_keys[slot * 2u + 1u] == key.fingerprint) {
            return sharc_resolved[slot];
        }
    }
    return vec4f(0.0);
}
