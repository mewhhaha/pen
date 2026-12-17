// Mesh JSON has several large parallel arrays. Keep spans for top-level
// fields, then stream the channels into their final pools in vertex order.
// In particular, "positions" inside a morph is never the base mesh.
import std;
import json;
import protocol;
import math_ext;
import rig_json;
import instance_recipe;
import recipe_wire;
import gpu_wire;
import asset_data;

// The same scanner works for the optional, nested level/target records.
fn mesh_keys(r: json::Reader&, names: const u8[:][:], fields: StrSpan[:]) -> bool {
    var ok = true;
    json::each_member(r) {
        let start = r.pos;
        let marker = json::peek(r);
        json::skip(r);
        for name,i in names {
            if name == it {
                if fields[i].len != 0 { ok = false; }
                if marker != 'n' { fields[i] = StrSpan { start,r.pos-start }; }
                break;
            }
        }
    }
    return ok && r.error.len == 0;
}

fn mesh_field(raw: const u8[:], sp: StrSpan) -> const u8[:] {
    return raw[sp.start..sp.start+sp.len];
}

fn mesh_numbers(raw: const u8[:], data: f32[>..]&) -> bool {
    var r = json::reader(raw);
    json::each_element(r) { data.push(json::read_number(r) as! f32); }
    return json::finish(r);
}

fn mesh_indices(raw: const u8[:], data: u32[>..]&) -> bool {
    var r = json::reader(raw);
    let at = data.len;
    json::each_element(r) {
        let v = json::read_int(r);
        if v < 0 || v > 0xffffffff { json::fail(r,"invalid mesh index"); }
        else { data.push(v as! u32); }
    }
    return json::finish(r) && data.len > at && (data.len-at)%3 == 0;
}

fn mesh_channel(raw: const u8[:], count: i64, data: f32[>..]&, offset: i64&) -> bool {
    if raw.len == 0 { offset = -1; return true; }
    offset = data.len;
    return mesh_numbers(raw,data) && data.len-offset == count;
}

fn mesh_lods(raw: const u8[:], rec: MeshRec&, data: u32[>..]&) -> bool {
    var r = json::reader(raw);
    let names: const u8[:][2] = ["error","indices"];
    json::each_element(r) {
        var fields = [StrSpan {0,0};2];
        if rec.levels >= 4 || !mesh_keys(r,names,fields) { json::fail(r,"invalid LOD table"); }
        else {
            var value = json::reader(mesh_field(raw,fields[0]));
            let error = json::read_number(value) as! f32;
            let at = data.len;
            if !json::finish(value) || !is_finite_f32(error) || error < rec.lod_errors[rec.levels-1] ||
               !mesh_indices(mesh_field(raw,fields[1]),data) {
                json::fail(r,"invalid LOD");
            } else {
                rec.lod_errors[rec.levels] = error;
                rec.lod_counts[rec.levels] = data.len-at;
                rec.levels += 1;
            }
        }
    }
    return json::finish(r);
}

fn mesh_morph(raw: const u8[:], r: json::Reader&, rec: MeshRec&, data: f32[>..]&) -> bool {
    let names: const u8[:][2] = ["positions","normals"];
    var fields = [StrSpan {0,0};2];
    if rec.targets >= 256 || !mesh_keys(r,names,fields) { return false; }
    var positions: f32[>..] = [];
    var normals: f32[>..] = [];
    if !mesh_numbers(mesh_field(raw,fields[0]),positions) || positions.len != rec.vert_count*3 { return false; }
    if fields[1].len > 0 {
        if !mesh_numbers(mesh_field(raw,fields[1]),normals) || normals.len != positions.len { return false; }
    } else { normals.resize(positions.len,0.0); }
    if rec.targets == 0 { rec.morphs = data.len; }
    rec.targets += 1;
    for v in rec.vert_count {
        data.append(positions[v*3..v*3+3]);
        data.append(normals[v*3..v*3+3]);
    }
    return true;
}

