// Discover the starting scene's prefetch order in an isolated guest.
// There is no live service queue, device or player save directory here.
import std;
import os;
import json;
import wasm_dec;
import wasm_vm;
import protocol;
import packets;
import session_state;
import guest;
import saves;
import asset_data;
import gpu_scene;
import gpu_swarm;
import assets;

const PREFETCH_FRAMES: i64 = 60;

struct SceneResource {
    mesh: bool,
    index: i64,
}

root struct SceneNeeds {
    scene: bool = false,
    samples: i64 = 0,
    materials: bool[>..] = [],
    meshes: bool[>..] = [],
    sprites: bool[>..] = [],
    clips: bool[>..] = [],
    order: SceneResource[>..] = [],
    sounds: i64[>..] = [],
}

fn need_material(n: SceneNeeds&, id: i64) {
    if !n.materials[id] {
        n.materials[id] = true;
        n.order.push(SceneResource {false,id});
    }
}

fn need_draws(n: SceneNeeds&, p: const f32[:], at: i64, count: i64) {
    for i in count {
        let start = at+i*DRAW_FLOATS;
        need_material(n,p[start+LANE_DRAW_MATERIAL] as! i64);
        let id = p[start+LANE_DRAW_MESH] as! i64;
        if !n.meshes[id] {
            n.meshes[id] = true;
            n.order.push(SceneResource {true,id});
        }
    }
}

fn need_clip(n: SceneNeeds&, id: i64) {
    if id >= 0 && id < n.clips.len && !n.clips[id] {
        n.clips[id] = true;
        n.sounds.push(id);
    }
}

