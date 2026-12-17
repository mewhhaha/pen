// Pen's binary mesh. Version 2 groups matching bytes of fixed-size
// records before zlib compression. Counts and variable data stay in
// order so the full layout can be checked before undoing the transform.
import std;
import binary;
import math_ext;
import png;

const MESH_LIMIT: i64 = 256*1024*1024;
const MESH_ATTRIBUTES: u8 = 1;
const MESH_SHORT: u8 = 2;
const MESH_SKIN: u8 = 4;
const MESH_LODS: u8 = 8;
const MESH_INSTANCES: u8 = 16;
const MESH_TANGENTS: u8 = 32;
const MESH_MORPHS: u8 = 64;
const MESH_MESHLETS: u8 = 128;

struct MeshBlock {
    at: i64 = 0, count: i64 = 0, stride: i64 = 0,
}

struct MeshLayout {
    valid: bool = false,
    flags: u8 = 0,
    vertices: MeshBlock = MeshBlock {},
    tangents: MeshBlock = MeshBlock {},
    levels: i64 = 1,
    indices: MeshBlock[4] = [MeshBlock {};4],
    errors: f32[4] = [0.0;4],
    morphs: MeshBlock = MeshBlock {},
    skin: MeshBlock = MeshBlock {},
    rig: i64 = 0,
    instances: MeshBlock = MeshBlock {},
    clusters: MeshBlock = MeshBlock {},
    cluster_indices: MeshBlock = MeshBlock {},
    dag: MeshBlock = MeshBlock {},
    dag_indices: MeshBlock = MeshBlock {},
}

fn mesh_float(data: const u8[:], at: i64) -> f32 {
    return binary::f32_of_bits(binary::u32le(data,at));
}

fn mesh_block(cursor: i64&, end: i64, count: i64, stride: i64, part: MeshBlock&) -> bool {
    if cursor > end || count > (end-cursor)/stride { return false; }
    part = MeshBlock { cursor,count,stride };
    cursor += count*stride;
    return true;
}

fn mesh_layout(raw: const u8[:]) -> MeshLayout {
    let bad = MeshLayout {};
    if raw.len < 16 || raw[..4] != "PMSH" || raw[4] != 1 || raw[6] != 0 || raw[7] != 0 { return bad; }
    let flags = raw[5];
    if (flags&MESH_SKIN) != 0 && (flags&MESH_INSTANCES) != 0 { return bad; }
    if (flags&MESH_MESHLETS) != 0 && (flags&(MESH_SKIN|MESH_INSTANCES|MESH_MORPHS)) != 0 { return bad; }
    let count = binary::u32le(raw,8) as i64;
    let indices = binary::u32le(raw,12) as i64;
    let stride: i64 = if (flags&MESH_ATTRIBUTES) == 0 { 32 } else { 40 };
    let width: i64 = if (flags&MESH_SHORT) != 0 { 2 } else { 4 };
    var cursor: i64 = 16;
    var m = MeshLayout { flags: flags };
    if count == 0 || indices == 0 || indices%3 != 0 || !mesh_block(cursor,raw.len,count,stride,m.vertices) { return bad; }
    if (flags&MESH_TANGENTS) != 0 && !mesh_block(cursor,raw.len,count,16,m.tangents) { return bad; }
    if !mesh_block(cursor,raw.len,indices,width,m.indices[0]) { return bad; }
    if (flags&MESH_LODS) != 0 {
        if cursor+4 > raw.len { return bad; }
        let extra = binary::u32le(raw,cursor) as i64;
        let table = cursor+4;
        if extra > 3 || table+extra*8 > raw.len { return bad; }
        cursor = table+extra*8;
        m.levels += extra;
        for i in extra {
            let n = binary::u32le(raw,table+i*8) as i64;
            let error = mesh_float(raw,table+i*8+4);
            if n == 0 || n%3 != 0 || !is_finite_f32(error) || error < m.errors[i] ||
               !mesh_block(cursor,raw.len,n,width,m.indices[i+1]) { return bad; }
            m.errors[i+1] = error;
        }
    }
    if (flags&MESH_MORPHS) != 0 {
        if cursor+4 > raw.len { return bad; }
        let targets = binary::u32le(raw,cursor) as i64;
        cursor += 4;
        if targets < 1 || targets > 256 || !mesh_block(cursor,raw.len,count*targets,24,m.morphs) { return bad; }
    }
    if (flags&MESH_SKIN) != 0 {
        if !mesh_block(cursor,raw.len,count,24,m.skin) || cursor+12 > raw.len { return bad; }
        m.rig = cursor;
        cursor = raw.len;
    }
    if (flags&MESH_INSTANCES) != 0 {
        if cursor+28 > raw.len { return bad; }
        let n = binary::u32le(raw,cursor) as i64;
        cursor += 28;
        if !mesh_block(cursor,raw.len,n,80,m.instances) { return bad; }
    }
    if (flags&MESH_MESHLETS) != 0 && !mesh_cluster_layout(raw,cursor,width,m) { return bad; }
    m.valid = cursor == raw.len;
    return m;
}

