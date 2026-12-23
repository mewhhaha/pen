// Input and geometry for the headless lightmap baker.
import std;
import os;
import math;
import json;
import json_parse;
import text_util;
import assets;
import asset_data;
import ray_scene;
import lightmap_uv;

root struct BakeScene {
    width: i64 = 256, height: i64 = 256, samples: i64 = 64, bounces: i64 = 2, gutter: i64 = 2,
    sky: f32[16] = [0.4,0.8,0.45,0.02, 3.0,2.9,2.7,0.005, 0.15,0.25,0.5,100.0, 0.35,0.42,0.55,0.0],
    items: RayItem[>..] = [], objects: RayObject[>..] = [],
    nodes: f32[>..] = [], triangles: f32[>..] = [], targets: BakeTriangle[>..] = [],
}

fn bake_number(node: json::Node?, key: const u8[:], out: f32&) -> bool {
    let v = json::member(node,key);
    if !v { return true; }
    let x,ok = json::as_f64(v);
    if !ok || abs(x) > 3.4028234e38 { return false; }
    out = x as! f32;
    return true;
}

fn bake_count(node: json::Node?, key: const u8[:], out: i64&) -> bool {
    let v = json::member(node,key);
    if !v { return true; }
    let x,ok = json::as_i64(v);
    if !ok || x < 0 || x > 4294967295 { return false; }
    out = x;
    return true;
}

fn bake_vector(node: json::Node?, out: f32[:]) -> bool {
    guard node else { return true; }
    if !json_is_arr(node) { return false; }
    var item .= node.first;
    var at: i64 = 0;
    while item {
        let v,ok = json::as_f64(item);
        if !ok || at >= out.len || abs(v) > 3.4028234e38 { return false; }
        out[at] = v as! f32;
        at += 1;
        item .= item.next;
    }
    return at == out.len;
}

fn bake_vectors(node: json::Node?, width: i64, data: f32[>..]&) -> bool {
    guard node else { return true; }
    if !json_is_arr(node) { return false; }
    var item .= node.first;
    // Both the bake-job arrays of vectors and Pen's flat mesh assets.
    if item && !json_is_arr(item) {
        return json_read_f32_array(node,data) && data.len%width == 0;
    }
    while item {
        let at = data.len;
        data.resize(at+width,0.0);
        if !bake_vector(item,data[at..]) { return false; }
        item .= item.next;
    }
    return true;
}