fn mesh_instances(raw: const u8[:], rec: MeshRec&, data: f32[>..]&, native: bool) -> bool {
    let names: const u8[:][5] = ["data","min","max","scale","recipe"];
    var fields = [StrSpan {0,0};5];
    var r = json::reader(raw);
    if !mesh_keys(r,names,fields) || !json::finish(r) { return false; }
    var bounds: f32[>..] = [];
    if !mesh_numbers(mesh_field(raw,fields[1]),bounds) || bounds.len != 3 ||
       !mesh_numbers(mesh_field(raw,fields[2]),bounds) || bounds.len != 6 { return false; }
    for i in 6 { rec.bounds[i] = bounds[i]; }
    var scale: f32 = 1.0;
    if fields[3].len > 0 {
        var s = json::reader(mesh_field(raw,fields[3]));
        scale = json::read_number(s) as! f32;
        if !json::finish(s) || !is_finite_f32(scale) || scale <= 0.0 { return false; }
    }
    let start = data.len;
    if fields[0].len > 0 && !mesh_numbers(mesh_field(raw,fields[0]),data) { return false; }
    if fields[4].len > 0 {
        if data.len != start || scale != 1.0 { return false; }
        rec.recipe = true;
        let recipe = mesh_field(raw,fields[4]);
        if native && recipe.len <= G_CHUNK {
            if !request_instances(recipe,data) { return false; }
        } else if !generate_instances(recipe,data) { return false; }
    }
    if start == data.len || (data.len-start)%20 != 0 { return false; }
    if scale != 1.0 { for i in start..data.len { data[i] *= scale; } }
    rec.instances = start;
    rec.instance_count = (data.len-start)/20;
    return true;
}

fn read_mesh_json(raw: const u8[:], store: AssetStore&, mesh_idx: i64) {
    let names: const u8[:][17] = ["positions","normals","uvs","indices","attributes","tangents","joints","weights",
        "uvs1","colors","lods","morphs","skeleton","skin","clips","instances","precision"];
    var fields = [StrSpan {0,0};17];
    var r = json::reader(raw);
    if !mesh_keys(r,names,fields) || !json::finish(r) { return; }
    var rec = store.meshes[mesh_idx];
    rec.pos_start = store.positions.len;
    rec.idx_start = store.indices.len;
    if !mesh_numbers(mesh_field(raw,fields[0]),store.positions) ||
       !mesh_indices(mesh_field(raw,fields[3]),store.indices) { return; }
    rec.vert_count = (store.positions.len-rec.pos_start)/3;
    rec.idx_count = store.indices.len-rec.idx_start;
    rec.lod_counts[0] = rec.idx_count;
    let n = rec.vert_count;
    if n == 0 || !mesh_channel(mesh_field(raw,fields[1]),n*3,store.normals,rec.norm_start) ||
       !mesh_channel(mesh_field(raw,fields[2]),n*2,store.uvs,rec.uv_start) ||
       !mesh_channel(mesh_field(raw,fields[4]),n*2,store.attributes,rec.attributes) ||
       !mesh_channel(mesh_field(raw,fields[5]),n*4,store.attributes,rec.tangents) ||
       !mesh_channel(mesh_field(raw,fields[6]),n*4,store.attributes,rec.joints) ||
       !mesh_channel(mesh_field(raw,fields[7]),n*4,store.attributes,rec.weights) ||
       !mesh_channel(mesh_field(raw,fields[8]),n*2,store.attributes,rec.uv1) ||
       !mesh_channel(mesh_field(raw,fields[9]),n*4,store.attributes,rec.colors) { return; }
    if rec.norm_start < 0 || rec.uv_start < 0 { return; }
    if fields[10].len > 0 {
        rec.authored_lods = true;
        if !mesh_lods(mesh_field(raw,fields[10]),rec,store.indices) { return; }
    }
    if fields[11].len > 0 {
        let morphs = mesh_field(raw,fields[11]);
        var rr = json::reader(morphs);
        json::each_element(rr) {
            if !mesh_morph(morphs,rr,rec,store.attributes) { json::fail(rr,"invalid morph target"); }
        }
        if !json::finish(rr) { return; }
    }
    if fields[12].len > 0 || fields[13].len > 0 {
        if rec.joints < 0 || rec.weights < 0 { return; }
        rec.rig = store.rigs.len;
        for i in 3 {
            if !write_rig_array(mesh_field(raw,fields[12+i]),i,store.rigs) { return; }
        }
        rec.rig_bytes = store.rigs.len-rec.rig;
    }
    if fields[15].len > 0 && !mesh_instances(mesh_field(raw,fields[15]),rec,store.attributes,store.native_recipes) { return; }
    if fields[16].len > 0 {
        var prec = json::reader(mesh_field(raw,fields[16]));
        rec.precision = json::read_int(prec);
        if !json::finish(prec) || rec.precision < 16 || rec.precision > 23 { return; }
    }
    rec.loaded = true;
    store.meshes[mesh_idx] = rec;
}
