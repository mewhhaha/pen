// Write Pen's on-disk representation from the same checked channels that
// the two players use. Existing packed files retain baked acceleration data.
import std;
import binary;
import asset_data;
import geometry;
import mesh_format;
import meshlets;
import mesh_simplify;
import mesh_hierarchy;
import mesh_collapse;
import math_ext;
import deflate;

fn mesh_round(value: f32, bits: i64) -> f32 {
    let raw = binary::bits_of_f32(value);
    let shift = (23-bits) as! u32;
    let mask: u32 = (1<<shift)-1;
    let low = raw&mask;
    let half = (mask+1)>>1;
    var rounded = raw&(~mask);
    if low > half || (low == half && ((raw>>shift)&1) != 0) { rounded += mask+1; }
    let v = binary::f32_of_bits(rounded);
    return if is_finite_f32(v) { v } else { value };
}

fn mesh_quantize(store: AssetStore&, rec: const MeshRec&) {
    if rec.precision == 0 || rec.precision == 23 || rec.recipe { return; }
    let p = store.positions[rec.pos_start..rec.pos_start+rec.vert_count*3];
    let n = store.normals[rec.norm_start..rec.norm_start+rec.vert_count*3];
    var lo = [p[0],p[1],p[2]];
    var hi = lo;
    for i in rec.vert_count {
        for j in 3 {
            let v = p[i*3+j];
            if v < lo[j] { lo[j] = v; }
            if v > hi[j] { hi[j] = v; }
        }
    }
    for i in rec.vert_count {
        let start = i*3;
        var normal: f32[3] = [0.0;3];
        var length: f64 = 0.0;
        for j in 3 {
            let v = p[start+j];
            if v != lo[j] && v != hi[j] {
                let x = mesh_round(v,rec.precision);
                p[start+j] = if x < lo[j] { lo[j] } else if x > hi[j] { hi[j] } else { x };
            }
            normal[j] = mesh_round(n[start+j],rec.precision);
            length += (normal[j] as f64)*(normal[j] as f64);
        }
        if length >= 1e-16 { for j in 3 { n[start+j] = normal[j]; } }
    }
}

fn mesh_write_indices(indices: const u32[:], flags: u8, out: u8[>..]&) {
    if (flags&MESH_SHORT) != 0 {
        for index in indices { binary::write_u16le(out,index as! u16); }
    } else { out.append(bytes_of(indices)); }
}

// Axis-aligned grids often rely on vertex displacement. Keep their
// original topology even when a rest-pose simplifier sees a flat plane.
fn mesh_extent(points: const f32[:]) -> f32 {
    var largest: f32 = 0.0;
    var smallest: f32 = 0.0;
    for j in 3 {
        var low = points[j];
        var high = low;
        for i in points.len/3 {
            low = min(low,points[3*i+j]);
            high = max(high,points[3*i+j]);
        }
        let size = high-low;
        if j == 0 || size < smallest { smallest = size; }
        largest = max(largest,size);
    }
    if smallest <= largest*1.0e-5 || !is_finite_f32(largest) { return 0.0; }
    return largest;
}

fn bake_hierarchy(tree: Hierarchy&, points: const f32[:], indices: const u32[:],
                  descriptors: const u8[:], packed: const u32[:]) -> bool {
    if indices.len < 768*3 { return false; }
    var clean: u32[>..] = [];
    var filtered = false;
    for i in indices.len/3 {
        let t = indices[i*3..i*3+3];
        let normal = face_normal(points,t[0],t[1],t[2]);
        if normal.x == 0.0 && normal.y == 0.0 && normal.z == 0.0 {
            if !filtered { clean.append(indices[..i*3]); filtered = true; }
        } else if filtered { clean.append(t); }
    }
    if !filtered { return build_hierarchy(tree,points,descriptors,packed); }
    if clean.len < 768*3 { return false; }
    var leaves: u8[>..] = [];
    var tris: u32[>..] = [];
    build_meshlets(points,clean,leaves,tris);
    return build_hierarchy(tree,points,leaves,tris);
}

fn mesh_bake(points: const f32[:], indices: const u32[:], flags: u8, want_dag: bool, out: u8[>..]&) {
    var descriptors: u8[>..] = [];
    var packed: u32[>..] = [];
    build_meshlets(points,indices,descriptors,packed);
    if descriptors.len <= 64 { return; }
    var tree = Hierarchy {};
    let dag = want_dag && bake_hierarchy(tree,points,indices,descriptors,packed);
    binary::write_u32le(out,if dag { 3 } else { 1 });
    binary::write_u32le(out,(descriptors.len/64) as u32);
    binary::write_u32le(out,packed.len as u32);
    out.append(descriptors);
    mesh_write_indices(packed,flags,out);
    if dag {
        binary::write_u32le(out,tree.nodes.len as u32);
        binary::write_u32le(out,tree.indices.len as u32);
        binary::write_u32le(out,tree.levels);
        binary::write_u32le(out,tree.leaves);
        binary::write_u32le(out,tree.roots);
        out.append(bytes_of(tree.nodes[..]));
        mesh_write_indices(tree.indices,flags,out);
    }
}

