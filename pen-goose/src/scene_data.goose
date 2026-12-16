// Buffers consumed by Pen's mesh shaders. The scene, light and draw
// layouts are shared by all language plugins and are independent of meshes.
import asset_data;
import std;
import binary;
import packets;
import math_ext;
import protocol;
import assets;

const SCENE_LANES: i64 = 92+20*MAX_CASCADES;
const DRAW_LANES: i64 = 44+4*MAX_DRAW_EXTRA+20+16;
// Round up each dynamic binding to WebGPU's portable 256-byte alignment.
const DRAW_STRIDE: i64 = ((DRAW_LANES+63)/64)*64;

// The renderer stores the combined camera matrix as f32. Round the
// product before inverting it so world positions reconstructed from
// depth agree with the matrix the shaders use for projection.
fn gpu_view_projection(proj: const Mat4&, view: const Mat4&) -> Mat4 {
    var clip = mat4_mul(proj,view);
    for &lane in clip.m { lane = (lane as! f32) as f64; }
    return clip;
}

fn write_matrix(out: f32[:], at: i64, mat: const Mat4&) {
    for i in 16 { out[at+i] = mat.m[i] as! f32; }
}

fn copy_lanes(out: f32[:], at: i64, values: const f32[:]) {
    for v,i in values { out[at+i] = v; }
}

fn camera_uniform(out: f32[:], packet: const f32[:], lay: const PacketLayout&, view_at: i64, light_at: i64) {
    copy_lanes(out,0,packet[view_at..view_at+16]);
    copy_lanes(out,16,packet[view_at+16..view_at+32]);
    for i in 3 {
        copy_lanes(out,32+i*4,packet[light_at+i*3..light_at+i*3+3]);
        copy_lanes(out,64+i*4,packet[HDR_SKY_ZENITH+i*3..HDR_SKY_ZENITH+i*3+3]);
    }
    let view = mat4_from_f32(packet,view_at);
    let inverse = mat4_inverse(view);
    for i in 3 { out[76+i] = inverse.m[12+i] as! f32; }
    out[79] = 1.0;
    let identity = mat4_identity();
    write_matrix(out,44,identity);
    let end = 84+20*MAX_CASCADES;
    var at = lay.extras_end+2;
    while at < packet.len {
        let n = packet[at+1] as! i64;
        if packet[at] == 65011.0 {
            for i in 4 {
                out[end+4+i] = if i < n && is_finite_f32(packet[at+2+i]) { packet[at+2+i] } else { 0.0 };
            }
        }
        at += 2+n;
    }
}

fn flat_ambient(out: f32[:], ambient: const f32[:]) {
    for i in 3 { out[i] = ambient[i]*(1.0/0.2820948); }
}

fn scene_uniform(out: f32[:], packet: const f32[:], lay: const PacketLayout&, shadows: bool, clock_s: f32) {
    camera_uniform(out,packet,lay,HDR_VIEW,HDR_AMBIENT);
    let n: i64 = if shadows && packet[HDR_SHADOW_TEXELS] > 0.0 { packet[HDR_CASCADE_COUNT] as! i64 } else { 0 };
    let texel: f32 = if packet[HDR_SHADOW_TEXELS] > 0.0 { 1.0/packet[HDR_SHADOW_TEXELS] } else { 1.0 };
    out[61] = texel;
    out[80] = n as f32;
    out[81] = 0.15;
    out[82] = packet[HDR_SHADOW_FILTER];
    if n > 0 && packet[HDR_PROJECTION+11] < -0.5 { out[83] = packet[HDR_SHADOW_CONTACT]; }
    let shadow_view = mat4_from_f32(packet,HDR_SHADOW_VIEW);
    let start = lay.lights_start + lay.lights_count*LIGHT_FLOATS;
    for i in n {
        let p = start+i*CASCADE_FLOATS;
        let proj = mat4_from_f32(packet,p+LANE_CASCADE_PROJECTION);
        let vp = mat4_mul(proj,shadow_view);
        write_matrix(out,84+i*16,vp);
        let at = 84+16*MAX_CASCADES+i*4;
        out[at] = texel;
        out[at+1] = packet[p+LANE_CASCADE_TEXEL];
        out[at+2] = packet[p+LANE_CASCADE_FAR];
        if proj.m[10] != 0.0 { out[at+3] = (1.0/abs_f64(proj.m[10])) as! f32; }
        if i+1 == n {
            write_matrix(out,44,vp);
            out[60] = 1.0;
            out[62] = packet[p+LANE_CASCADE_TEXEL]*1.5;
        }
    }
    let end = 84+20*MAX_CASCADES;
    out[end] = packet[HDR_SHADOW_SOFTNESS];
    out[end+1] = packet[HDR_SHADOW_CONTACT_LENGTH];
    out[end+2] = clock_s;
}

