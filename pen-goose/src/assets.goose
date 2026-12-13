// Asset loader (catalog.json, mesh JSON, material JSON, pen.json/game.json)
// and project asset linter for `pen check`.
import std;
import os;
import json;
import protocol;
import text_util;
import texture;
import math_ext;

fn ensure_directory(path: const u8[:]) -> bool {
    if path.len == 0 || path == "." || path == "/" { return true; }
    if make_dir(path) { return true; }
    // A package can have access to its own subtree without permission to
    // inspect or create the directories above it. Start at the nearest
    // existing parent, including when several components are missing.
    var start = path.len;
    while start > 0 {
        start -= 1;
        if path[start] == '/' && start > 0 && is_dir(path[..start]) { break; }
    }
    for i in start+1..path.len {
        if path[i] == '/' && path[i-1] != '/' && !make_dir(path[..i]) { return false; }
    }
    return make_dir(path);
}

fn path_join(a: const u8[:], b: const u8[:], out: u8[>..]&) {
    out.clear();
    if a.len == 0 {
        out.append(b);
        return;
    }
    out.append(a);
    if a[a.len - 1] != '/' && b.len > 0 && b[0] != '/' {
        out.push('/');
    }
    out.append(b);
}

fn path_dir(p: const u8[:]) -> const u8[:] {
    var i = p.len - 1;
    while i >= 0 {
        if p[i] == '/' {
            if i == 0 { return "/"; }
            return p[0..i];
        }
        i -= 1;
    }
    return ".";
}

fn path_stem(p: const u8[:]) -> const u8[:] {
    var start: i64 = 0;
    for i in p.len {
        if p[i] == '/' { start = i + 1; }
    }
    var end = p.len;
    var j = p.len - 1;
    while j > start {
        if p[j] == '.' { end = j; break; }
        j -= 1;
    }
    return p[start..end];
}

struct MeshRec {
    pos_start: i64,
    vert_count: i64,
    norm_start: i64,
    has_normals: bool,
    uv_start: i64,
    has_uvs: bool,
    attributes: i64 = -1,
    tangents: i64 = -1,
    joints: i64 = -1,
    weights: i64 = -1,
    uv1: i64 = -1,
    colors: i64 = -1,
    idx_start: i64,
    idx_count: i64,
    loaded: bool,
    attempted: bool,
}

struct MaterialRec {
    r: f64,
    g: f64,
    b: f64,
    a: f64,
    lit: bool,
    loaded: bool,
    shader_id: i64 = -1,
    texture_id: i64 = -1,
    sprite_checked: bool = false,
    distance_field: bool = false,
    rounded: bool = false,
    premultiply: bool = false,
    normal_id: i64 = -1,
    // Two optional source maps for each of the twelve surface tiles.
    tile_sources: i64[24] = [-1;24],
    field_source: i64 = -1,
    shadow: bool = true,
    blend: bool = false,
    overlay: bool = false,
    marks: u32 = 0,
    indexed: bool = false,
    scene_filter: bool = false,
    cutoff: f32 = 0.0,
    parameters: f32[4] = [0.0;4],
    surface: f32[20] = [
        0.0,0.0,0.0,0.0, 0.0,0.0,0.0,0.0, 0.0,1.5,0.0,0.0,
        1.0,1.0,1.0,1.0, 1.0,1.0,1.0,1.0,
    ],
    maps: f32[16] = [
        0.0,0.0,1.0,1.0, 1.0,0.0,0.0,0.0,
        0.0,0.0,0.0,0.0, 0.0,1.3,100.0,400.0,
    ],
}

root struct AssetStore {
    positions: f32[>..] = [],
    normals: f32[>..] = [],
    uvs: f32[>..] = [],
    attributes: f32[>..] = [],
    indices: u32[>..] = [],
    // Distinct shader and texture keys that the renderer preloads with
    // the catalog. AssetReady and AssetFailed share one numeric event.
    dependencies: StrSpan[>..] = [],
    dependency_names: u8[>..] = [],
    textures: TextureInfo[>..] = [],
    pixels: u8[>..] = [],
    meshes: MeshRec[>..] = [],
    materials: MaterialRec[>..] = [],
}

fn json_read_f32_array(n: const json::Node&, out: f32[>..]&) -> bool {
    if !json_is_arr(n) { return false; }
    var cur .= n.first;
    while cur {
        let v, ok = json::as_f64(cur);
        if !ok { return false; }
        out.push(v as! f32);
        cur .= cur.next;
    }
    return true;
}

