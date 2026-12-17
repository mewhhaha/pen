// The last (variable length) section of a skinned PMSH. Keep one
// representation for rigs from JSON, disk and the animation sampler.
import std;
import binary;
import mesh_format;
import math_ext;

fn rig_name(raw: const u8[:], at: i64&) -> bool {
    if at+2 > raw.len { return false; }
    let len = binary::u16le(raw,at) as i64;
    at += 2;
    if at+len > raw.len { return false; }
    let end = at+len;
    while at < end {
        let c = raw[at];
        at += 1;
        if c < 128 { continue; }
        if c < 194 || c > 244 { return false; }
        let more: i64 = if c < 224 { 1 } else if c < 240 { 2 } else { 3 };
        if more > end-at || (c == 224 && raw[at] < 160) || (c == 237 && raw[at] >= 160) ||
           (c == 240 && raw[at] < 144) || (c == 244 && raw[at] >= 144) { return false; }
        for _ in more {
            if (raw[at]&192) != 128 { return false; }
            at += 1;
        }
    }
    return true;
}

fn rig_values(raw: const u8[:], at: i64&, n: i64) -> bool {
    if n > (raw.len-at)/4 { return false; }
    for _ in n {
        if !is_finite_f32(mesh_float(raw,at)) { return false; }
        at += 4;
    }
    return true;
}

// The return value also bounds the joint indices in each skin record.
// A rig requires at least one joint, so zero always indicates failure.
fn rig_joints(raw: const u8[:]) -> i64 {
    if raw.len < 12 { return 0; }
    let nodes = binary::u32le(raw,0) as i64;
    if nodes == 0 || nodes > 1024 { return 0; }
    var at: i64 = 4;
    for i in nodes {
        if !rig_name(raw,at) || at+44 > raw.len { return 0; }
        let parent = binary::u32le(raw,at);
        if parent != 0xffffffff && (parent as i64) >= i { return 0; }
        at += 4;
        var rotation = false;
        for j in 4 { if mesh_float(raw,at+12+4*j) != 0.0 { rotation = true; } }
        if !rotation || !rig_values(raw,at,10) { return 0; }
    }
    if at+4 > raw.len { return 0; }
    let joints = binary::u32le(raw,at) as i64;
    at += 4;
    if joints == 0 || joints > 1024 || joints*68+4 > raw.len-at { return 0; }
    for _ in joints {
        if (binary::u32le(raw,at) as i64) >= nodes { return 0; }
        at += 4;
        if !rig_values(raw,at,16) { return 0; }
    }
    let clips = binary::u32le(raw,at) as i64;
    at += 4;
    for _ in clips {
        if !rig_name(raw,at) || at+8 > raw.len { return 0; }
        let duration = mesh_float(raw,at);
        if !is_finite_f32(duration) || duration < 0.0 { return 0; }
        let channels = binary::u32le(raw,at+4) as i64;
        at += 8;
        for _ in channels {
            if at+12 > raw.len || (binary::u32le(raw,at) as i64) >= nodes { return 0; }
            let path = raw[at+4];
            let interp = raw[at+5];
            let keys = binary::u32le(raw,at+8) as i64;
            if path > 3 || interp > 2 || keys == 0 { return 0; }
            var width: i64 = if path == 1 { 4 } else { 3 };
            if path == 3 { width = binary::u16le(raw,at+6) as i64; }
            if width == 0 { return 0; }
            if interp == 2 { width *= 3; }
            at += 12;
            if keys > (raw.len-at)/4 { return 0; }
            var last: f32 = 0.0;
            for _ in keys {
                let t = mesh_float(raw,at);
                if !is_finite_f32(t) || t < last { return 0; }
                last = t;
                at += 4;
            }
            if !rig_values(raw,at,keys*width) { return 0; }
        }
    }
    return if at == raw.len { joints } else { 0 };
}