fn mesh_raw(store: const AssetStore&, rec: const MeshRec&, out: u8[>..]&) {
    let n = rec.vert_count;
    let attrs = store.attributes[..];
    var flags: u8 = 0;
    if n <= 65536 { flags |= MESH_SHORT; }
    if rec.attributes >= 0 {
        for v in attrs[rec.attributes..rec.attributes+n*2] {
            if v != 0.0 { flags |= MESH_ATTRIBUTES; break; }
        }
    }
    if rec.levels > 1 { flags |= MESH_LODS; }
    if rec.joints >= 0 { flags |= MESH_SKIN; }
    if rec.tangents >= 0 { flags |= MESH_TANGENTS; }
    if rec.targets > 0 { flags |= MESH_MORPHS; }
    if rec.instance_count > 0 { flags |= MESH_INSTANCES; }
    out.append("PMSH");
    out.push(1);
    out.push(flags);
    binary::write_u16le(out,0);
    binary::write_u32le(out,n as! u32);
    binary::write_u32le(out,rec.idx_count as! u32);
    for i in n {
        for j in 3 { binary::write_f32le(out,store.positions[rec.pos_start+i*3+j]); }
        for j in 3 { binary::write_f32le(out,store.normals[rec.norm_start+i*3+j]); }
        for j in 2 { binary::write_f32le(out,store.uvs[rec.uv_start+i*2+j]); }
        if (flags&MESH_ATTRIBUTES) != 0 {
            for j in 2 { binary::write_f32le(out,attrs[rec.attributes+i*2+j]); }
        }
    }
    if rec.tangents >= 0 { out.append(bytes_of(attrs[rec.tangents..rec.tangents+n*4])); }
    var cursor = rec.idx_start;
    mesh_write_indices(store.indices[cursor..cursor+rec.idx_count],flags,out);
    cursor += rec.idx_count;
    if rec.levels > 1 {
        binary::write_u32le(out,(rec.levels-1) as! u32);
        for i in 1..rec.levels {
            binary::write_u32le(out,rec.lod_counts[i] as! u32);
            binary::write_f32le(out,rec.lod_errors[i]);
        }
        for i in 1..rec.levels {
            let end = cursor+rec.lod_counts[i];
            mesh_write_indices(store.indices[cursor..end],flags,out);
            cursor = end;
        }
    }
    if rec.targets > 0 {
        binary::write_u32le(out,rec.targets as! u32);
        out.append(bytes_of(attrs[rec.morphs..rec.morphs+rec.targets*n*6]));
    }
    if rec.joints >= 0 {
        for i in n {
            for j in 4 { binary::write_u16le(out,attrs[rec.joints+i*4+j] as! u16); }
            for j in 4 { binary::write_f32le(out,attrs[rec.weights+i*4+j]); }
        }
        out.append(store.rigs[rec.rig..rec.rig+rec.rig_bytes]);
    }
    if rec.instance_count > 0 {
        binary::write_u32le(out,rec.instance_count as! u32);
        for v in rec.bounds { binary::write_f32le(out,v); }
        out.append(bytes_of(attrs[rec.instances..rec.instances+rec.instance_count*20]));
    }
}

fn mesh_pack(source: const u8[:], packed: u8[>..]&) -> bool {
    var store = AssetStore {};
    reset_geometry(store,1);
    if !read_mesh(source,store,0) { return false; }
    var rec = store.meshes[0];
    packed.clear();
    if source.len >= 4 && (source[..4] == "PMSH" || source[..4] == "PMRP") {
        packed.append(source);
        return true;
    }
    // The compressed JSON envelope also keeps secondary UVs and vertex
    // colors intact. Neither has a dedicated field in PMSH v1/v2.
    if rec.recipe || rec.uv1 >= 0 || rec.colors >= 0 {
        let text = trim(source);
        if text.len > 64*1024*1024 { packed.append(text); return true; }
        packed.append("PMRP");
        binary::write_u32le(packed,text.len as! u32);
        zlib_deflate(text,packed);
        return true;
    }
    mesh_quantize(store,rec);
    let extent = mesh_extent(store.positions);
    if extent > 0.0 && rec.instance_count == 0 && !rec.authored_lods && rec.levels == 1 && rec.idx_count >= 768 {
        generate_lods(store.positions,extent,store.indices,rec);
    }
    var raw: u8[>..] = [];
    mesh_raw(store,rec,raw);
    if rec.joints < 0 && rec.targets == 0 && rec.instance_count == 0 && rec.idx_count >= 384 &&
       extent > 0.0 {
        let start = raw.len;
        mesh_bake(store.positions,store.indices[..rec.idx_count],raw[5],true,raw);
        if raw.len > start { raw[5] |= MESH_MESHLETS; }
    }
    if raw.len > MESH_LIMIT { packed.append(raw); return true; }
    let layout = mesh_layout(raw);
    if !layout.valid { return false; }
    mesh_transpose(raw,layout,false);
    packed.append("PMSH");
    packed.push(2);
    packed.push(layout.flags);
    binary::write_u16le(packed,0);
    binary::write_u32le(packed,raw.len as! u32);
    binary::write_u32le(packed,0);
    zlib_deflate(raw,packed);
    if packed.len >= raw.len {
        mesh_transpose(raw,layout,true);
        packed.clear();
        packed.append(raw);
    }
    return true;
}