fn json_read_u32_array(n: const json::Node&, out: u32[>..]&) -> bool {
    if !json_is_arr(n) { return false; }
    var cur .= n.first;
    while cur {
        let v, ok = json::as_i64(cur);
        if !ok || v < 0 { return false; }
        out.push(v as! u32);
        cur .= cur.next;
    }
    return true;
}

// Streaming zero-DOM JSON number-array scanner (handles multi-MB meshes cleanly).
fn skip_ws(b: const u8[:], p: i64&) {
    while p < b.len && (b[p] == ' ' || b[p] == '\n' || b[p] == '\r' || b[p] == '\t') {
        p += 1;
    }
}

fn find_json_key_array(b: const u8[:], key: const u8[:]) -> i64 {
    // Searches for `"key"` followed by optional ws, `:`, optional ws, `[` and returns index after `[`.
    var i: i64 = 0;
    let klen = key.len;
    while i + klen + 3 < b.len {
        if b[i] == '"' {
            var ok = true;
            for j in klen {
                if b[i + 1 + j] != key[j] { ok = false; break; }
            }
            if ok && b[i + 1 + klen] == '"' {
                var p = i + 2 + klen;
                skip_ws(b, p);
                if p < b.len && b[p] == ':' {
                    p += 1;
                    skip_ws(b, p);
                    if p < b.len && b[p] == '[' {
                        return p + 1;
                    }
                }
            }
        }
        i += 1;
    }
    return -1;
}

fn stream_read_f32_arr(b: const u8[:], start: i64, out: f32[>..]&) -> bool {
    var p = start;
    loop {
        skip_ws(b, p);
        if p >= b.len { return false; }
        if b[p] == ']' { return true; }
        let tok_st = p;
        while p < b.len && b[p] != ',' && b[p] != ']' && b[p] != ' ' && b[p] != '\n' && b[p] != '\r' && b[p] != '\t' {
            p += 1;
        }
        let v, ok = parse_flt(b[tok_st..p]);
        if ok {
            out.push(v as! f32);
        } else {
            let iv, iok = parse_int(b[tok_st..p]);
            if !iok { return false; }
            out.push(iv as f32);
        }
        skip_ws(b, p);
        if p < b.len && b[p] == ',' { p += 1; }
    }
    return true;
}

fn stream_read_u32_arr(b: const u8[:], start: i64, out: u32[>..]&) -> bool {
    var p = start;
    loop {
        skip_ws(b, p);
        if p >= b.len { return false; }
        if b[p] == ']' { return true; }
        let tok_st = p;
        while p < b.len && b[p] != ',' && b[p] != ']' && b[p] != ' ' && b[p] != '\n' && b[p] != '\r' && b[p] != '\t' {
            p += 1;
        }
        let iv, iok = parse_int(b[tok_st..p]);
        if !iok || iv < 0 { return false; }
        out.push(iv as! u32);
        skip_ws(b, p);
        if p < b.len && b[p] == ',' { p += 1; }
    }
    return true;
}

fn read_mesh_channel(raw: const u8[:], key: const u8[:], n: i64, data: f32[>..]&) -> i64 {
    let at = find_json_key_array(raw,key);
    if at < 0 { return -1; }
    let start = data.len;
    if stream_read_f32_arr(raw,at,data) && data.len-start == n { return start; }
    data.resize(start,0.0);
    return -1;
}

