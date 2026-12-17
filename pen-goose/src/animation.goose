// Sample the validated PMSH rig shared by packed and JSON meshes. Clip
// offsets point into the asset for this call only. The resulting matrices
// are owned by the renderer and can be copied to either device.
import std;
import math;
import binary;
import math_ext;
import mesh_format;

struct PoseLayer {
    clip: i64,
    time: f32,
    weight: f32,
}

struct RigChannel {
    node: i64,
    path: u8,
    mode: u8,
    width: i64,
    keys: i64,
    times: i64,
    values: i64,
    end: i64,
}

fn after_name(raw: const u8[:], at: i64) -> i64 {
    return at+2+(binary::u16le(raw,at) as i64);
}

fn rig_joint_count(raw: const u8[:]) -> i64 {
    var at: i64 = 4;
    for _ in binary::u32le(raw,0) as i64 { at = after_name(raw,at)+44; }
    return binary::u32le(raw,at) as i64;
}

fn animation_channel(raw: const u8[:], at: i64) -> RigChannel {
    let path = raw[at+4];
    let mode = raw[at+5];
    let count = binary::u32le(raw,at+8) as i64;
    let width: i64 = if path == 3 { binary::u16le(raw,at+6) as i64 } else if path == 1 { 4 } else { 3 };
    let begin = at+12+4*count;
    let stride: i64 = if mode == 2 { 3*width } else { width };
    return RigChannel { node: binary::u32le(raw,at) as i64, path: path, mode: mode,
                        width: width, keys: count, times: at+12, values: begin, end: begin+4*count*stride };
}

fn normalize_rotation(q: f64[:]) {
    var sum = 0.0;
    for j in 4 { sum += q[j]*q[j]; }
    if sum < 1.0e-24 || !is_finite_f64(sum) {
        for j in 3 { q[j] = 0.0; }
        q[3] = 1.0;
        return;
    }
    let length = sqrt(sum);
    for j in 4 { q[j] /= length; }
}

fn rig_rotation(raw: const u8[:], a: i64, b: i64, fraction: f64, out: f64[:]) {
    var dot = 0.0;
    for i in 4 { dot += (mesh_float(raw,a+4*i) as f64)*(mesh_float(raw,b+4*i) as f64); }
    let cosine = abs_f64(dot);
    var from = 1.0-fraction;
    var to = fraction;
    if cosine <= 0.9995 {
        let sine = sqrt(1.0-cosine*cosine);
        let angle = atan2_pure(sine,cosine);
        from = sin_pure(from*angle)/sine;
        to = sin_pure(to*angle)/sine;
    }
    if dot < 0.0 { to = -to; }
    for i in 4 {
        out[i] = (mesh_float(raw,a+4*i) as f64)*from + (mesh_float(raw,b+4*i) as f64)*to;
    }
}

fn sample_channel(raw: const u8[:], c: const RigChannel&, time: f64, out: f64[:]) {
    // Upper bound selects the last key when several share a timestamp.
    var lo: i64 = 0;
    var hi = c.keys;
    while lo < hi {
        let i = (lo+hi)/2;
        if (mesh_float(raw,c.times+4*i) as f64) <= time { lo = i+1; }
        else { hi = i; }
    }
    let width = min(c.width,out.len);
    let tangent: i64 = if c.mode == 2 { 4*c.width } else { 0 };
    let stride = 4*c.width+2*tangent;
    let a = c.values+max(0,lo-1)*stride+tangent;
    if lo == 0 || lo == c.keys || c.mode == 1 {
        for i in width { out[i] = mesh_float(raw,a+i*4); }
        return;
    }
    let b = a+stride;
    let t0 = mesh_float(raw,c.times+(lo-1)*4) as f64;
    let span = (mesh_float(raw,c.times+lo*4) as f64)-t0;
    let f = if span > 0.0 { clamp_f64((time-t0)/span,0.0,1.0) } else { 0.0 };
    if c.mode == 0 && c.path == 1 { rig_rotation(raw,a,b,f,out); return; }
    for i in width {
        let left = mesh_float(raw,a+4*i) as f64;
        let right = mesh_float(raw,b+4*i) as f64;
        if c.mode == 0 { out[i] = left+(right-left)*f; }
        else {
            let f2 = f*f;
            let f3 = f2*f;
            let exit_tangent = mesh_float(raw,a+tangent+4*i) as f64;
            let entry_tangent = mesh_float(raw,b-tangent+4*i) as f64;
            out[i] = (2.0*f3-3.0*f2+1.0)*left+(f3-2.0*f2+f)*span*exit_tangent+
                     (-2.0*f3+3.0*f2)*right+(f3-f2)*span*entry_tangent;
        }
    }
}