fn sky_uniform(out: f32[:], packet: const f32[:]) {
    for i in 9 { copy_lanes(out,i*4,packet[HDR_SKY_SH0+3*i..HDR_SKY_SH0+3*i+3]); }
    copy_lanes(out,36,packet[HDR_SKY_TINT..HDR_SKY_TINT+3]);
    var has_sky = false;
    for v in out[0..39] { if v != 0.0 { has_sky = true; break; } }
    if !has_sky { flat_ambient(out,packet[HDR_AMBIENT..HDR_AMBIENT+3]); }
    else { out[39] = 1.0; }
    out[40] = 5.0;
    out[41] = 5.0;
    out[60] = packet[HDR_PROJECTION+10];
    out[61] = packet[HDR_PROJECTION+14];
    let view = mat4_from_f32(packet,HDR_VIEW);
    let proj = mat4_from_f32(packet,HDR_PROJECTION);
    let vp = gpu_view_projection(proj,view);
    let inverse = mat4_inverse(vp);
    write_matrix(out,64,vp);
    write_matrix(out,80,inverse);
    write_matrix(out,96,vp);
}

// Rust Pen stores a field patch as binary16 with ties rounded away
// from zero. Keep the same rounding for normal and subnormal samples.
fn field_half(value: f32) -> u16 {
    let bits = binary::bits_of_f32(value);
    let sign = (bits >> 16) & 0x8000;
    let exponent = (((bits >> 23) & 255) as i64) - 112;
    let fraction = bits & 0x7fffff;
    if exponent >= 31 { return (sign | 0x7c00) as! u16; }
    if exponent > 0 {
        return (sign | (((exponent as! u32) << 10) + ((fraction+0x1000)>>13))) as! u16;
    }
    if exponent < -10 { return sign as! u16; }
    let small = (fraction | 0x800000) >> ((1-exponent) as! u32);
    return (sign | ((small+0x1000)>>13)) as! u16;
}

struct DrawTextures {
    albedo: u32 = 0,
    normal: u32 = 0,
    layer: u32 = 0,
    normal_mode: f32 = 0.0,
    layer_mode: f32 = 0.0,
    orm: f32 = 0.0,
    emissive: f32 = 0.0,
    tiles: f32 = 0.0,
    has_base: f32 = 0.0,
}

fn mesh_uniform(out: f32[:], m: const MaterialRec&, images: const DrawTextures&,
                model: const Mat4&, parameters: const f32[:], extra: const f32[:]) {
    write_matrix(out,0,model);
    let normal = mat4_normal(model);
    write_matrix(out,16,normal);
    out[32] = m.r as! f32;
    out[33] = m.g as! f32;
    out[34] = m.b as! f32;
    out[35] = m.a as! f32;
    out[36] = if m.lit { 1.0 } else { 0.0 };
    out[37] = m.cutoff;
    out[38] = images.normal_mode;
    out[39] = images.layer_mode;
    if parameters.len == 4 { copy_lanes(out,40,parameters); }
    else { copy_lanes(out,40,m.parameters); }
    copy_lanes(out,44,extra);
    let surface = 44+MAX_DRAW_EXTRA*4;
    copy_lanes(out,surface,m.surface);
    let maps = surface+20;
    copy_lanes(out,maps,m.maps);
    out[maps+6] = images.orm;
    out[maps+7] = images.emissive;
    out[maps+8] = images.tiles;
    out[maps+9] = images.has_base;
}

// The mesh's original UV and custom attributes occupy the first ten
// floats. Keep optional tangents, secondary UVs and colors at stable offsets.
// Split position, normal and UVs from tangent, UV1 and vertex color
// so the shared morph kernel can replace just the first vertex stream.
const MESH_STRIDE: i64 = 10;
fn mesh_vertices(assets: const AssetStore&, mesh: const MeshRec&, data: f32[>..]&) {
    data.resize(mesh.vert_count*MESH_STRIDE*2,0.0);
    let attr = if mesh.attributes >= 0 { mesh.attributes } else { mesh.uv1 };
    for i in mesh.vert_count {
        let p = i*MESH_STRIDE;
        let extra = (i+mesh.vert_count)*MESH_STRIDE;
        let pos = mesh.pos_start+i*3;
        let norm = mesh.norm_start+i*3;
        let uv = mesh.uv_start+i*2;
        for j in 3 { data[p+j] = assets.positions[pos+j]; }
        for j in 3 { data[p+3+j] = assets.normals[norm+j]; }
        for j in 2 { data[p+6+j] = assets.uvs[uv+j]; }
        if attr >= 0 { for j in 2 { data[p+8+j] = assets.attributes[attr+i*2+j]; } }
        if mesh.tangents >= 0 {
            for j in 4 { data[extra+j] = assets.attributes[mesh.tangents+i*4+j]; }
        }
        if mesh.uv1 >= 0 { for j in 2 { data[extra+4+j] = assets.attributes[mesh.uv1+i*2+j]; } }
        for j in 4 {
            data[extra+6+j] = if mesh.colors < 0 { 1.0 } else { assets.attributes[mesh.colors+i*4+j] };
        }
    }
}

fn mesh_skin(assets: const AssetStore&, mesh: const MeshRec&, data: u8[>..]&) -> bool {
    if mesh.joints < 0 || mesh.weights < 0 { return false; }
    for i in mesh.vert_count {
        for j in 4 {
            let joint = assets.attributes[mesh.joints+i*4+j];
            if joint < 0.0 || joint > 65535.0 { return false; }
            binary::write_u16le(data,joint as! u16);
        }
        for j in 4 { binary::write_f32le(data,assets.attributes[mesh.weights+i*4+j]); }
    }
    return true;
}