fn ensure_mesh_loaded(assets_dir: const u8[:], cat: const Catalog&, store: AssetStore&, mesh_idx: i64) {
    if mesh_idx < 0 || mesh_idx >= store.meshes.len { return; }
    if store.meshes[mesh_idx].attempted { return; }
    store.meshes[mesh_idx].attempted = true;

    let mpath = catalog_str(cat, cat.meshes[mesh_idx]);
    var pbuf: u8[>..] = [];
    path_join(assets_dir, mpath, pbuf);
    var raw: u8[>..] = [];
    if !read_file(pbuf, raw) { return; }

    let pos_at = find_json_key_array(raw, "positions");
    let idx_at = find_json_key_array(raw, "indices");
    if pos_at < 0 || idx_at < 0 { return; }

    let p0 = store.positions.len;
    let i0 = store.indices.len;
    if !stream_read_f32_arr(raw, pos_at, store.positions) {
        store.positions.resize(p0, 0.0);
        return;
    }
    if !stream_read_u32_arr(raw, idx_at, store.indices) {
        store.positions.resize(p0, 0.0);
        store.indices.resize(i0, 0);
        return;
    }
    let vcnt = (store.positions.len - p0) / 3;
    let icnt = store.indices.len - i0;
    store.meshes[mesh_idx].pos_start = p0;
    store.meshes[mesh_idx].vert_count = vcnt;
    store.meshes[mesh_idx].idx_start = i0;
    store.meshes[mesh_idx].idx_count = icnt;
    store.meshes[mesh_idx].loaded = true;

    let normal = read_mesh_channel(raw,"normals",vcnt*3,store.normals);
    store.meshes[mesh_idx].norm_start = normal;
    store.meshes[mesh_idx].has_normals = normal >= 0;
    let uv = read_mesh_channel(raw,"uvs",vcnt*2,store.uvs);
    store.meshes[mesh_idx].uv_start = uv;
    store.meshes[mesh_idx].has_uvs = uv >= 0;
    store.meshes[mesh_idx].attributes = read_mesh_channel(raw,"attributes",vcnt*2,store.attributes);
    store.meshes[mesh_idx].tangents = read_mesh_channel(raw,"tangents",vcnt*4,store.attributes);
    store.meshes[mesh_idx].joints = read_mesh_channel(raw,"joints",vcnt*4,store.attributes);
    store.meshes[mesh_idx].weights = read_mesh_channel(raw,"weights",vcnt*4,store.attributes);
    store.meshes[mesh_idx].uv1 = read_mesh_channel(raw,"uvs1",vcnt*2,store.attributes);
    store.meshes[mesh_idx].colors = read_mesh_channel(raw,"colors",vcnt*4,store.attributes);
}

fn material_dependencies(store: AssetStore&, obj: json::Node?, mat: MaterialRec&) {
    if !obj || !json_is_obj(obj) { return; }
    var field = obj.first;
    while field {
        let key = field.key;
        let name, ok = json::as_string(field);
        if ok && name.len > 0 && (key == "shader" || key == "texture" ||
           (key.len >= 7 && key[key.len-7..key.len] == "Texture")) {
            var id = store.dependencies.len;
            for span,i in store.dependencies {
                if str_eq(store.dependency_names[span.start..span.start+span.len], name) { id = i; break; }
            }
            if id == store.dependencies.len {
                store.dependencies.push(StrSpan { start: store.dependency_names.len, len: name.len });
                store.dependency_names.append(name);
                store.textures.push(TextureInfo {});
            }
            if key == "shader" { mat.shader_id = id; }
            if key == "texture" { mat.texture_id = id; }
            if key == "normalTexture" { mat.normal_id = id; }
            if key == "ormTexture" { mat.tile_sources[0] = id; }
            if key == "emissiveTexture" { mat.tile_sources[2] = id; }
            if key == "layerTexture" { mat.tile_sources[4] = id; }
            if key == "clearcoatTexture" { mat.tile_sources[6] = id; }
            if key == "clearcoatRoughnessTexture" { mat.tile_sources[7] = id; }
            if key == "clearcoatNormalTexture" { mat.tile_sources[8] = id; }
            if key == "sheenColorTexture" { mat.tile_sources[10] = id; }
            if key == "sheenRoughnessTexture" { mat.tile_sources[11] = id; }
            if key == "anisotropyTexture" { mat.tile_sources[12] = id; }
            if key == "transmissionTexture" { mat.tile_sources[14] = id; }
            if key == "thicknessTexture" { mat.tile_sources[15] = id; }
            if key == "specularColorTexture" { mat.tile_sources[16] = id; }
            if key == "specularTexture" { mat.tile_sources[17] = id; }
            if key == "iridescenceTexture" { mat.tile_sources[18] = id; }
            if key == "lightmapTexture" { mat.tile_sources[20] = id; }
            if key == "lightmapDirTexture" { mat.tile_sources[22] = id; }
        }
        field .= field.next;
    }
}

fn dependency_bytes(dir: const u8[:], store: const AssetStore&, id: i64, data: u8[>..]&) -> bool {
    if id < 0 || id >= store.dependencies.len { return false; }
    let span = store.dependencies[id];
    let name = store.dependency_names[span.start..span.start+span.len];
    if !safe_relative(name) { return false; }
    var path: u8[>..] = [];
    path_join(dir,name,path);
    return read_file(path,data);
}

