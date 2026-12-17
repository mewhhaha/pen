// Mesh storage shared by the software and GPU renderers and the asset packer.
// Offsets stay valid as additional meshes arrive.
import asset_data;
import std;
import binary;
import math_ext;
import mesh_format;
import mesh_json;
import rig;
import protocol;

fn reset_geometry(store: AssetStore&, count: i64) {
    store.positions.clear();
    store.normals.clear();
    store.uvs.clear();
    store.attributes.clear();
    store.indices.clear();
    store.rigs.clear();
    store.clusters.clear();
    store.meshes.clear();
    store.solid_base = count;
    store.solid_source.clear();
    store.solid_materials.clear();
    store.solid_revision += 1;
    for _ in count {
        store.meshes.push(MeshRec {
            pos_start: 0, vert_count: 0,
            norm_start: 0,
            uv_start: 0,
            idx_start: 0, idx_count: 0,
            loaded: false, attempted: false,
        });
    }
}

fn binary_channel(raw: const u8[:], part: MeshBlock, offset: i64, width: i64, data: f32[>..]&) -> i64 {
    if part.count == 0 { return -1; }
    let start = data.len;
    for i in part.count {
        let p = part.at+i*part.stride+offset;
        for j in width { data.push(mesh_float(raw,p+j*4)); }
    }
    return start;
}

fn read_clusters(raw: const u8[:], descriptors: MeshBlock, indices: MeshBlock, data: u8[>..]&) -> ClusterRange {
    if descriptors.count == 0 || indices.count == 0 { return ClusterRange {}; }
    var group = ClusterRange { descriptors: data.len, count: descriptors.count, size: indices.count*4 };
    data.append(raw[descriptors.at..descriptors.at+descriptors.count*descriptors.stride]);
    group.indices = data.len;
    if indices.stride == 4 { data.append(raw[indices.at..indices.at+group.size]); }
    else {
        for i in indices.count { binary::write_u32le(data,binary::u16le(raw,indices.at+2*i) as u32); }
    }
    return group;
}

fn read_mesh_binary(raw: const u8[:], store: AssetStore&, mesh_idx: i64) {
    var data: u8[>..] = [];
    let m = mesh_binary(raw,data);
    if !m.valid { return; }
    var rec = store.meshes[mesh_idx];
    rec.vert_count = m.vertices.count;
    rec.pos_start = binary_channel(data,m.vertices,0,3,store.positions);
    rec.norm_start = binary_channel(data,m.vertices,12,3,store.normals);
    rec.uv_start = binary_channel(data,m.vertices,24,2,store.uvs);
    if m.vertices.stride == 40 {
        rec.attributes = binary_channel(data,m.vertices,32,2,store.attributes);
    }
    rec.tangents = binary_channel(data,m.tangents,0,4,store.attributes);
    rec.idx_start = store.indices.len;
    rec.idx_count = m.indices[0].count;
    rec.levels = m.levels;
    rec.lod_errors = m.errors;
    for i in m.levels {
        let part = m.indices[i];
        rec.lod_counts[i] = part.count;
        for j in part.count {
            let at = part.at+j*part.stride;
            let index = if part.stride == 2 { binary::u16le(data,at) as u32 } else { binary::u32le(data,at) };
            store.indices.push(index);
        }
    }
    rec.targets = m.morphs.count/rec.vert_count;
    rec.morphs = binary_channel(data,m.morphs,0,6,store.attributes);
    if m.skin.count > 0 {
        rec.joints = store.attributes.len;
        for i in rec.vert_count {
            for j in 4 { store.attributes.push(binary::u16le(data,m.skin.at+i*24+j*2) as f32); }
        }
        rec.weights = binary_channel(data,m.skin,8,4,store.attributes);
        rec.rig = store.rigs.len;
        rec.rig_bytes = data.len-m.rig;
        store.rigs.append(data[m.rig..]);
    }
    if (m.flags&MESH_INSTANCES) != 0 {
        if m.instances.count == 0 { return; }
        rec.instances = binary_channel(data,m.instances,0,20,store.attributes);
        rec.instance_count = m.instances.count;
        for j in 6 { rec.bounds[j] = mesh_float(data,m.instances.at-24+j*4); }
    }
    rec.clusters[0] = read_clusters(data,m.clusters,m.cluster_indices,store.clusters);
    rec.clusters[1] = read_clusters(data,m.dag,m.dag_indices,store.clusters);
    rec.loaded = true;
    store.meshes[mesh_idx] = rec;
}

