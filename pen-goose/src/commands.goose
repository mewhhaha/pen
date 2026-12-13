// High-level Pen CLI commands implemented in pure Goose:
// run/--game, bench, packets, inspect, test-guest, test (visual), new, check, gltf, diverge, codegen.
import asset_data;
import std;
import os;
import json;
import binary;
import math_ext;
import sha256;
import protocol;
import text_util;
import packets;
import wasm_dec;
import wasm_vm;
import guest;
import assets;
import script;
import recording;
import bugreport;
import png;
import render;
import retained_scene;
import canonical;
import gpu;
import gpu_scene;
import window_wire;
import gltf;
import codegen;
import services;
import settings;
import saves;
import kernels;
import aot_client;
import bench;
import extensions;
import reload;

const MOMENT_INTERVAL: i64 = 30;

fn read_f32_file(path: const u8[:], out: f32[>..]&) -> bool {
    out.clear();
    var bytes: u8[>..] = [];
    if !read_file(path, bytes) || (bytes.len & 3) != 0 { return false; }
    var off: i64 = 0;
    while off < bytes.len {
        let bits = mem_r32(bytes, off);
        out.push(binary::f32_of_bits(bits));
        off += 4;
    }
    return true;
}

// =========================================================================
// Shared Run Options
// =========================================================================

root struct RunOpts {
    checkout: bool = false,
    dev_dir: u8[>..] = [],
    aot: bool = false,
    game_dir: u8[>..] = [],
    data_dir: u8[>..] = [],
    mod_path: u8[>..] = [],
    script_text: u8[>..] = [],
    script_file: u8[>..] = [],
    shots_dir: u8[>..] = [],
    shot_file: u8[>..] = [],
    record_file: u8[>..] = [],
    replay_file: u8[>..] = [],
    packets_dir: u8[>..] = [],
    other_wasm: u8[>..] = [],
    width: i64 = 960,
    height: i64 = 640,
    frames: i64 = -1,
    headless: bool = true,
    gpu: bool = false,
    browser: bool = false,
    clipboard: bool = false,
    verbose: bool = false,
}

fn load_game_and_catalog(
    dir: const u8[:],
    wasm_bytes: u8[>..]&,
    assets_dir: u8[>..]&,
    scene_path: u8[>..]&,
    cat: Catalog&,
    err: u8[>..]&,
    checkout: bool,
) -> bool {
    var wasm_path: u8[>..] = [];
    if !resolve_game_paths(dir, wasm_path, assets_dir, scene_path, err, checkout) {
        return false;
    }
    if !read_file(wasm_path, wasm_bytes) {
        err.append("cannot read ");
        err.append(wasm_path);
        return false;
    }
    var cat_path: u8[>..] = [];
    path_join(assets_dir, "catalog.json", cat_path);
    if !read_catalog_file(cat_path, cat, err) {
        return false;
    }
    return true;
}

fn save_fb_png(fb: const Framebuffer&, path: const u8[:]) -> bool {
    var png_bytes: u8[>..] = [];
    if !png_encode_rgba(fb.width, fb.height, fb.rgba, png_bytes) {
        return false;
    }
    return write_file(path, png_bytes);
}

fn read_script(opts: const RunOpts&, sc: ScriptRunner&, decl: Declarations&) -> bool {
    var err: u8[>..] = [];
    if opts.script_file.len > 0 || opts.script_text.len > 0 || opts.packets_dir.len > 0 {
        let dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
        if !read_declarations(decl,dir,err) {
            write_stderr(str("error: ",err,"\n")); return false;
        }
    }
    if opts.script_file.len > 0 {
        var stxt: u8[>..] = [];
        if !read_file(opts.script_file, stxt) {
            write_stderr("error: cannot read script file "); write_stderr(opts.script_file); write_stderr("\n");
            return false;
        }
        if !script_parse(sc, decl, stxt, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return false;
        }
    }
    if opts.script_text.len > 0 {
        if !script_parse(sc, decl, opts.script_text, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return false;
        }
    }
    return true;
}

fn replay_prepare(sess: PenSession&, m: const WasmModule&, vm: WasmVm&, frame: RecFrameSpan) -> bool {
    if !frame.restored { return true; }
    var empty: f32[>..] = [];
    var state: f32[>..] = [];
    if !session_request(sess, m, vm, OP_SNAPSHOT, empty, state) { return false; }
    session_accept(sess);
    return restore_game(sess, m, vm, state);
}

fn replay_loads(
    retained: RetainedScene&, sess: PenSession&, m: const WasmModule&, vm: WasmVm&, rec: const RecordingData&, idx: i64,
) -> bool {
    let frame = rec.frames[idx];
    for i in frame.load_count {
        let item = rec.loads[frame.load_start + i];
        if (item.schema as i64) != sess.schema { return false; }
        let state = rec.load_states[item.start..item.start + item.len];
        if item.kind == 0 {
            if !restore_game(sess, m, vm, state) { return false; }
            retained.started = false;
        } else {
            var response: f32[>..] = [];
            if !session_request(sess, m, vm, OP_LOAD_SCENE, state, response) { return false; }
            session_accept(sess);
        }
    }
    return true;
}

// =========================================================================
// `pen run` / `pen --game DIR` (headless playback, scripts, shots, mods, rewind, record/replay)
// =========================================================================

// Keep independent builders separate from all borrowed slices so that the
// device can clear its upload and readback buffers between pictures.
fn render_picture<Display>(fb: Framebuffer&, packet: const f32[:], lay: const PacketLayout&, assets: AssetStore&,
                           retained: const RetainedScene&, services: const HostServices&, dir: const u8[:],
                           graphics: GpuFrame&, renderer: GpuScene&, opts: const RunOpts&, events: EventRecord[>..]&,
                           catalog: const Catalog&) -> bool {
    if fb.width != opts.width || fb.height != opts.height { fb_init(fb,opts.width,opts.height); }
    prepare_frame_assets(dir,catalog,assets,packet,lay,retained,opts.gpu);
    if !opts.gpu { render_packet(fb,packet,lay,assets,retained); }
    else if !Display(WINDOW_GPU,events,fb.rgba,catalog,packet,lay,dir,graphics,renderer,assets,retained) {
        write_stderr("error: WebGPU frame failed\n");
        return false;
    }
    display_filter(fb,services);
    return true;
}

fn display_filter(fb: Framebuffer&, services: const HostServices&) {
    if services.simulate >= 0 { filter_picture(fb, services.simulate, 1.0, true); }
    else { filter_picture(fb, services.pref_color_filter, services.pref_filter_strength, false); }
}

fn cmd_run(opts: const RunOpts&) -> i64 {
    return run_game(opts) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        kind != WINDOW_GPU || gpu_present(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height,rgba)
    };
}