fn ensure_texture_loaded(dir: const u8[:], store: AssetStore&, id: i64) {
    if id < 0 || id >= store.textures.len || store.textures[id].attempted { return; }
    var data: u8[>..] = [];
    if dependency_bytes(dir,store,id,data) {
        store.textures[id] = load_texture(data,store.pixels);
    } else {
        store.textures[id].attempted = true;
    }
}

// The software fallback supports the standard texture, signed distance
// and rounded fill shaders. A full WGSL backend can use the same asset IDs.
fn prepare_sprite(dir: const u8[:], store: AssetStore&, id: i64) {
    if id < 0 || id >= store.materials.len || store.materials[id].sprite_checked { return; }
    var m = store.materials[id];
    m.sprite_checked = true;
    ensure_texture_loaded(dir,store,m.texture_id);
    var shader: u8[>..] = [];
    if dependency_bytes(dir,store,m.shader_id,shader) {
        m.distance_field = m.texture_id >= 0 && find(shader,"fwidth") >= 0 && find(shader,"smoothstep") >= 0;
        m.rounded = m.texture_id < 0 && find(shader,"abs(") >= 0 && find(shader,"length(") >= 0;
        m.premultiply = find(shader,".rgb * coverage") >= 0;
    }
    store.materials[id] = m;
}

fn material_num(obj: json::Node?, key: const u8[:], default_value: f32) -> f32 {
    let n,ok = json::as_f64(json::member(obj,key));
    return if ok { n as! f32 } else { default_value };
}

fn material_flag(obj: json::Node?, key: const u8[:], default_value: bool) -> bool {
    let b,ok = json::as_bool(json::member(obj,key));
    return if ok { b } else { default_value };
}

fn material_values(obj: json::Node?, key: const u8[:], dest: f32[:]) {
    let arr = json::member(obj,key);
    if !arr || !json_is_arr(arr) { return; }
    var item .= arr.first;
    var i: i64 = 0;
    while item && i < dest.len {
        let v,ok = json::as_f64(item);
        if ok { dest[i] = v as! f32; }
        i += 1;
        item .= item.next;
    }
}

// Five surface vectors and four texture/iridescence vectors follow the
// per-draw parameters and extra values in the mesh shader uniform.
fn material_properties(obj: json::Node?, cat: const Catalog&, m: MaterialRec&) {
    m.shadow = material_flag(obj,"shadow",true);
    m.blend = material_flag(obj,"blend",false);
    m.overlay = material_flag(obj,"overlay",false);
    if material_flag(obj,"aberration",false) { m.marks |= 1; }
    if material_flag(obj,"decals",false) { m.marks |= 2; }
    if material_flag(obj,"subsurface",false) { m.marks |= 4; }
    m.scene_filter = material_flag(obj,"scene_filter",false);
    m.indexed = material_flag(obj,"indexed",false);
    m.cutoff = material_num(obj,"alphaCutoff",0.0);
    material_values(obj,"instanceParameters",m.parameters);
    let source,ok = json::as_string(json::member(obj,"fieldSource"));
    if ok {
        for span,i in cat.materials {
            if source == catalog_str(cat,span) { m.field_source = i; break; }
        }
    }
    let uv = json::member(obj,"uvTransform");
    if uv {
        material_values(uv,"offset",m.maps[0..2]);
        material_values(uv,"scale",m.maps[2..4]);
        let rotation = material_num(uv,"rotation",0.0);
        m.maps[4] = cos_pure(rotation) as! f32;
        m.maps[5] = sin_pure(rotation) as! f32;
    }
    let s = json::member(obj,"surface");
    if !s { return; }
    m.surface[0] = material_num(s,"clearcoat",0.0);
    m.surface[1] = material_num(s,"clearcoatRoughness",0.0);
    m.surface[2] = material_num(s,"sheenRoughness",0.0);
    m.surface[3] = material_num(s,"anisotropy",0.0);
    material_values(s,"sheenColor",m.surface[4..7]);
    m.surface[7] = material_num(s,"anisotropyRotation",0.0);
    m.surface[8] = material_num(s,"transmission",0.0);
    m.surface[9] = material_num(s,"ior",1.5);
    m.surface[10] = material_num(s,"thickness",0.0);
    m.surface[11] = material_num(s,"attenuationDistance",0.0);
    material_values(s,"attenuationColor",m.surface[12..15]);
    m.surface[15] = material_num(s,"specular",1.0);
    material_values(s,"specularColor",m.surface[16..19]);
    m.surface[19] = material_num(s,"emissiveStrength",1.0);
    m.maps[12] = material_num(s,"iridescence",0.0);
    m.maps[13] = material_num(s,"iridescenceIor",1.3);
    m.maps[14] = material_num(s,"iridescenceThicknessMin",100.0);
    m.maps[15] = material_num(s,"iridescenceThicknessMax",400.0);
}