fn scene_needs(n: SceneNeeds&, p: const f32[:], lay: const PacketLayout&) {
    if !n.scene {
        var lines = false;
        var at = lay.extras_end+2;
        for _ in lay.extensions_count {
            if p[at] == 65006.0 { lines = true; break; }
            at += (p[at+1] as! i64)+2;
        }
        n.scene = picture_passes(p,lay,lay.retained_after > 0,false,lines,swarm_offset(p,lay) != 0,1.0).scene;
    }
    if n.samples == 0 { n.samples = p[HDR_QUALITY_MSAA] as! i64; }
    for i in lay.cameras_count {
        let c = lay.cameras_start+i*CAMERA_TARGET_FLOATS;
        if p[c+LANE_CAMERA_TARGET_SPLIT_SCREEN] == 0.0 { need_material(n,p[c+LANE_CAMERA_TARGET_MATERIAL] as! i64); }
    }
    need_draws(n,p,lay.draws_start,lay.draws_count);
    var at = lay.solids_start;
    for _ in lay.solids_count {
        let count = p[at] as! i64;
        at += SOLID_FLOATS;
        for _ in count {
            need_material(n,p[at+LANE_SOLID_FACE_MATERIAL] as! i64);
            at += SOLID_FACE_FLOATS;
        }
    }
    for i in lay.decals_count { need_material(n,p[lay.decals_start+i*DECAL_FLOATS+LANE_DECAL_MATERIAL] as! i64); }
    at = lay.fields_start;
    for _ in lay.fields_count {
        need_material(n,p[at+LANE_FIELD_MATERIAL] as! i64);
        at += FIELD_FLOATS+(p[at+LANE_FIELD_COLUMNS] as! i64)*(p[at+LANE_FIELD_ROWS] as! i64);
    }
    need_draws(n,p,lay.inset_draws_start,lay.inset_draws_count);
    for i in lay.sprites_count {
        let id = p[lay.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64;
        n.sprites[id] = true;
        need_material(n,id);
    }
    for i in lay.sounds_count { need_clip(n,p[lay.sounds_start+i*SOUND_FLOATS+LANE_SOUND_CLIP] as! i64); }
    for i in lay.voices_count { need_clip(n,p[lay.voices_start+i*VOICE_FLOATS+LANE_VOICE_CLIP] as! i64); }
}

fn scene_key(out: u8[>..]&, kind: const u8[:], name: const u8[:]) {
    if out[out.len-1] != '[' { out.push(','); }
    out.push('[');
    json::format_string(out,kind);
    out.push(',');
    json::format_string(out,name);
    out.push(']');
}

fn scene_dependency(out: u8[>..]&, store: const AssetStore&, seen: u8[:], kind: u8, id: i64) {
    if id < 0 || (seen[id]&kind) != 0 { return; }
    seen[id] |= kind;
    let key = store.dependencies[id];
    let name = store.dependency_names[key.start..key.start+key.len];
    if kind == 1 { scene_key(out,"shader",name); }
    else if kind == 2 { scene_key(out,"spriteShader",name); }
    else { scene_key(out,"texture",name); }
}

fn scene_json(dir: const u8[:], cat: const Catalog&, n: SceneNeeds&, out: u8[>..]&) {
    var store = AssetStore {};
    load_assets(dir,cat,store);
    var seen: u8[>..] = [];
    seen.resize(store.dependencies.len,0);
    format(out,"{\"scenes\":{\"main.scene\":{\"frames\":",PREFETCH_FRAMES,",\"assets\":[");
    for resource in n.order {
        let i = resource.index;
        if resource.mesh { scene_key(out,"mesh",catalog_str(cat,cat.meshes[i])); }
        else {
            scene_key(out,"material",catalog_str(cat,cat.materials[i]));
            let m = store.materials[i];
            if n.sprites[i] && m.scene_filter { n.scene = true; }
            if !m.loaded || m.shader_id < 0 { continue; }
            scene_dependency(out,store,seen,if n.sprites[i] { 2 } else { 1 },m.shader_id);
            scene_dependency(out,store,seen,4,m.texture_id);
            scene_dependency(out,store,seen,4,m.normal_id);
            scene_dependency(out,store,seen,4,m.tile_sources[4]);
        }
    }
    out.append("],\"sounds\":[");
    for i,j in n.sounds {
        if j != 0 { out.push(','); }
        json::format_string(out,catalog_str(cat,cat.sounds[i]));
    }
    format(out,"],\"samples\":",n.samples,"}}}\n");
}

fn scene_probe(wasm: const u8[:], scene: const u8[:], cat: const Catalog&, n: SceneNeeds&, err: u8[>..]&) -> bool {
    n.materials.resize(cat.materials.len,false);
    n.sprites.resize(cat.materials.len,false);
    n.meshes.resize(cat.meshes.len,false);
    n.clips.resize(cat.sounds.len,false);
    var raw: u8[>..] = [];
    var sess = PenSession {};
    var code = WasmModule {};
    var vm = WasmVm {};
    if !read_file(wasm,raw) || !session_start(sess,code,vm,raw) { err.append(sess.err); return false; }
    var empty: f32[>..] = [];
    var packet: f32[>..] = [];
    var events: EventRecord[>..] = [];
    var input: f32[>..] = [];
    if !session_request(sess,code,vm,OP_CREATE,empty,packet) { err.append(sess.err); return false; }
    session_accept(sess);
    if read_saved(scene,sess.schema,input) {
        if !session_request(sess,code,vm,OP_LOAD_SCENE,input,packet) { err.append(sess.err); return false; }
        session_accept(sess);
    }
    for i in PREFETCH_FRAMES {
        let dt = if i == 0 { 0.0 } else { 1.0/60.0 };
        if !encode_input_frame(dt,1920,1280,events,empty,input) ||
           !session_request(sess,code,vm,OP_FRAME,input,packet) {
            format(err,"frame ",i," ",sess.err);
            return false;
        }
        session_accept(sess);
        let lay = validate_render_packet(packet,sess.schema,cat,err);
        if !lay.valid { return false; }
        scene_needs(n,packet,lay);
    }
    if !session_stop(sess,code,vm) { err.append(sess.err); return false; }
    return true;
}