// The window adapter supplies input before the tick and receives the
// published picture after it. Both players share the session and services.
fn run_game<Display>(opts: const RunOpts&) -> i64 {
    let developing = opts.dev_dir.len > 0;
    var dev = Development {};
    if developing {
        if opts.replay_file.len > 0 { write_stderr("error: cannot reload during replay\n"); return 2; }
        let _,_ = dev_poll(dev,opts.dev_dir);
    }
    var module_a = WasmModule {};
    var module_b = WasmModule {};
    var vm_a = WasmVm {};
    var vm_b = WasmVm {};
    var session_a = PenSession {};
    var session_b = PenSession {};
    if opts.aot { session_a.aot_slot = 1; session_b.aot_slot = 2; }
    var bytes_a: u8[>..] = [];
    var bytes_b: u8[>..] = [];
    var cat_a = Catalog {};
    var cat_b = Catalog {};
    var scene_a = RetainedScene {};
    var scene_b = RetainedScene {};
    var slot_a = LiveGame { session_a,module_a,vm_a,bytes_a,cat_a,scene_a };
    var slot_b = LiveGame { session_b,module_b,vm_b,bytes_b,cat_b,scene_b };
    var active: LiveGame& = slot_a;
    var spare: LiveGame& = slot_b;
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var err: u8[>..] = [];

    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(target_dir, active.bytes, assets_dir, scene_path, active.cat, err, opts.checkout || developing) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    var asset_store = AssetStore {};
    load_assets(assets_dir, active.cat, asset_store);

    if !session_start(active.sess, active.code, active.vm, active.bytes) {
        write_stderr("error: "); write_stderr(active.sess.err); write_stderr("\n");
        return 1;
    }

    // Optional mod
    var has_mod = false;
    var mod_mod = WasmModule {};
    var mod_vm = WasmVm {};
    var pm = PenMod {};
    if opts.mod_path.len > 0 {
        var mod_bytes: u8[>..] = [];
        if !read_file(opts.mod_path, mod_bytes) {
            write_stderr("error: cannot read mod "); write_stderr(opts.mod_path); write_stderr("\n");
            return 1;
        }
        if !mod_load(pm, mod_mod, mod_vm, mod_bytes) {
            write_stderr("error: "); write_stderr(pm.err); write_stderr("\n");
            return 1;
        }
        has_mod = true;
    }

    var data_dir: u8[>..] = [];
    if opts.data_dir.len > 0 { data_dir.append(opts.data_dir); }
    else { settings_directory(target_dir, data_dir); }
    var quicksave: u8[>..] = [];
    var edited: u8[>..] = [];
    path_join(data_dir, "quicksave.bin", quicksave);
    path_join(data_dir, "main.scene", edited);
    var empty_f32: f32[>..] = [];
    var initial: f32[>..] = [];
    var response: f32[>..] = [];
    let resumed = opts.replay_file.len == 0 && read_saved(quicksave, active.sess.schema, initial);
    if opts.replay_file.len == 0 {
        let op = if resumed { OP_RESTORE } else { OP_CREATE };
        if !session_request(active.sess, active.code, active.vm, op, initial, response) {
            write_stderr("error: could not initialize game: "); write_stderr(active.sess.err); write_stderr("\n");
            return 1;
        }
        session_accept(active.sess);
        if !resumed && active.sess.has_scenes {
            let path = if file_exists(edited) { edited[..] } else { scene_path[..] };
            if read_saved(path, active.sess.schema, initial) {
                if !session_request(active.sess, active.code, active.vm, OP_LOAD_SCENE, initial, response) {
                    write_stderr("error: startup scene refused\n"); return 1;
                }
                session_accept(active.sess);
            }
        }
    }

    // Optional replay mode
    var replay_mode = false;
    var history = RecordingData {};
    if opts.replay_file.len > 0 {
        var rraw: u8[>..] = [];
        if !read_file(opts.replay_file, rraw) {
            write_stderr("error: cannot read recording "); write_stderr(opts.replay_file); write_stderr("\n");
            return 1;
        }
        if !read_replay(rraw, history, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        if history.schema != active.sess.schema {
            write_stderr("error: recording schema mismatch\n");
            return 1;
        }
        if !session_request(active.sess, active.code, active.vm, OP_RESTORE, history.start_state, response) {
            write_stderr("error: failed to restore recording start state\n");
            return 1;
        }
        session_accept(active.sess);
        replay_mode = true;
    }

    var sc = ScriptRunner {};
    var decl = Declarations {};
    if !read_script(opts,sc,decl) { return 1; }
    let has_script = sc.steps.len > 0;
    let max_frames: i64 = if replay_mode {
        history.frames.len
    } else if opts.frames >= 0 {
        opts.frames
    } else if !opts.headless || developing {
        2147483647
    } else if has_script {
        1000000
    } else {
        1
    };

    // Keep a single history for rewind and recording. Serialize only the
    // surviving branch, including any saves loaded between input ticks.
    let recording_active = opts.record_file.len > 0;
    var tl = Timeline {};
    var gpu_scene = GpuScene {};
    if opts.gpu {
        gpu_scene.fields.resize(active.cat.materials.len,FieldImage {});
        // The initial snapshot follows an accepted validation frame. Its
        // simulation has already run, but it advanced the display clock.
        if replay_mode { gpu_scene.post.effects.frame = 1; }
    }
    var startup_loading = false;
    if !replay_mode {
        // GameRuntime::new validates a zero-time startup frame before
        // capturing the first moment. It never enters the input recording.
        var starting: EventRecord[>..] = [];
        starting.push(ev_make(EV_SESSION_STARTED, if resumed { 1.0 } else { 0.0 }, 0.0, 0.0, 0.0));
        var input: f32[>..] = [];
        var output: f32[>..] = [];
        if !encode_input_frame(0.0, opts.width, opts.height, starting, empty_f32, input) ||
           !session_request(active.sess, active.code, active.vm, OP_FRAME, input, output) {
            write_stderr("error: startup frame failed: "); write_stderr(active.sess.err); write_stderr("\n");
            return 1;
        }
        let first = validate_scene(active.scene,output, active.sess.schema, active.cat, err);
        if !first.valid {
            write_stderr("error: invalid startup frame: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        session_accept(active.sess);
        if opts.gpu { mesh_updates(gpu_scene,output,first,0.0); }
        startup_loading = output[HDR_LOADING] != 0.0;
        history.schema = active.sess.schema;
        if active.sess.has_scenes {
            var scene: f32[>..] = [];
            if !session_request(active.sess, active.code, active.vm, OP_SCENE, empty_f32, scene) {
                write_stderr("error: could not read initial scene\n"); return 1;
            }
            session_accept(active.sess);
            rec_put_u32(history.scene_header, 1);
            rec_put_u32(history.scene_header, 1);
            rec_put_lanes(history.scene_header, scene);
        }
        if !session_request(active.sess, active.code, active.vm, OP_SNAPSHOT, empty_f32, history.start_state) {
            write_stderr("error: could not snapshot initial game state\n");
            return 1;
        }
        session_accept(active.sess);
        timeline_push_moment(tl, 0, history.start_state,1,0.0);
    }

    var fb = Framebuffer {};
    var graphics = GpuFrame {};
    let need_render = !opts.headless || opts.shots_dir.len > 0 || opts.shot_file.len > 0;
    if need_render {
        fb_init(fb, opts.width, opts.height);
        if opts.shots_dir.len > 0 {
            let _ = make_dir(opts.shots_dir);
        }
    }

    var svcs = HostServices {};
    services_init(svcs, assets_dir, opts.browser);
    svcs.clipboard = opts.clipboard && !opts.headless && !opts.browser;
    load_settings(svcs, data_dir);
    var kh = KernelHost {};
    var k_vm = WasmVm {};
    kernel_init(kh, active.code);

    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var front: f32[>..] = [];
    var back: f32[>..] = [];
    var render_pkt: f32[>..]& = back;
    var last_pkt: f32[>..]& = front;
    var last_lay = empty_layout();
    var pictured = false;
    var frames_run: i64 = 0;
    var shots_written: i64 = 0;
    var rejected_frames: i64 = 0;

    let t_start = clock_ns();

    for fidx in max_frames {
        if has_script && !replay_mode && opts.frames < 0 && script_done(sc) {
            break;
        }
        var reloaded = false;
        var refreshed = false;
        if developing {
            if opts.headless { dev_pace(dev); }
            let program,art = dev_poll(dev,opts.dev_dir);
            if dev.stopped { break; }
            if program {
                var layout = empty_layout();
                if replace_program(active,spare,target_dir,opts.width,opts.height,render_pkt,layout,history,tl,opts.gpu) {
                    let old: LiveGame& = active;
                    active .= spare;
                    spare .= old;
                    let previous: f32[>..]& = last_pkt;
                    last_pkt .= render_pkt;
                    render_pkt .= previous;
                    last_lay = layout;
                    startup_loading = last_pkt[HDR_LOADING] != 0.0;
                    services_forget(svcs);
                    kernel_fence(kh);
                    kernel_init(kh,active.code);
                    reloaded = true;
                    write_stderr(str("game reloaded at frame ",frames_run,", state preserved\n"));
                }
            }
            if art && !reloaded {
                var why: u8[>..] = [];
                if replace_assets(active,spare.cat,assets_dir,opts.width,opts.height,last_pkt,last_lay,opts.gpu,why) {
                    refreshed = true;
                    write_stderr(str("assets reloaded at frame ",frames_run,"\n"));
                } else { write_stderr(str("asset reload rejected: ",why,"\n")); }
            }
            if reloaded || refreshed {
                pictured = false;
                load_assets(assets_dir,active.cat,asset_store);
                services_reload_text(svcs,assets_dir);
                if opts.gpu {
                    let elapsed = gpu_scene.elapsed;
                    let display_frame = gpu_scene.post.effects.frame;
                    mesh_reset(graphics,gpu_scene,active.cat.materials.len);
                    if last_lay.valid { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
                    if refreshed {
                        gpu_scene.elapsed = elapsed;
                        gpu_scene.post.effects.frame = display_frame;
                    }
                }
            }
        }
        events.clear();
        if !opts.headless {
            if !Display(WINDOW_POLL,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                         graphics,gpu_scene,asset_store,active.scene) { break; }
        }
        var cap_strip: i64 = 0;
        let dt = if frames_run == 0 || reloaded { 0.0 } else { 1.0 / 60.0 };

        if replay_mode {
            let rf = history.frames[fidx];
            if fidx > 0 && !replay_prepare(active.sess, active.code, active.vm, rf) {
                write_stderr("error: failed to restore recording checkpoint\n");
                return 1;
            }
            if rf.restored { active.scene.started = false; }
            input_pkt.clear();
            for i in rf.input_len {
                input_pkt.push(history.inputs_pool[rf.input_start + i]);
            }
        } else {
            if has_script {
                script_tick(sc, opts.width, events);
            }

            if sc.rewind_frames > 0 && history.frames.len > 0 {
                var target = history.frames.len - sc.rewind_frames;
                if target < 0 { target = 0; }
                // Restore strictly before the target so its last visible frame is redrawn.
                var m_idx: i64 = 0;
                for mi in tl.moments.len {
                    if tl.moments[mi].frame_idx < target { m_idx = mi; }
                }
                let mom = tl.moments[m_idx];
                if !restore_game(active.sess, active.code, active.vm, tl.states_pool[mom.state_start..mom.state_start + mom.state_len]) {
                    write_stderr("error: could not restore rewind checkpoint\n");
                    return 1;
                }
                services_forget(svcs);
                kernel_fence(kh);
                retained_clear(active.scene);
                if opts.gpu {
                    mesh_forget(gpu_scene);
                    gpu_scene.elapsed = mom.elapsed;
                    gpu_scene.post.effects.frame = mom.display_frame;
                }
                last_lay = empty_layout();
                pictured = false;
                last_pkt.clear();
                if mom.frame_idx < target { history.frames[mom.frame_idx].restored = true; }
                for idx in mom.frame_idx..target {
                    let rf = history.frames[idx];
                    if idx > mom.frame_idx && !replay_prepare(active.sess, active.code, active.vm, rf) {
                        write_stderr("error: failed to restore recorded checkpoint\n");
                        return 1;
                    }
                    if rf.restored { active.scene.started = false; }
                    let inp = history.inputs_pool[rf.input_start..rf.input_start + rf.input_len];
                    if !session_request(active.sess, active.code, active.vm, OP_FRAME, inp, render_pkt) {
                        write_stderr("error: rewind frame failed\n");
                        return 1;
                    }
                    var rverr: u8[>..] = [];
                    let rlay = validate_scene(active.scene,render_pkt, active.sess.schema, active.cat, rverr);
                    if rlay.valid {
                        session_accept(active.sess);
                        if opts.gpu { mesh_updates(gpu_scene,render_pkt,rlay,inp[0]); }
                        let previous: f32[>..]& = last_pkt;
                        last_pkt .= render_pkt;
                        render_pkt .= previous;
                        last_lay = rlay;
                    }
                    if !replay_loads(active.scene,active.sess, active.code, active.vm, history, idx) {
                        write_stderr("error: could not apply load during rewind\n");
                        return 1;
                    }
                }
                rec_truncate(history, target);
                timeline_truncate(tl, m_idx + 1);
                sc.paused = true;
            }

            if sc.has_save || sc.has_report {
                var state: f32[>..] = [];
                if !session_request(active.sess, active.code, active.vm, OP_SNAPSHOT, empty_f32, state) {
                    write_stderr("error: save snapshot failed\n");
                    return 1;
                }
                session_accept(active.sess);
                var bytes: u8[>..] = [];
                encode_save_file(active.sess.schema, state, bytes);
                if sc.has_report {
                    var path: u8[>..] = [];
                    if sc.report_path.len > 0 {
                        path.append(sc.report_path);
                    } else {
                        path.append(data_dir);
                        format(path, "/reports/report-", time_ns(), ".penbug");
                    }
                    if !write_report(path, active.bytes, history, tl, bytes, rejected_frames, hash_published_frame(last_pkt,last_lay,active.scene)) {
                        write_stderr("error: could not write bug report\n"); return 1;
                    }
                    write_stderr(str("bug report written to ", path,"\n"));
                } else if !write_file(sc.save_path, bytes) { write_stderr("error: save write failed\n"); return 1; }
            }

            if sc.has_load {
                var bytes: u8[>..] = [];
                if !read_file(sc.load_path, bytes) { write_stderr("error: cannot read save\n"); return 1; }
                var state: f32[>..] = [];
                let schema, ok = decode_save_file(bytes, state, err);
                if !ok || schema != active.sess.schema || !restore_game(active.sess, active.code, active.vm, state) {
                    write_stderr("error: invalid or incompatible save\n");
                    return 1;
                }
                services_forget(svcs);
                kernel_fence(kh);
                active.scene.started = false;
                rec_push_save(history, state);
                let at = history.frames.len;
                if tl.moments[tl.moments.len - 1].frame_idx == at {
                    timeline_truncate(tl, tl.moments.len - 1);
                }
                timeline_push_moment(tl,at,state,gpu_scene.post.effects.frame,gpu_scene.elapsed);
            }

            if !sc.paused || sc.advancing {
                // The platform queues startup preferences and completed asset
                // loads before script input. Only loading overlays request Ready.
                var queued: EventRecord[>..] = [];
                services_take_answers(svcs, queued);
                if frames_run == 0 || reloaded || refreshed {
                    let loaded = active.cat.meshes.len + active.cat.materials.len + asset_store.dependencies.len;
                    for _ in loaded { queued.push(ev_make(EV_ASSET_CHANGED, 0.0, 0.0, 0.0, 0.0)); }
                    if startup_loading { queued.push(ev_make(EV_RENDERER_READY, 0.0, 0.0, 0.0, 0.0)); }
                }
                if queued.len > 0 {
                    for ev in events { queued.push(ev); }
                    events.clear();
                    for ev in queued { events.push(ev); }
                }
                actions_map_events(svcs, events);
                if !encode_input_frame(dt, opts.width, opts.height, events, empty_f32, input_pkt) {
                    write_stderr("error: invalid input or too many events\n");
                    return 1;
                }
                if has_mod {
                    if !mod_apply_frame(pm, mod_mod, mod_vm, frames_run, input_pkt) {
                        write_stderr("error: mod failed: "); write_stderr(pm.err); write_stderr("\n");
                        return 1;
                    }
                }
                cap_strip = kernel_splice_live_events(kh, input_pkt);
            }
        }

        if !sc.paused || sc.advancing {
            if !session_request(active.sess, active.code, active.vm, OP_FRAME, input_pkt, render_pkt) {
                write_stderr("error: frame "); write_stderr(active.sess.err); write_stderr("\n");
                return 1;
            }
            var verr: u8[>..] = [];
            let lay = validate_scene(active.scene,render_pkt, active.sess.schema, active.cat, verr);
            if lay.valid {
                session_accept(active.sess);
                if opts.gpu { mesh_updates(gpu_scene,render_pkt,lay,input_pkt[0]); }
                if !replay_mode {
                    services_answer_frame(svcs, render_pkt, lay, active.cat);
                    let start = lay.preferences_start;
                    if !keep_settings(svcs, data_dir, render_pkt[start..start+lay.preferences_lanes]) { return 1; }
                    kernel_submit(kh, active.code, k_vm, render_pkt, lay);
                }
                services_rendered(svcs, render_pkt, lay, active.cat, dt);
                // Keep the published packet intact until another frame is
                // accepted. Only a report or the final summary needs its hash.
                let previous: f32[>..]& = last_pkt;
                last_pkt .= render_pkt;
                render_pkt .= previous;
                last_lay = lay;
                pictured = false;
            } else {
                // Session Protocol v2: renderer rejection sends published=0 on next request; no rollback.
                rejected_frames += 1;
                write_stderr("warning: rejected frame: "); write_stderr(verr); write_stderr("\n");
            }

            // Law #6: strip live-only unrecorded CAP events before timeline/recording!
            if cap_strip > 0 {
                strip_trailing_input_events(input_pkt, cap_strip);
            }
            frames_run += 1;
            if replay_mode {
                if !replay_loads(active.scene,active.sess, active.code, active.vm, history, fidx) {
                    write_stderr("error: could not apply recorded load\n");
                    return 1;
                }
            } else {
                rec_push_frame(history, input_pkt);
                if lay.valid && (lay.scene_save_requested || lay.scene_load_requested || lay.save_requested || lay.load_requested) {
                    let ok, loaded = player_requests(active.scene, active.sess, active.code, active.vm, history, lay,
                                                      quicksave, edited, scene_path);
                    if !ok { return 1; }
                    if loaded {
                        services_forget(svcs);
                        kernel_fence(kh);
                    }
                }
                if !opts.headless && !has_script && !recording_active {
                    // A continuous live player without rewind need not keep
                    // past input or snapshots for the life of the tab.
                    rec_truncate(history,0);
                } else if lay.valid && (history.frames.len % MOMENT_INTERVAL) == 0 {
                    var msnap: f32[>..] = [];
                    if !session_request(active.sess, active.code, active.vm, OP_SNAPSHOT, empty_f32, msnap) {
                        write_stderr("error: checkpoint failed\n");
                        return 1;
                    }
                    session_accept(active.sess);
                    timeline_push_moment(tl,history.frames.len,msnap,gpu_scene.post.effects.frame,gpu_scene.elapsed);
                }
            }
        }

        let presenting = !opts.headless && active.sess.published && (!sc.paused || sc.advancing);
        if last_lay.valid && (presenting || sc.has_shot) {
            if !pictured && !render_picture<Display>(fb,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                                      graphics,gpu_scene,opts,events,active.cat) { return 1; }
            pictured = true;
            if presenting && !Display(WINDOW_SHOW,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                         graphics,gpu_scene,asset_store,active.scene) { break; }
        }
        if sc.has_shot && last_lay.valid {
            var spath: u8[>..] = [];
            if opts.shots_dir.len > 0 {
                var fname: u8[>..] = [];
                fname.append(sc.shot_name);
                if !ends_with(fname, ".png") { fname.append(".png"); }
                path_join(opts.shots_dir, fname, spath);
            } else {
                spath.append(sc.shot_name);
                if !ends_with(spath, ".png") { spath.append(".png"); }
            }
            if save_fb_png(fb, spath) {
                shots_written += 1;
                if opts.verbose { write_stderr(str("wrote shot ", spath,"\n")); }
            }
        }

        if last_lay.valid && last_lay.exit_requested {
            break;
        }
        if sc.quit_hit {
            break;
        }
    }

    if opts.shot_file.len > 0 && last_lay.valid {
        if !pictured {
            if !render_picture<Display>(fb,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                                      graphics,gpu_scene,opts,events,active.cat) { return 1; }
        }
        if save_fb_png(fb, opts.shot_file) {
            shots_written += 1;
        }
    }

    if recording_active {
        var rec_bytes: u8[>..] = [];
        rec_encode(history, rec_bytes);
        if !write_file(opts.record_file, rec_bytes) {
            write_stderr("error: could not write input recording\n");
            return 1;
        }
    }

    if !session_stop(active.sess, active.code, active.vm) {
        write_stderr("error: "); write_stderr(active.sess.err); write_stderr("\n");
        return 1;
    }
    let elapsed_ms = ((clock_ns() - t_start) as f64) / 1000000.0;

    var hhex: u8[>..] = [];
    append_hex_u64(hhex, hash_published_frame(last_pkt,last_lay,active.scene));
    let summary = str("frames=", frames_run, " schema=", active.sess.schema, " fnv1a=", hhex,
          " sprites=", last_lay.sprites_count, " draws=", last_lay.draws_count,
          " shots=", shots_written, " rejected=", rejected_frames, " ms=", elapsed_ms);
    if opts.headless && opts.gpu {
        // Wait for the device to release stdin before switching back to CLI output.
        send_word(0);
        var ack: u8[>..] = [];
        if !read_exact(ack,4) || binary::u32le(ack,0) != 0 { return 1; }
    }
    if opts.headless { print(summary); } else { write_stderr(str(summary,"\n")); }
    return 0;
}

// =========================================================================
// Packet capture and guest benchmarks use the same scripted input.
// =========================================================================

// Delete only previous numeric captures, leaving other files alone.
fn clean_capture_dir(dir: const u8[:]) -> bool {
    if !make_dir(dir) { return false; }
    var list: u8[>..] = [];
    if !list_dir(dir,list) { return false; }
    var start: i64 = 0;
    for i in list.len+1 {
        if i < list.len && list[i] != '\n' { continue; }
        let name = list[start..i];
        start = i+1;
        if name.len < 9 || name[name.len-4..] != ".f32" { continue; }
        var numeric = true;
        for c in name[..name.len-4] {
            if c < '0' || c > '9' { numeric = false; break; }
        }
        if numeric && !delete_file(str(dir,"/",name)) { return false; }
    }
    return true;
}

fn capture_frame(dir: const u8[:], frame: i64, input: const f32[:], packet: const f32[:],
                 lay: const PacketLayout&, scene: const RetainedScene&, hashes: u8[>..]&) -> bool {
    let digits = str(frame);
    var file: u8[>..] = [];
    for _ in digits.len..5 { file.push('0'); }
    format(file,digits,".f32");
    // All packet-producing targets are little-endian. Hash precisely the
    // same bytes as we write, without re-encoding each f32 twice.
    let a = bytes_of(input);
    let b = bytes_of(packet);
    if !write_file(str(dir,"/input/",file),a) || !write_file(str(dir,"/output/",file),b) { return false; }
    format(hashes,frame," ");
    let in_sha = sha256_bytes(a);
    let out_sha = sha256_bytes(b);
    append_sha256_hex(hashes,in_sha);
    hashes.push(' ');
    append_sha256_hex(hashes,out_sha);
    hashes.push(' ');
    append_hex_u64(hashes,hash_published_frame(packet,lay,scene));
    hashes.push('\n');
    return true;
}

fn packet_session(opts: const RunOpts&, sess: PenSession&, game_mod: const WasmModule&,
                  cat: const Catalog&, scene_path: const u8[:], best: BenchMetrics&) -> i64 {
    let capture = opts.packets_dir.len > 0;
    var sc = ScriptRunner {};
    var decl = Declarations {};
    if !read_script(opts,sc,decl) { return 1; }
    var game_vm = WasmVm {};
    if !session_open(sess,game_mod,game_vm) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    var has_mod = false;
    var mod_mod = WasmModule {};
    var mod_vm = WasmVm {};
    var pm = PenMod {};
    if opts.mod_path.len > 0 {
        var mod_bytes: u8[>..] = [];
        if !read_file(opts.mod_path, mod_bytes) || !mod_load(pm, mod_mod, mod_vm, mod_bytes) {
            write_stderr("error: failed to load mod\n");
            return 1;
        }
        has_mod = true;
    }

    var empty_f32: f32[>..] = [];
    var resp: f32[>..] = [];
    if !session_request(sess, game_mod, game_vm, OP_CREATE, empty_f32, resp) {
        write_stderr("error: Create failed: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
    }
    session_accept(sess);

    if scene_path.len > 0 && file_exists(scene_path) {
        var sraw: u8[>..] = [];
        if read_file(scene_path, sraw) {
            var slanes: f32[>..] = [];
            var serr: u8[>..] = [];
            let ssc, sok = decode_save_file(sraw, slanes, serr);
            if sok && ssc == sess.schema {
                if !session_request(sess, game_mod, game_vm, OP_LOAD_SCENE, slanes, resp) {
                    write_stderr(str("error: loading scene: ",sess.err,"\n")); return 1;
                }
                session_accept(sess);
            }
        }
    }

    if capture {
        let dir = opts.packets_dir[..];
        let extensions = str(dir,"/extensions.jsonl");
        if !make_dir(dir) || !clean_capture_dir(str(dir,"/input")) || !clean_capture_dir(str(dir,"/output")) ||
           (file_exists(extensions) && !delete_file(extensions)) || !write_file(str(dir,"/schema.txt"),str(sess.schema)) {
            write_stderr(str("error: cannot prepare packet directory ",dir,"\n")); return 1;
        }
    }

    let scripted = opts.frames < 0 && sc.steps.len > 0;
    let total_frames = if opts.frames >= 0 { opts.frames } else { 120 };
    var samples: f64[>..] = [];
    var snapshots: f64[>..] = [];
    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var render_pkt: f32[>..] = [];
    var hashes: u8[>..] = [];
    var retained = RetainedScene {};
    var i: i64 = 0;
    while (scripted && !script_done(sc)) || (!scripted && i < total_frames) {
        events.clear();
        if i == 0 {
            events.push(ev_make(EV_SESSION_STARTED,0.0,0.0,0.0,0.0));
            events.push(ev_make(EV_RENDERER_READY,0.0,0.0,0.0,0.0));
        }
        if sc.steps.len > 0 { script_tick(sc,opts.width,events); }
        let dt = if i == 0 { 0.0 } else { 1.0/60.0 };
        if !encode_input_frame(dt,opts.width,opts.height,events,empty_f32,input_pkt) {
            write_stderr("error: invalid input frame\n"); return 1;
        }
        if has_mod { let _ = mod_apply_frame(pm,mod_mod,mod_vm,i,input_pkt); }
        let start = clock_ns();
        if !session_request(sess,game_mod,game_vm,OP_FRAME,input_pkt,render_pkt) {
            write_stderr(str("error: frame ",i,": ",sess.err,"\n")); return 1;
        }
        let elapsed_ms = ((clock_ns()-start) as f64)/1000000.0;
        if i >= BENCH_WARMUP { samples.push(elapsed_ms); }
        session_accept(sess);
        var err: u8[>..] = [];
        let lay = validate_scene(retained,render_pkt,sess.schema,cat,err);
        if !lay.valid {
            write_stderr(str("error: invalid frame packet: ",err," (frame ",i,")\n")); return 1;
        }
        if capture {
            if !capture_frame(opts.packets_dir,i,input_pkt,render_pkt,lay,retained,hashes) ||
               !write_sections(opts.packets_dir,i,render_pkt,lay,decl) {
                write_stderr(str("error: cannot write frame ",i," to ",opts.packets_dir,"\n")); return 1;
            }
        } else if (i+1)%MOMENT_INTERVAL == 0 {
            let then = clock_ns();
            if !session_request(sess,game_mod,game_vm,OP_SNAPSHOT,empty_f32,resp) {
                write_stderr(str("error: snapshot at frame ",i,": ",sess.err,"\n")); return 1;
            }
            snapshots.push(((clock_ns()-then) as f64)/1000000.0);
            session_accept(sess);
        }
        i += 1;
    }
    if samples.len > 0 { bench_samples(best,samples,snapshots); }
    if capture {
        if !session_request(sess,game_mod,game_vm,OP_SNAPSHOT,empty_f32,resp) {
            write_stderr("error: failed to snapshot final packet state\n"); return 1;
        }
        session_accept(sess);
        var bytes: u8[>..] = [];
        encode_save_file(sess.schema,resp,bytes);
        if !write_file(str(opts.packets_dir,"/native.snapshot"),bytes) ||
           !write_file(str(opts.packets_dir,"/hashes.txt"),hashes) {
            write_stderr(str("error: cannot write packet results to ",opts.packets_dir,"\n")); return 1;
        }
    }
    if !session_stop(sess,game_mod,game_vm) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    if capture {
        print("wrote ",i," frame packet pairs to ",opts.packets_dir," (schema=",sess.schema,")");
    }
    return 0;
}

fn cmd_packets(opts: const RunOpts&, timing: const BenchOptions&) -> i64 {
    var wasm: u8[>..] = [];
    var path: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var cat = Catalog {};
    var sess = PenSession {};
    var game_mod = WasmModule {};
    var best = BenchMetrics {};
    let dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !resolve_game_paths(dir,path,assets_dir,scene_path,sess.err,opts.checkout) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    let started = clock_ns();
    if !read_file(path,wasm) { write_stderr(str("error: cannot read ",path,"\n")); return 1; }
    if opts.aot { sess.aot_slot = 1; }
    if !decode_game(sess,game_mod,wasm) || (opts.aot && !aot_compile(sess,wasm,game_mod)) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    keep_best(best,3,((clock_ns()-started) as f64)/1000000.0);
    if !read_catalog_file(str(assets_dir,"/catalog.json"),cat,sess.err) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    for _ in timing.runs {
        if packet_session(opts,sess,game_mod,cat,scene_path,best) != 0 { return 1; }
    }
    if opts.packets_dir.len == 0 && !bench_report(timing,best,wasm,opts.frames,opts.aot) { return 1; }
    return 0;
}

// =========================================================================
// `pen inspect FILE` (.wasm, .penrec, GDEVSAVE, or .f32 packet)
// =========================================================================

fn cmd_inspect(path: const u8[:]) -> i64 {
    var raw: u8[>..] = [];
    if !read_file(path, raw) {
        write_stderr("error: cannot read "); write_stderr(path); write_stderr("\n");
        return 1;
    }
    // Wasm module
    if raw.len >= 4 && raw[0] == 0x00 && raw[1] == 0x61 && raw[2] == 0x73 && raw[3] == 0x6d {
        var m = WasmModule {};
        if !decode_wasm_module(raw, m) {
            write_stderr("error: invalid wasm: "); write_stderr(m.err); write_stderr("\n");
            return 1;
        }
        let abi_name = if m.abi_kind == ABI_PEN_GUEST_1 { "pen:guest/1" }
                       else if m.abi_kind == ABI_SQUID { "squid:abi" }
                       else if m.abi_kind == ABI_MOD { "pen:mod" }
                       else { "unknown" };
        let sha = sha256_bytes(raw);
        var sha_hex: u8[>..] = [];
        append_sha256_hex(sha_hex, sha);
        print("file: ", path, " (", raw.len, " bytes)");
        print("sha256: ", sha_hex);
        print("abi: ", abi_name, " v", m.abi_version);
        print("types: ", m.types.len, " imports: ", m.imports.len, " funcs: ", m.funcs.len,
              " bytecode_words: ", m.code.len);
        print("memory: min=", m.mem_min, " pages max=", m.mem_max, " pages tables=", m.tables.len,
              " globals=", m.globals.len);
        print("tests: ", m.tests.len, " traps: ", m.traps.len, " kernels: ", m.kernels.len,
              " processes: ", m.processes.len, " invocation_finish: ", m.has_invocation_finish);
        for km in m.kernels {
            print("  kernel[", km.id as i64, "]: ", mod_str(m, km.name_span),
                  " flags=", km.flags as i64, " in_stride=", km.in_schema.stride as i64,
                  " out_stride=", km.out_schema.stride as i64, " has_ctx=", km.has_ctx);
        }
        for pr in m.processes {
            print("  process: ", mod_str(m, pr.name_span), " init=", mod_str(m, pr.init_export_span),
                  " step=", mod_str(m, pr.step_export_span));
        }
        for imp in m.imports {
            print("  import: ", mod_str(m, imp.mod_span), "::", mod_str(m, imp.name_span));
        }
        for ex in m.exports {
            print("  export: ", mod_str(m, ex.name_span), " (kind=", ex.kind as i64, " idx=", ex.index, ")");
        }
        return 0;
    }
    // Recording (.penrec)
    if raw.len >= 8 && str_eq(raw[0..6], "PENREC") {
        var rec = RecordingData {};
        var err: u8[>..] = [];
        if !rec_decode(raw, rec, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        print("recording: ", path, " schema=", rec.schema, " start_state=", rec.start_state.len,
              " frames=", rec.frames.len);
        return 0;
    }
    // GDEVSAVE snapshot
    if raw.len >= 8 && str_eq(raw[0..8], "GDEVSAVE") {
        var st: f32[>..] = [];
        var err: u8[>..] = [];
        let sc, ok = decode_save_file(raw, st, err);
        if !ok {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        print("save: ", path, " schema=", sc, " lanes=", st.len);
        return 0;
    }
    // Raw .f32 packet
    if (raw.len & 3) == 0 && raw.len >= 4 {
        var lanes: f32[>..] = [];
        if read_f32_file(path, lanes) {
            let fnv = hash_canonical_render_packet(lanes);
            var hhex: u8[>..] = [];
            append_hex_u64(hhex, fnv);
            let sha = sha256_bytes(raw);
            var shex: u8[>..] = [];
            append_sha256_hex(shex, sha);
            print("f32 packet: ", path, " lanes=", lanes.len, " fnv1a=", hhex, " sha256=", shex);
            if lanes.len >= PACKET_HEADER_FLOATS && lanes[HDR_MAGIC] == PACKET_MAGIC {
                print("  render header: schema=", lanes[HDR_SCHEMA] as! i64,
                      " draws=", lanes[HDR_DRAW_COUNT] as! i64,
                      " sprites=", lanes[HDR_SPRITE_COUNT] as! i64,
                      " sounds=", lanes[HDR_SOUND_COUNT] as! i64,
                      " lights=", lanes[HDR_LIGHT_COUNT] as! i64,
                      " instances=", lanes[HDR_INSTANCE_COUNT] as! i64);
            }
            return 0;
        }
    }
    write_stderr("error: unrecognized file format: "); write_stderr(path); write_stderr("\n");
    return 1;
}

// =========================================================================
// `pen diverge RECORDING` (determinism check / divergence bisection)
// =========================================================================

fn cmd_diverge(opts: const RunOpts&) -> i64 {
    var rraw: u8[>..] = [];
    if !read_file(opts.replay_file, rraw) {
        write_stderr("error: cannot read recording "); write_stderr(opts.replay_file); write_stderr("\n");
        return 1;
    }
    var rec = RecordingData {};
    var err: u8[>..] = [];
    if !read_replay(rraw, rec, err) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    var wasm_a: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var cat = Catalog {};
    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(target_dir, wasm_a, assets_dir, scene_path, cat, err, opts.checkout) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }
    var wasm_b: u8[>..] = [];
    if opts.other_wasm.len > 0 {
        if !read_file(opts.other_wasm, wasm_b) {
            write_stderr("error: cannot read --other "); write_stderr(opts.other_wasm); write_stderr("\n");
            return 1;
        }
    } else {
        wasm_b.append(wasm_a);
    }

    var mod_a = WasmModule {}; var vm_a = WasmVm {}; var sess_a = PenSession {};
    var mod_b = WasmModule {}; var vm_b = WasmVm {}; var sess_b = PenSession {};
    if opts.aot { sess_a.aot_slot = 1; sess_b.aot_slot = 2; }
    if !session_start(sess_a, mod_a, vm_a, wasm_a) || !session_start(sess_b, mod_b, vm_b, wasm_b) {
        write_stderr("error: failed to start sessions for diverge\n");
        return 1;
    }
    if rec.schema != sess_a.schema || rec.schema != sess_b.schema ||
       !restore_game(sess_a, mod_a, vm_a, rec.start_state) || !restore_game(sess_b, mod_b, vm_b, rec.start_state) {
        write_stderr("error: could not restore recording in both guests\n");
        return 1;
    }

    var inp: f32[>..] = [];
    var out_a: f32[>..] = [];
    var out_b: f32[>..] = [];
    var retained_a = RetainedScene {};
    var retained_b = RetainedScene {};
    for i in rec.frames.len {
        let rf = rec.frames[i];
        if i > 0 && (!replay_prepare(sess_a, mod_a, vm_a, rf) || !replay_prepare(sess_b, mod_b, vm_b, rf)) {
            write_stderr("error: could not restore recording checkpoint in both guests\n");
            return 1;
        }
        inp.clear();
        for k in rf.input_len { inp.push(rec.inputs_pool[rf.input_start + k]); }
        if !session_request(sess_a, mod_a, vm_a, OP_FRAME, inp, out_a) || !session_request(sess_b, mod_b, vm_b, OP_FRAME, inp, out_b) {
            write_stderr("error: diverge frame failed\n");
            return 1;
        }
        var err_a: u8[>..] = [];
        var err_b: u8[>..] = [];
        if rf.restored { retained_a.started = false; retained_b.started = false; }
        let layout_a = validate_scene(retained_a,out_a, sess_a.schema, cat, err_a);
        let layout_b = validate_scene(retained_b,out_b, sess_b.schema, cat, err_b);
        if layout_a.valid { session_accept(sess_a); }
        if layout_b.valid { session_accept(sess_b); }
        let ha = if layout_a.valid { hash_published_frame(out_a,layout_a,retained_a) } else { 0 as u64 };
        let hb = if layout_b.valid { hash_published_frame(out_b,layout_b,retained_b) } else { 0 as u64 };
        if !replay_loads(retained_a,sess_a, mod_a, vm_a, rec, i) || !replay_loads(retained_b,sess_b, mod_b, vm_b, rec, i) {
            write_stderr("error: could not apply recorded loads in both guests\n");
            return 1;
        }
        if layout_a.valid != layout_b.valid || ha != hb {
            var ah: u8[>..] = []; var bh: u8[>..] = [];
            append_hex_u64(ah, ha); append_hex_u64(bh, hb);
            print("DIVERGED at frame ", i, ": a=", ah, " b=", bh);
            let _ = session_stop(sess_a, mod_a, vm_a);
            let _ = session_stop(sess_b, mod_b, vm_b);
            return 1;
        }
    }
    let done_a = session_stop(sess_a, mod_a, vm_a);
    let done_b = session_stop(sess_b, mod_b, vm_b);
    if !done_a || !done_b { return 1; }
    print("IDENTICAL across all ", rec.frames.len, " frames");
    return 0;
}

// =========================================================================
// `pen new DIR` (scaffold a minimal Pen project)
// =========================================================================

fn write_scaffold(dir: const u8[:], file: const u8[:], data: const u8[:]) -> bool {
    let path = str(dir,"/",file);
    if write_file(path,data) { return true; }
    write_stderr(str("error: cannot write ",path,"\n"));
    return false;
}

fn cmd_new(dir: const u8[:], name_in: const u8[:], plugin: const u8[:], entry: const u8[:]) -> i64 {
    if (plugin.len > 0 || entry.len > 0) && (!safe_relative(plugin) || contains(plugin,'/') || !safe_relative(entry)) {
        write_stderr("error: use --plugin NAME with --entry RELATIVE_PATH\n");
        return 2;
    }
    let name = if name_in.len > 0 { name_in } else { path_stem(dir) };
    let assets_dir = str(dir,"/src/assets");
    if file_exists(str(dir,"/pen.json")) || is_dir(assets_dir) {
        write_stderr("error: project or assets already exist\n");
        return 1;
    }
    if !ensure_directory(assets_dir) {
        write_stderr("error: cannot create assets directory\n");
        return 1;
    }

    var content: u8[>..] = [];
    content.append("{\n  \"game\": { \"name\": ");
    json::format_string(content, name);
    content.append(", \"title\": ");
    json::format_string(content, name);
    content.append(" }");
    if plugin.len > 0 {
        content.append(",\n  \"compiler\": { \"plugin\": ");
        json::format_string(content,plugin);
        content.append(", \"entry\": ");
        json::format_string(content,entry);
        content.append(" }");
    }
    content.append("\n}\n");
    if !write_scaffold(dir,"pen.json",content) { return 1; }
    if !write_scaffold(assets_dir,"catalog.json",
        "{\n  \"meshes\": [\"quad.mesh.json\"],\n  \"materials\": [\"fill.material.json\"],\n  \"sounds\": []\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"quad.mesh.json",
        "{\n  \"positions\": [-1, 0, -1, 1, 0, -1, 1, 0, 1, -1, 0, 1],\n  \"normals\": [0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0],\n  \"uvs\": [0, 0, 1, 0, 1, 1, 0, 1],\n  \"indices\": [0, 2, 1, 0, 3, 2]\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"fill.material.json",
        "{\n  \"shader\": \"fill.wgsl\",\n  \"color\": [1, 1, 1, 1],\n  \"lighting\": \"unlit\"\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"fill.wgsl",
        "@fragment fn fragment() -> @location(0) vec4f { return vec4f(1.0, 1.0, 1.0, 1.0); }\n") { return 1; }

    print("created new Pen project in ", dir, " (name=", name, ")");
    return 0;
}

// =========================================================================
// `pen test` (golden-image visual scenario runner)
// =========================================================================

fn cmd_test_visual(opts: const RunOpts&, scenarios_path: const u8[:], update_goldens: bool) -> i64 {
    var raw: u8[>..] = [];
    if !read_file(scenarios_path, raw) {
        write_stderr("error: cannot read scenarios file: "); write_stderr(scenarios_path); write_stderr("\n");
        return 1;
    }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(raw, doc, dec);
    if !root || !json_is_arr(root) {
        write_stderr("error: scenarios file must be a JSON array: "); write_stderr(perr); write_stderr("\n");
        return 1;
    }

    let base_dir = path_dir(scenarios_path);
    var golden_dir: u8[>..] = [];
    var out_dir: u8[>..] = [];
    path_join(base_dir, "golden", golden_dir);
    path_join(base_dir, "out", out_dir);
    let _ = make_dir(golden_dir);
    let _ = make_dir(out_dir);

    var passed: i64 = 0;
    var failed: i64 = 0;
    var cur .= root.first;
    while cur {
        if json_is_obj(cur) {
            let nnode = json::member(cur, "name");
            let snode = json::member(cur, "script");
            if nnode && snode {
                let sname, nok = json::as_string(nnode);
                let stxt, sok = json::as_string(snode);
                if nok && sok {
                    var sub = RunOpts {};
                    sub.game_dir.append(opts.game_dir);
                    sub.checkout = opts.checkout;
                    sub.aot = opts.aot;
                    sub.mod_path.append(opts.mod_path);
                    sub.width = opts.width;
                    sub.height = opts.height;
                    sub.script_text.append(stxt);
                    var shot_out: u8[>..] = [];
                    var fname: u8[>..] = [];
                    format(fname, sname, ".png");
                    path_join(out_dir, fname, shot_out);
                    sub.shot_file.append(shot_out);

                    let rc = cmd_run(sub);
                    if rc != 0 {
                        print("FAIL ", sname, " (run failed)");
                        failed += 1;
                    } else {
                        var gpath: u8[>..] = [];
                        path_join(golden_dir, fname, gpath);
                        if update_goldens {
                            var img: u8[>..] = [];
                            if read_file(shot_out, img) && write_file(gpath, img) {
                                print("UPDATED ", sname, " -> ", gpath);
                                passed += 1;
                            } else {
                                print("FAIL ", sname, " (cannot write golden)");
                                failed += 1;
                            }
                        } else {
                            var a_raw: u8[>..] = [];
                            var b_raw: u8[>..] = [];
                            if !read_file(shot_out, a_raw) || !read_file(gpath, b_raw) {
                                print("FAIL ", sname, " (missing golden ", gpath, "; run with --update)");
                                failed += 1;
                            } else {
                                var a_px: u8[>..] = [];
                                var b_px: u8[>..] = [];
                                let w1, h1, ok1 = png_decode_rgba(a_raw, a_px);
                                let w2, h2, ok2 = png_decode_rgba(b_raw, b_px);
                                if !ok1 || !ok2 {
                                    print("FAIL ", sname, " (PNG decode error)");
                                    failed += 1;
                                } else {
                                    let d = diff_rgba_images(w1, h1, a_px, w2, h2, b_px, 2);
                                    if d.same_size && d.mismatched_pixels == 0 {
                                        print("PASS ", sname, " (max_diff=", d.max_channel_diff, ")");
                                        passed += 1;
                                    } else {
                                        print("FAIL ", sname, " (mismatched=", d.mismatched_pixels, " max_diff=", d.max_channel_diff, ")");
                                        failed += 1;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        cur .= cur.next;
    }
    print("visual tests: ", passed, " passed, ", failed, " failed");
    return if failed == 0 { 0 } else { 1 };
}