fn load_assets(assets_dir: const u8[:], cat: const Catalog&, store: AssetStore&) {
    store.positions.clear();
    store.normals.clear();
    store.uvs.clear();
    store.attributes.clear();
    store.indices.clear();
    store.meshes.clear();
    store.materials.clear();
    store.dependency_names.clear();
    store.dependencies.clear();
    store.textures.clear();
    store.pixels.clear();

    // Reserve mesh slots (meshes load lazily on demand when a frame renders them).
    for _ in cat.meshes {
        store.meshes.push(MeshRec {
            pos_start: 0, vert_count: 0,
            norm_start: 0, has_normals: false,
            uv_start: 0, has_uvs: false,
            idx_start: 0, idx_count: 0,
            loaded: false, attempted: false,
        });
    }

    var pbuf: u8[>..] = [];
    // Load lightweight material JSONs upfront
    for msp in cat.materials {
        let mpath = catalog_str(cat, msp);
        path_join(assets_dir, mpath, pbuf);
        var mat = MaterialRec { r: 0.8, g: 0.8, b: 0.8, a: 1.0, lit: true, loaded: false };
        var raw: u8[>..] = [];
        if read_file(pbuf, raw) {
            var doc: json::Node[>..] = [];
            var dec: u8[>..] = [];
            let root, _ = json::parse(raw, doc, dec);
            if root && json_is_obj(root) {
                mat.loaded = true;
                material_properties(root,cat,mat);
                material_dependencies(store, root, mat);
                material_dependencies(store, json::member(root, "surface"), mat);
                let cnode = json::member(root, "color");
                if cnode && json_is_arr(cnode) {
                    var comps: f32[>..] = [];
                    if json_read_f32_array(cnode, comps) && comps.len >= 3 {
                        mat.r = comps[0];
                        mat.g = comps[1];
                        mat.b = comps[2];
                        if comps.len >= 4 { mat.a = comps[3]; }
                    }
                }
                let lnode = json::member(root, "lighting");
                if lnode {
                    let ls, lok = json::as_string(lnode);
                    if lok && str_eq(ls, "unlit") {
                        mat.lit = false;
                    }
                }
            }
        }
        store.materials.push(mat);
    }
}

// Resolves a game directory (--game DIR or --project DIR) into wasm_path, assets_dir, scene_path.
fn resolve_game_paths(
    dir: const u8[:],
    wasm_out: u8[>..]&,
    assets_out: u8[>..]&,
    scene_out: u8[>..]&,
    err_out: u8[>..]&,
    checkout: bool,
) -> bool {
    wasm_out.clear();
    assets_out.clear();
    scene_out.clear();

    var cand: u8[>..] = [];
    // Prebuilt bundle layout: DIR/game.wasm + DIR/assets/catalog.json
    path_join(dir, "game.wasm", cand);
    if !checkout && file_exists(cand) {
        wasm_out.append(cand);
        path_join(dir, "assets", assets_out);
        if !is_dir(assets_out) {
            path_join(dir, "src/assets", assets_out);
        }
        path_join(dir, "main.scene", scene_out);
        return true;
    }

    // Checkout layout: DIR/.pen/runtime/game.wasm + DIR/src/assets/catalog.json
    path_join(dir, ".pen/runtime/game.wasm", cand);
    if file_exists(cand) {
        wasm_out.append(cand);
        path_join(dir, "src/assets", assets_out);
        path_join(dir, "src/main.scene", scene_out);
        return true;
    }

    // Direct .wasm file passed as path
    if file_exists(dir) && ends_with(dir, ".wasm") {
        wasm_out.append(dir);
        let parent = path_dir(dir);
        if ends_with(parent,"/.pen/runtime") || parent == ".pen/runtime" {
            let base = path_dir(path_dir(parent));
            path_join(base,"src/assets",assets_out);
            path_join(base,"src/main.scene",scene_out);
            return true;
        }
        path_join(parent, "assets", assets_out);
        if !is_dir(assets_out) {
            path_join(parent, "src/assets", assets_out);
        }
        path_join(parent, "main.scene", scene_out);
        return true;
    }

    err_out.append("cannot find game.wasm under ");
    err_out.append(dir);
    return false;
}