fn sample_pose(raw: const u8[:], clip: i64, seconds: f32, pose: f32[:]) {
    let duration = mesh_float(raw,clip) as f64;
    var time = 0.0;
    if duration > 0.0 {
        time = (seconds as f64)-floor((seconds as f64)/duration)*duration;
    }
    var at = clip+8;
    for _ in binary::u32le(raw,clip+4) as i64 {
        let channel = animation_channel(raw,at);
        at = channel.end;
        if channel.path == 3 { continue; }
        let base = channel.node*10;
        let offset = if channel.path == 0 { base } else if channel.path == 1 { base+3 } else { base+7 };
        var value: f64[4] = [0.0;4];
        sample_channel(raw,channel,time,value);
        if channel.path == 1 { normalize_rotation(value); }
        for i in channel.width { pose[offset+i] = value[i] as f32; }
    }
}

fn local_matrix(transform: const f32[:]) -> Mat4 {
    let x = transform[3] as f64;
    let y = transform[4] as f64;
    let z = transform[5] as f64;
    let w = transform[6] as f64;
    let a = transform[7] as f64;
    let b = transform[8] as f64;
    let c = transform[9] as f64;
    return Mat4 { m: [
        (1.0-2.0*(y*y+z*z))*a, 2.0*(x*y+w*z)*a, 2.0*(x*z-w*y)*a, 0.0,
        2.0*(x*y-w*z)*b, (1.0-2.0*(x*x+z*z))*b, 2.0*(y*z+w*x)*b, 0.0,
        2.0*(x*z+w*y)*c, 2.0*(y*z-w*x)*c, (1.0-2.0*(x*x+y*y))*c, 0.0,
        transform[0],transform[1],transform[2],1.0
    ] };
}

fn blend_pose(raw: const u8[:], clips: const i64[:], layers: const PoseLayer[:], pose: f32[:]) {
    var total = 0.0;
    var active: i64 = 0;
    var single: i64 = 0;
    for layer,i in layers {
        if layer.clip < 0 || layer.clip >= clips.len || layer.weight <= 0.0 { continue; }
        total += layer.weight as f64;
        active += 1;
        single = i;
    }
    if active == 0 { return; }
    if active == 1 { sample_pose(raw,clips[layers[single].clip],layers[single].time,pose); return; }
    var result: f64[>..] = [];
    result.resize(pose.len,0.0);
    var values: f32[>..] = [];
    for layer in layers {
        if layer.clip < 0 || layer.clip >= clips.len || layer.weight <= 0.0 { continue; }
        values.clear();
        values.append(pose);
        sample_pose(raw,clips[layer.clip],layer.time,values);
        let weight = (layer.weight as f64)/total;
        for i in pose.len/10 {
            let offset = i*10;
            var dot = 0.0;
            for k in 3..7 { dot += result[offset+k]*(values[offset+k] as f64); }
            // Align quaternion signs to avoid cancellation across layers.
            for k in 10 {
                let w = if k >= 3 && k < 7 && dot < 0.0 { -weight } else { weight };
                result[offset+k] += w*(values[offset+k] as f64);
            }
        }
    }
    for i in pose.len/10 { normalize_rotation(result[10*i+3..10*i+7]); }
    for v,i in result { pose[i] = v as f32; }
}

fn animation_palette(raw: const u8[:], layers: const PoseLayer[:], out: f32[:]) {
    let n = binary::u32le(raw,0) as i64;
    var pose: f32[>..] = [];
    var parents: u32[>..] = [];
    var at: i64 = 4;
    for _ in n {
        at = after_name(raw,at);
        parents.push(binary::u32le(raw,at));
        for j in 10 { pose.push(mesh_float(raw,at+4+4*j)); }
        at += 44;
    }
    let joints = binary::u32le(raw,at) as i64;
    let binding = at+4;
    at = binding+joints*68;
    var clips: i64[>..] = [];
    let count = binary::u32le(raw,at) as i64;
    at += 4;
    for _ in count {
        at = after_name(raw,at);
        clips.push(at);
        let channels = binary::u32le(raw,at+4) as i64;
        at += 8;
        for _ in channels {
            let channel = animation_channel(raw,at);
            at = channel.end;
        }
    }
    blend_pose(raw,clips,layers,pose);
    var world: Mat4[>..] = [];
    for i in n {
        var local = local_matrix(pose[10*i..10*i+10]);
        if parents[i] != 0xffffffff { local = mat4_mul(world[parents[i] as i64],local); }
        world.push(local);
    }
    for i in joints {
        let base = binding+i*68;
        let index = binary::u32le(raw,base) as i64;
        var inverse = Mat4 { m: [0.0;16] };
        for j in 16 { inverse.m[j] = mesh_float(raw,base+4+j*4); }
        let bone = mat4_mul(world[index],inverse);
        for j in 16 { out[16*i+j] = bone.m[j] as f32; }
    }
}