fn mesh_complete(store: AssetStore&, rec: const MeshRec&, first_attr: i64) -> bool {
    if !rec.loaded || rec.vert_count == 0 || rec.idx_count == 0 || rec.idx_count%3 != 0 ||
       store.positions.len-rec.pos_start != rec.vert_count*3 || !all_f32_finite(store.positions[rec.pos_start..]) ||
       !all_f32_finite(store.attributes[first_attr..]) { return false; }
    if !all_f32_finite(store.normals[rec.norm_start..]) { return false; }
    for i in rec.vert_count {
        let p = rec.norm_start+i*3;
        let x = store.normals[p] as f64;
        let y = store.normals[p+1] as f64;
        let z = store.normals[p+2] as f64;
        if x*x+y*y+z*z < 1e-16 { return false; }
    }
    if !all_f32_finite(store.uvs[rec.uv_start..]) { return false; }
    for index in store.indices[rec.idx_start..] {
        if (index as i64) >= rec.vert_count { return false; }
    }
    if rec.instance_count > 0 {
        if rec.joints >= 0 || !all_f32_finite(rec.bounds) { return false; }
        for axis in 3 { if rec.bounds[axis] > rec.bounds[axis+3] { return false; } }
    }
    if (rec.joints >= 0) != (rec.weights >= 0) { return false; }
    if rec.joints >= 0 {
        if rec.rig < 0 { return false; }
        let joints = rig_joints(store.rigs[rec.rig..rec.rig+rec.rig_bytes]);
        if joints == 0 { return false; }
        for i in rec.vert_count {
            var sum: f32 = 0.0;
            for k in 4 {
                let j = store.attributes[rec.joints+i*4+k];
                let w = store.attributes[rec.weights+i*4+k];
                if j < 0.0 || j >= (joints as f32) || (j as i64) as f32 != j || w < 0.0 { return false; }
                sum += w;
            }
            if sum <= 0.0 || !is_finite_f32(sum) { return false; }
            if abs(sum-1.0) > 0.00001 {
                for k in 4 { store.attributes[rec.weights+i*4+k] /= sum; }
            }
        }
    }
    return true;
}

fn read_mesh(raw: const u8[:], store: AssetStore&, mesh_idx: i64) -> bool {
    let before = store.meshes[mesh_idx];
    let pos = store.positions.len;
    let norm = store.normals.len;
    let uv = store.uvs.len;
    let attrs = store.attributes.len;
    let idx = store.indices.len;
    let rig_at = store.rigs.len;
    let groups = store.clusters.len;
    if raw.len >= 4 && raw[..4] == "PMSH" {
        read_mesh_binary(raw,store,mesh_idx);
    } else if raw.len >= 4 && raw[..4] == "PMRP" {
        var recipe: u8[>..] = [];
        if mesh_recipe_json(raw,recipe) { read_mesh_json(recipe,store,mesh_idx); }
    } else {
        read_mesh_json(raw,store,mesh_idx);
    }
    let rec = store.meshes[mesh_idx];
    if mesh_complete(store,rec,attrs) { return true; }
    store.meshes[mesh_idx] = before;
    store.positions.resize(pos,0.0);
    store.normals.resize(norm,0.0);
    store.uvs.resize(uv,0.0);
    store.attributes.resize(attrs,0.0);
    store.indices.resize(idx,0);
    store.rigs.resize(rig_at,0);
    store.clusters.resize(groups,0);
    return false;
}