// Lints a Pen checkout or bundle (`pen check`), reporting missing/invalid assets.
fn lint_project(dir: const u8[:]) -> i64, i64 {
    // Returns (warnings, errors)
    var warnings: i64 = 0;
    var errors: i64 = 0;

    var pbuf: u8[>..] = [];

    // Check pen.json or game.json
    path_join(dir, "pen.json", pbuf);
    var has_manifest = file_exists(pbuf);
    if !has_manifest {
        path_join(dir, "game.json", pbuf);
        has_manifest = file_exists(pbuf);
    }
    if !has_manifest {
        print("error: missing pen.json or game.json in ", dir);
        errors += 1;
    } else {
        var raw: u8[>..] = [];
        if !read_file(pbuf, raw) {
            print("error: cannot read ", pbuf);
            errors += 1;
        } else {
            var doc: json::Node[>..] = [];
            var dec: u8[>..] = [];
            let root, perr = json::parse(raw, doc, dec);
            if !root || !json_is_obj(root) {
                print("error: invalid JSON in ", pbuf, ": ", perr);
                errors += 1;
            }
        }
    }

    // Find assets directory & catalog.json
    var assets_dir: u8[>..] = [];
    path_join(dir, "src/assets", assets_dir);
    if !is_dir(assets_dir) {
        path_join(dir, "assets", assets_dir);
    }
    var cat_path: u8[>..] = [];
    path_join(assets_dir, "catalog.json", cat_path);
    var cat = Catalog {};
    var cerr: u8[>..] = [];
    if !read_catalog_file(cat_path, cat, cerr) {
        print("error: ", cerr);
        errors += 1;
        return warnings, errors;
    }

    // Validate every mesh, material, shader, and sound referenced by catalog.json
    for msp in cat.meshes {
        let rel = catalog_str(cat, msp);
        path_join(assets_dir, rel, pbuf);
        if !file_exists(pbuf) {
            print("error: missing catalog mesh ", rel);
            errors += 1;
        } else if ends_with(rel, ".json") {
            var raw: u8[>..] = [];
            if read_file(pbuf, raw) {
                var doc: json::Node[>..] = [];
                var dec: u8[>..] = [];
                let root, perr = json::parse(raw, doc, dec);
                if !root || !json_is_obj(root) {
                    print("error: invalid mesh JSON ", rel, ": ", perr);
                    errors += 1;
                } else {
                    if !json::member(root, "positions") || !json::member(root, "indices") {
                        print("error: mesh ", rel, " missing positions or indices");
                        errors += 1;
                    }
                }
            }
        }
    }

    for msp in cat.materials {
        let rel = catalog_str(cat, msp);
        path_join(assets_dir, rel, pbuf);
        if !file_exists(pbuf) {
            print("error: missing catalog material ", rel);
            errors += 1;
        } else {
            var raw: u8[>..] = [];
            if read_file(pbuf, raw) {
                var doc: json::Node[>..] = [];
                var dec: u8[>..] = [];
                let root, perr = json::parse(raw, doc, dec);
                if !root || !json_is_obj(root) {
                    print("error: invalid material JSON ", rel, ": ", perr);
                    errors += 1;
                } else {
                    let sh = json::member(root, "shader");
                    if sh {
                        let sh_s, ok = json::as_string(sh);
                        if ok {
                            var sh_path: u8[>..] = [];
                            path_join(assets_dir, sh_s, sh_path);
                            if !file_exists(sh_path) {
                                print("error: material ", rel, " references missing shader ", sh_s);
                                errors += 1;
                            }
                        }
                    } else {
                        print("warning: material ", rel, " has no shader field");
                        warnings += 1;
                    }
                }
            }
        }
    }

    for ssp in cat.sounds {
        let rel = catalog_str(cat, ssp);
        path_join(assets_dir, rel, pbuf);
        if !file_exists(pbuf) {
            print("error: missing catalog sound ", rel);
            errors += 1;
        }
    }

    return warnings, errors;
}
