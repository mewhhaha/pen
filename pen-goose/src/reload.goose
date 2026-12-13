// A development session has two independent guest slots. All inspection,
// restore and frame work happens in the spare slot. The live slot and its
// last published frame stay intact until the caller exchanges the slots.
import asset_data;
import std;
import os;
import protocol;
import packets;
import guest;
import ink_saved;
import saves;
import session_state;
import wasm_dec;
import wasm_vm;
import retained_scene;
import recording;
import assets;
import render;
import gpu;
import gpu_scene;
import window_wire;

struct LiveGame {
    sess: PenSession&,
    code: WasmModule&,
    vm: WasmVm&,
    bytes: u8[>..]&,
    cat: Catalog&,
    scene: RetainedScene&,
    adapter: StateAdapter&,
}

struct Development {
    build: i64 = 0,
    assets: i64 = 0,
    poll_at: i64 = 0,
    next_frame: i64 = 0,
    stopped: bool = false,
}

fn dev_revision(dir: const u8[:], file: const u8[:]) -> i64 {
    var bytes: u8[>..] = [];
    if !read_file(str(dir,"/",file),bytes) { return 0; }
    let n,ok = parse_int(bytes);
    return if ok { n } else { 0 };
}

fn dev_poll(dev: Development&, dir: const u8[:]) -> bool, bool {
    let now = clock_ns();
    if now < dev.poll_at { return false,false; }
    dev.poll_at = now+100000000;
    dev.stopped = file_exists(str(dir,"/stop"));
    let build = dev_revision(dir,"build");
    let assets = dev_revision(dir,"assets");
    let program = build > dev.build;
    let art = assets > dev.assets;
    if program { dev.build = build; }
    if art { dev.assets = assets; }
    return program,art;
}

// Headless dev sessions should leave time for edits, even for tiny guests.
fn dev_pace(dev: Development&) {
    let now = clock_ns();
    if dev.next_frame < now-16666667 { dev.next_frame = now; }
    dev.next_frame += 16666667;
    if dev.next_frame > now { sleep_ms((dev.next_frame-now)/1000000); }
}

fn reload_state(game: LiveGame&, op: i64, data: const f32[:], result: f32[>..]&, err: u8[>..]&) -> bool {
    if !session_request(game.sess,game.code,game.vm,op,data,result) {
        err.append(game.sess.err);
        return false;
    }
    session_accept(game.sess);
    return true;
}

fn prepare_reload(active: LiveGame&, spare: LiveGame&, root_dir: const u8[:], width: i64, height: i64,
                  packet: f32[>..]&, layout: PacketLayout&, start: f32[>..]&, scene: f32[>..]&, err: u8[>..]&) -> bool {
    spare.bytes.clear();
    retained_clear(spare.scene);
    if !read_file(str(root_dir,"/.pen/runtime/game.wasm"),spare.bytes) {
        err.append("cannot read rebuilt game.wasm"); return false;
    }
    if !read_catalog_file(str(root_dir,"/src/assets/catalog.json"),spare.cat,err) { return false; }
    if !session_start(spare.sess,spare.code,spare.vm,spare.bytes) {
        err.append(spare.sess.err); return false;
    }
    if spare.sess.schema != active.sess.schema {
        format(err,"state schema changed from ",active.sess.schema," to ",spare.sess.schema);
        return false;
    }
    var empty: f32[>..] = [];
    var state: f32[>..] = [];
    if !read_adapter(spare.adapter,str(root_dir,"/src/assets"),false) {
        err.append("invalid saved.json"); return false;
    }
    if !reload_state(active,OP_SNAPSHOT,empty,state,err) { return false; }
    if !restore_fresh(spare.adapter,spare.sess,spare.code,spare.vm,state) {
        err.append(spare.sess.err); return false;
    }

    // One zero-time validation frame, with no synthetic session or input
    // events. A successful frame becomes the candidate's published scene.
    var events: EventRecord[>..] = [];
    var input: f32[>..] = [];
    if !encode_input_frame(0.0,width,height,events,empty,input) ||
       !session_request(spare.sess,spare.code,spare.vm,OP_FRAME,input,packet) {
        err.append(spare.sess.err); return false;
    }
    layout = validate_scene(spare.scene,packet,spare.sess.schema,spare.cat,err);
    if !layout.valid { return false; }
    if layout.state_lanes != 0 { err.append("a program frame must keep state inside the guest"); return false; }
    session_accept(spare.sess);
    if spare.sess.has_scenes && !reload_state(spare,OP_SCENE,empty,scene,err) { return false; }
    return reload_state(spare,OP_SNAPSHOT,empty,start,err);
}