// The native renderer caches the same block with 32-bit indices.
fn mesh_cluster_layout(raw: const u8[:], cursor: i64&, width: i64, m: MeshLayout&) -> bool {
    if cursor+4 > raw.len { return false; }
    let modes = binary::u32le(raw,cursor);
    if modes == 0 || modes > 3 { return false; }
    cursor += 4;
    if (modes&1) != 0 {
        if cursor+8 > raw.len { return false; }
        let n = binary::u32le(raw,cursor) as i64;
        let k = binary::u32le(raw,cursor+4) as i64;
        if n < 2 { return false; }
        cursor += 8;
        if !mesh_block(cursor,raw.len,n,64,m.clusters) || !mesh_block(cursor,raw.len,k,width,m.cluster_indices) { return false; }
    }
    if (modes&2) != 0 {
        if cursor+20 > raw.len { return false; }
        let n = binary::u32le(raw,cursor) as i64;
        let k = binary::u32le(raw,cursor+4) as i64;
        let levels = binary::u32le(raw,cursor+8);
        let leaves = binary::u32le(raw,cursor+12) as i64;
        let roots = binary::u32le(raw,cursor+16) as i64;
        if levels < 2 || n < 2 || leaves < 1 || leaves > n || roots < 1 || roots > n { return false; }
        cursor += 20;
        if !mesh_block(cursor,raw.len,n,112,m.dag) || !mesh_block(cursor,raw.len,k,width,m.dag_indices) { return false; }
    }
    return true;
}

fn mesh_transpose_block(raw: u8[:], part: MeshBlock, inverse: bool) {
    if part.count < 2 { return; }
    var scratch: u8[>..] = [];
    let records = raw[part.at..part.at+part.count*part.stride];
    scratch.append(records);
    for column in part.stride {
        let start = column*part.count;
        if inverse {
            for i in part.count { records[i*part.stride+column] = scratch[start+i]; }
        } else {
            for i in part.count { records[start+i] = scratch[i*part.stride+column]; }
        }
    }
}

fn mesh_transpose(raw: u8[:], m: const MeshLayout&, inverse: bool) {
    mesh_transpose_block(raw,m.vertices,inverse);
    mesh_transpose_block(raw,m.tangents,inverse);
    for i in m.levels { mesh_transpose_block(raw,m.indices[i],inverse); }
    mesh_transpose_block(raw,m.morphs,inverse);
    mesh_transpose_block(raw,m.skin,inverse);
    mesh_transpose_block(raw,m.instances,inverse);
    mesh_transpose_block(raw,m.clusters,inverse);
    mesh_transpose_block(raw,m.cluster_indices,inverse);
    mesh_transpose_block(raw,m.dag,inverse);
    mesh_transpose_block(raw,m.dag_indices,inverse);
}

fn mesh_clusters_valid(data: const u8[:], groups: MeshBlock, indices: MeshBlock, vertices: i64) -> bool {
    if groups.count == 0 { return true; }
    if indices.count%3 != 0 { return false; }
    for i in indices.count {
        let p = indices.at+i*indices.stride;
        let v = if indices.stride == 2 { binary::u16le(data,p) as u32 } else { binary::u32le(data,p) };
        if (v as i64) >= vertices { return false; }
    }
    let floats = (groups.stride-32)/4;
    for i in groups.count {
        let p = groups.at+i*groups.stride;
        for j in floats {
            let v = mesh_float(data,p+j*4);
            if !is_finite_f32(v) || ((j == 3 || j == 11 || j == 15) && v < 0.0) { return false; }
        }
        let counts = p+floats*4;
        let at = binary::u32le(data,counts) as i64;
        let n = binary::u32le(data,counts+4) as i64;
        let tris = binary::u32le(data,counts+12) as i64;
        if n != tris*3 || at+n > indices.count { return false; }
    }
    return true;
}

fn mesh_binary(raw: const u8[:], decoded: u8[>..]&) -> MeshLayout {
    let bad = MeshLayout {};
    if raw.len < 16 || raw[..4] != "PMSH" { return bad; }
    decoded.clear();
    if raw[4] == 1 { decoded.append(raw); }
    else {
        if raw[4] != 2 || raw[6] != 0 || raw[7] != 0 || binary::u32le(raw,12) != 0 { return bad; }
        let n = binary::u32le(raw,8) as i64;
        if n < 16 || n > MESH_LIMIT || !zlib_inflate(raw[16..],n,decoded) || decoded[5] != raw[5] { return bad; }
    }
    let layout = mesh_layout(decoded);
    if !layout.valid { return bad; }
    if raw[4] == 2 { mesh_transpose(decoded,layout,true); }
    let count = layout.vertices.count;
    if !mesh_clusters_valid(decoded,layout.clusters,layout.cluster_indices,count) ||
       !mesh_clusters_valid(decoded,layout.dag,layout.dag_indices,count) { return bad; }
    return layout;
}

fn mesh_recipe_json(raw: const u8[:], decoded: u8[>..]&) -> bool {
    if raw.len < 8 || raw[..4] != "PMRP" { return false; }
    let n = binary::u32le(raw,4) as i64;
    decoded.clear();
    return n >= 2 && n <= 64*1024*1024 && zlib_inflate(raw[8..],n,decoded) && decoded[0] == '{';
}