fn bake_mesh(file: const u8[:], pos: f32[>..]&, normals: f32[>..]&, uv: f32[>..]&, indices: i64[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(file,raw) { write_stderr(str("cannot read mesh ",file,"\n")); return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    guard root else { return false; }
    if !bake_vectors(json::member(root,"positions"),3,pos) ||
       !bake_vectors(json::member(root,"normals"),3,normals) ||
       !bake_vectors(json::member(root,"uvs1"),2,uv) { return false; }
    let list = json::member(root,"indices");
    if list {
        if !json_is_arr(list) { return false; }
        var item .= list.first;
        while item {
            let n,ok = json::as_i64(item);
            if !ok || n < 0 || n > 4294967295 { return false; }
            indices.push(n);
            item .= item.next;
        }
    }
    return true;
}

fn bake_face(t: BakeTriangle&) {
    var a: f32[3] = [0.0;3];
    var b: f32[3] = [0.0;3];
    for i in 3 { a[i] = t.pos[i+3]-t.pos[i]; b[i] = t.pos[i+6]-t.pos[i]; }
    for i in 3 {
        let j = (i+1)%3; let k = (i+2)%3;
        t.normal[i] = a[j]*b[k]-a[k]*b[j];
    }
    bake_unit(t.normal[..3]);
    for i in 3..9 { t.normal[i] = t.normal[i%3]; }
}

fn bake_transform(t: BakeTriangle&, m: const f32[:]) {
    for j in 3 {
        let i = 3*j;
        let p = [t.pos[i],t.pos[i+1],t.pos[i+2]];
        let n = [t.normal[i],t.normal[i+1],t.normal[i+2]];
        for k in 3 {
            t.pos[i+k] = m[k]*p[0]+m[4+k]*p[1]+m[8+k]*p[2]+m[12+k];
            t.normal[i+k] = m[k]*n[0]+m[4+k]*n[1]+m[8+k]*n[2];
        }
        bake_unit(t.normal[i..i+3]);
    }
}

fn bake_instance(scene: BakeScene&, dir: const u8[:], spec: json::Node?) -> bool {
    var model: f32[16] = [1.0,0.0,0.0,0.0, 0.0,1.0,0.0,0.0, 0.0,0.0,1.0,0.0, 0.0,0.0,0.0,1.0];
    var row: f32[40] = [0.0;40];
    for i in 28..31 { row[i] = 0.8; }
    row[31] = 0.5;
    if !bake_vector(json::member(spec,"transform"),model) || !bake_vector(json::member(spec,"albedo"),row[28..31]) ||
       !bake_number(spec,"roughness",row[31]) || !bake_vector(json::member(spec,"emissive"),row[32..35]) ||
       !bake_number(spec,"metallic",row[35]) { return false; }
    var target = true;
    let flag = json::member(spec,"bake_target");
    if flag {
        let value,ok = json::as_bool(flag);
        if !ok { return false; }
        target = value;
    }
    var pos: f32[>..] = [];
    var normals: f32[>..] = [];
    var uv: f32[>..] = [];
    var indices: i64[>..] = [];
    let file,found = json::as_string(json::member(spec,"mesh"));
    if found {
        var path: u8[>..] = [];
        if starts_with(file,"/") { path.append(file); } else { path_join(dir,file,path); }
        if !bake_mesh(path,pos,normals,uv,indices) { return false; }
    } else {
        let faces = json::member(spec,"triangles");
        guard faces else { return false; }
        if !json_is_arr(faces) { return false; }
        var face .= faces.first;
        while face {
            let before = pos.len;
            if !bake_vectors(face,3,pos) || pos.len != before+9 { return false; }
            face .= face.next;
        }
    }
    let count = pos.len/3;
    if indices.len == 0 { for i in count { indices.push(i); } }
    var store = AssetStore {};
    for face in indices.len/3 {
        let idx = indices[face*3..face*3+3];
        let last = max(idx[0],max(idx[1],idx[2]));
        if last >= count { continue; }
        let smooth = last < normals.len/3;
        var t = BakeTriangle {authored: last < uv.len/2};
        for id,j in idx {
            for k in 3 {
                t.pos[3*j+k] = pos[3*id+k];
                if smooth { t.normal[3*j+k] = normals[3*id+k]; }
            }
            if t.authored { for k in 2 { t.uv[2*j+k] = uv[2*id+k]; } }
        }
        if !smooth { bake_face(t); }
        for k in 3 { store.indices.push(store.indices.len as u32); }
        store.positions.append(t.pos[..]);
        store.normals.append(t.normal[..]);
        if target {
            bake_transform(t,model);
            scene.targets.push(t);
        }
    }
    if store.indices.len == 0 { return true; }
    let mesh = MeshRec {pos_start: 0, norm_start: 0, vert_count: store.indices.len, uv_start: 0,
                        idx_start: 0, idx_count: store.indices.len, loaded: true, attempted: true};
    let tree = ray_mesh(store,mesh,false,scene.nodes,scene.triangles);
    if tree.count == 0 { return false; }
    let slot = scene.objects.len;
    let item = ray_instance(tree,model,row,slot);
    scene.items.push(item);
    scene.objects.push(RayObject {mesh: slot, bounds: item.bounds, transform: model, row: row});
    return true;
}

fn bake_load(scene: BakeScene&, file: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(file,raw) { write_stderr(str("cannot read bake job ",file,"\n")); return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let job,_ = parse_json(raw,doc,decoded);
    guard job else { return false; }
    if !bake_count(job,"width",scene.width) || !bake_count(job,"height",scene.height) ||
       !bake_count(job,"samples",scene.samples) || !bake_count(job,"bounces",scene.bounces) ||
       !bake_count(job,"gutter",scene.gutter) || !bake_vector(json::member(job,"sun_direction"),scene.sky[..3]) ||
       !bake_number(job,"sun_angular_radius",scene.sky[3]) || !bake_vector(json::member(job,"sun_color"),scene.sky[4..7]) ||
       !bake_vector(json::member(job,"sky_zenith"),scene.sky[8..11]) ||
       !bake_vector(json::member(job,"sky_horizon"),scene.sky[12..15]) { return false; }
    scene.sky[3] = min(0.2,max(0.0,scene.sky[3]));
    for i in 4..16 { scene.sky[i] = max(0.0,scene.sky[i]); }
    let instances = json::member(job,"instances");
    guard instances else { return false; }
    if !json_is_arr(instances) { return false; }
    var spec .= instances.first;
    while spec {
        if !bake_instance(scene,path_dir(file),spec) { return false; }
        spec .= spec.next;
    }
    return true;
}