fn check_picture(dir: const u8[:], cat: const Catalog&, scene: const RetainedScene&,
                 packet: const f32[:], layout: const PacketLayout&, width: i64, height: i64,
                 use_gpu: bool, err: u8[>..]&) -> bool {
    return trial_picture(dir,cat,scene,packet,layout,width,height,use_gpu,err) {
        kind, events, rgba, catalog, frame, lay, path, graphics, renderer, store, retained =>
        gpu_present(graphics,renderer,path,store,frame,lay,retained,width,height,rgba)
    };
}

fn trial_picture<Display>(dir: const u8[:], cat: const Catalog&, scene: const RetainedScene&,
                 packet: const f32[:], layout: const PacketLayout&, width: i64, height: i64,
                 use_gpu: bool, err: u8[>..]&) -> bool {
    if !layout.valid { return true; }
    var assets = AssetStore {};
    load_assets(dir,cat,assets);
    prepare_frame_assets(dir,cat,assets,packet,layout,scene,use_gpu);
    for mesh in assets.meshes {
        if mesh.attempted && !mesh.loaded { err.append("could not load a visible mesh"); return false; }
    }
    for i in layout.sprites_count {
        let index = packet[layout.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64;
        if !assets.materials[index].loaded { err.append("could not load a sprite material"); return false; }
    }
    if !use_gpu { return true; }
    var graphics = GpuFrame { trial: true };
    var renderer = GpuScene {};
    renderer.fields.resize(cat.materials.len,FieldImage {});
    mesh_updates(renderer,packet,layout,0.0);
    var pixels: u8[>..] = [];
    var events: EventRecord[>..] = [];
    if !Display(WINDOW_GPU,events,pixels,cat,packet,layout,dir,graphics,renderer,assets,scene) {
        err.append("WebGPU rejected the new picture"); return false;
    }
    return true;
}

fn replace_assets<Display>(game: LiveGame&, cat: Catalog&, dir: const u8[:], width: i64, height: i64,
                  packet: const f32[:], layout: const PacketLayout&, use_gpu: bool, err: u8[>..]&) -> bool {
    if !read_catalog_file(str(dir,"/catalog.json"),cat,err) { return false; }
    if layout.valid {
        let checked = validate_render_packet(packet,game.sess.schema,cat,err);
        if !checked.valid { return false; }
        for item in game.scene.slots {
            if item.mesh >= cat.meshes.len || item.mat >= cat.materials.len {
                err.append("retained asset missing in new catalog"); return false;
            }
        }
        if !trial_picture<Display>(dir,cat,game.scene,packet,layout,width,height,use_gpu,err) { return false; }
    }
    game.cat.text.clear();
    game.cat.text.append(cat.text);
    game.cat.meshes.clear();
    game.cat.meshes.append(cat.meshes);
    game.cat.materials.clear();
    game.cat.materials.append(cat.materials);
    game.cat.sounds.clear();
    game.cat.sounds.append(cat.sounds);
    game.cat.revision += 1;
    return true;
}

fn replace_program<Display>(active: LiveGame&, spare: LiveGame&, dir: const u8[:], width: i64, height: i64,
                   packet: f32[>..]&, layout: PacketLayout&, history: RecordingData&, tl: Timeline&, edits: EditHistory&, use_gpu: bool) -> bool {
    var err: u8[>..] = [];
    var start: f32[>..] = [];
    var scene: f32[>..] = [];
    if !prepare_reload(active,spare,dir,width,height,packet,layout,start,scene,err) ||
       !trial_picture<Display>(str(dir,"/src/assets"),spare.cat,spare.scene,packet,layout,width,height,use_gpu,err) {
        write_stderr(str("reload rejected: ",err,"\n"));
        let _ = session_stop(spare.sess,spare.code,spare.vm);
        return false;
    }
    if !session_stop(active.sess,active.code,active.vm) {
        write_stderr(str("warning: previous guest cleanup failed: ",active.sess.err,"\n"));
    }
    // A replay contains instructions for just one build. Start its history
    // at the exact post-validation state of the newly running module.
    spare.cat.revision = active.cat.revision+1;
    rec_truncate(history,0);
    history.start_state.clear();
    history.start_state.append(start);
    history.scene_header.clear();
    if !spare.sess.has_scenes {
        let _ = read_edits(edits,history.scene_header);
    } else if edits.scenes.len == 0 { record_scene(edits,scene); }
    write_edits(edits,history.scene_header);
    timeline_truncate(tl,0);
    timeline_push_moment(tl,edits,0,start,1,0.0);
    return true;
}
