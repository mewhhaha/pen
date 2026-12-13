// High-level Pen CLI commands implemented in pure Goose:
// run/--game, bench, packets, inspect, test-guest, test (visual), new, check, gltf, diverge, codegen.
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

const MOMENT_INTERVAL: i64 = 30;

fn fmt_pad5(out: u8[>..]&, n: i64) {
    var d: u8[5] = ['0'; 5];
    var v = n;
    var i: i64 = 4;
    while i >= 0 {
        d[i] = ('0' + (v % 10)) as! u8;
        v /= 10;
        i -= 1;
    }
    for k in 5 { out.push(d[k]); }
}

fn write_f32_file(path: const u8[:], lanes: const f32[:]) -> bool {
    var bytes: u8[>..] = [];
    for v in lanes {
        let b = binary::bits_of_f32(v);
        bytes.push((b & 0xff) as! u8);
        bytes.push(((b >> 8) & 0xff) as! u8);
        bytes.push(((b >> 16) & 0xff) as! u8);
        bytes.push(((b >> 24) & 0xff) as! u8);
    }
    return write_file(path, bytes);
}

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

fn read_script(opts: const RunOpts&, sc: ScriptRunner&) -> bool {
    var err: u8[>..] = [];
    if opts.script_file.len > 0 {
        var stxt: u8[>..] = [];
        if !read_file(opts.script_file, stxt) {
            write_stderr("error: cannot read script file "); write_stderr(opts.script_file); write_stderr("\n");
            return false;
        }
        if !script_parse(sc, stxt, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return false;
        }
    }
    if opts.script_text.len > 0 {
        if !script_parse(sc, opts.script_text, err) {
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

fn render_picture(fb: Framebuffer&, packet: const f32[:], lay: const PacketLayout&, assets: AssetStore&,
                  retained: const RetainedScene&, services: const HostServices&,
                  dir: const u8[:], graphics: GpuFrame&, scene: GpuScene&, use_gpu: bool) -> bool {
    if !use_gpu {
        render_packet(fb, packet, lay, assets, retained);
    } else if !gpu_present(graphics,scene,dir,assets,packet,lay,retained,fb.width,fb.height,fb.rgba) {
        write_stderr("error: WebGPU frame failed\n");
        return false;
    }
    if services.simulate >= 0 { filter_picture(fb, services.simulate, 1.0, true); }
    else { filter_picture(fb, services.pref_color_filter, services.pref_filter_strength, false); }
    return true;
}

fn cmd_run(opts: const RunOpts&) -> i64 {
    return run_game(opts) { presenting, events, rgba, catalog, packet, layout, assets => true };
}

// The window adapter supplies input before the tick and receives the
// published picture after it. Both players share the session and services.
fn run_game<Display>(opts: const RunOpts&) -> i64 {
    var wasm_bytes: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var cat = Catalog {};
    var err: u8[>..] = [];

    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(target_dir, wasm_bytes, assets_dir, scene_path, cat, err, opts.checkout) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    var asset_store = AssetStore {};
    load_assets(assets_dir, cat, asset_store);

    var game_mod = WasmModule {};
    var game_vm = WasmVm {};
    var sess = PenSession {};
    if opts.aot { sess.aot_slot = 1; }
    if !session_start(sess, game_mod, game_vm, wasm_bytes) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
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
    let resumed = opts.replay_file.len == 0 && read_saved(quicksave, sess.schema, initial);
    if opts.replay_file.len == 0 {
        let op = if resumed { OP_RESTORE } else { OP_CREATE };
        if !session_request(sess, game_mod, game_vm, op, initial, response) {
            write_stderr("error: could not initialize game: "); write_stderr(sess.err); write_stderr("\n");
            return 1;
        }
        session_accept(sess);
        if !resumed && sess.has_scenes {
            let path = if file_exists(edited) { edited[..] } else { scene_path[..] };
            if read_saved(path, sess.schema, initial) {
                if !session_request(sess, game_mod, game_vm, OP_LOAD_SCENE, initial, response) {
                    write_stderr("error: startup scene refused\n"); return 1;
                }
                session_accept(sess);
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
        if history.schema != sess.schema {
            write_stderr("error: recording schema mismatch\n");
            return 1;
        }
        if !session_request(sess, game_mod, game_vm, OP_RESTORE, history.start_state, response) {
            write_stderr("error: failed to restore recording start state\n");
            return 1;
        }
        session_accept(sess);
        replay_mode = true;
    }

    var sc = ScriptRunner {};
    if !read_script(opts, sc) { return 1; }
    let has_script = sc.steps.len > 0;
    let max_frames: i64 = if replay_mode {
        history.frames.len
    } else if opts.frames >= 0 {
        opts.frames
    } else if !opts.headless {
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
    var retained = RetainedScene {};
    var gpu_scene = GpuScene {};
    if opts.gpu { gpu_scene.fields.resize(cat.materials.len,FieldImage {}); }
    var startup_loading = false;
    if !replay_mode {
        // GameRuntime::new validates a zero-time startup frame before
        // capturing the first moment. It never enters the input recording.
        var starting: EventRecord[>..] = [];
        starting.push(ev_make(EV_SESSION_STARTED, if resumed { 1.0 } else { 0.0 }, 0.0, 0.0, 0.0));
        var input: f32[>..] = [];
        var output: f32[>..] = [];
        if !encode_input_frame(0.0, opts.width, opts.height, starting, empty_f32, input) ||
           !session_request(sess, game_mod, game_vm, OP_FRAME, input, output) {
            write_stderr("error: startup frame failed: "); write_stderr(sess.err); write_stderr("\n");
            return 1;
        }
        let first = validate_scene(retained,output, sess.schema, cat, err);
        if !first.valid {
            write_stderr("error: invalid startup frame: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        session_accept(sess);
        if opts.gpu { mesh_updates(gpu_scene,output,first,0.0); }
        startup_loading = output[HDR_LOADING] != 0.0;
        history.schema = sess.schema;
        if sess.has_scenes {
            var scene: f32[>..] = [];
            if !session_request(sess, game_mod, game_vm, OP_SCENE, empty_f32, scene) {
                write_stderr("error: could not read initial scene\n"); return 1;
            }
            session_accept(sess);
            rec_put_u32(history.scene_header, 1);
            rec_put_u32(history.scene_header, 1);
            rec_put_lanes(history.scene_header, scene);
        }
        if !session_request(sess, game_mod, game_vm, OP_SNAPSHOT, empty_f32, history.start_state) {
            write_stderr("error: could not snapshot initial game state\n");
            return 1;
        }
        session_accept(sess);
        timeline_push_moment(tl, 0, history.start_state);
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
    kernel_init(kh, game_mod);

    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var front: f32[>..] = [];
    var back: f32[>..] = [];
    var render_pkt: f32[>..]& = back;
    var last_pkt: f32[>..]& = front;
    var last_lay = empty_layout();
    var frames_run: i64 = 0;
    var shots_written: i64 = 0;
    var rejected_frames: i64 = 0;

    let t_start = clock_ns();

    for fidx in max_frames {
        if has_script && !replay_mode && opts.frames < 0 && script_done(sc) {
            break;
        }
        events.clear();
        if !opts.headless && !Display(false,events,fb.rgba,cat,last_pkt,last_lay,assets_dir) { break; }
        var cap_strip: i64 = 0;
        let dt = if frames_run == 0 { 0.0 } else { 1.0 / 60.0 };

        if replay_mode {
            let rf = history.frames[fidx];
            if fidx > 0 && !replay_prepare(sess, game_mod, game_vm, rf) {
                write_stderr("error: failed to restore recording checkpoint\n");
                return 1;
            }
            if rf.restored { retained.started = false; }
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
                if !restore_game(sess, game_mod, game_vm, tl.states_pool[mom.state_start..mom.state_start + mom.state_len]) {
                    write_stderr("error: could not restore rewind checkpoint\n");
                    return 1;
                }
                services_forget(svcs);
                kernel_fence(kh);
                retained_clear(retained);
                if opts.gpu { mesh_forget(gpu_scene); }
                last_lay = empty_layout();
                last_pkt.clear();
                if mom.frame_idx < target { history.frames[mom.frame_idx].restored = true; }
                for idx in mom.frame_idx..target {
                    let rf = history.frames[idx];
                    if idx > mom.frame_idx && !replay_prepare(sess, game_mod, game_vm, rf) {
                        write_stderr("error: failed to restore recorded checkpoint\n");
                        return 1;
                    }
                    if rf.restored { retained.started = false; }
                    let inp = history.inputs_pool[rf.input_start..rf.input_start + rf.input_len];
                    if !session_request(sess, game_mod, game_vm, OP_FRAME, inp, render_pkt) {
                        write_stderr("error: rewind frame failed\n");
                        return 1;
                    }
                    var rverr: u8[>..] = [];
                    let rlay = validate_scene(retained,render_pkt, sess.schema, cat, rverr);
                    if rlay.valid {
                        session_accept(sess);
                        if opts.gpu { mesh_updates(gpu_scene,render_pkt,rlay,inp[0]); }
                        let previous: f32[>..]& = last_pkt;
                        last_pkt .= render_pkt;
                        render_pkt .= previous;
                        last_lay = rlay;
                    }
                    if !replay_loads(retained,sess, game_mod, game_vm, history, idx) {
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
                if !session_request(sess, game_mod, game_vm, OP_SNAPSHOT, empty_f32, state) {
                    write_stderr("error: save snapshot failed\n");
                    return 1;
                }
                session_accept(sess);
                var bytes: u8[>..] = [];
                encode_save_file(sess.schema, state, bytes);
                if sc.has_report {
                    var path: u8[>..] = [];
                    if sc.report_path.len > 0 {
                        path.append(sc.report_path);
                    } else {
                        path.append(data_dir);
                        format(path, "/reports/report-", time_ns(), ".penbug");
                    }
                    if !write_report(path, wasm_bytes, history, tl, bytes, rejected_frames, hash_published_frame(last_pkt,last_lay,retained)) {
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
                if !ok || schema != sess.schema || !restore_game(sess, game_mod, game_vm, state) {
                    write_stderr("error: invalid or incompatible save\n");
                    return 1;
                }
                services_forget(svcs);
                kernel_fence(kh);
                retained.started = false;
                rec_push_save(history, state);
                let at = history.frames.len;
                if tl.moments[tl.moments.len - 1].frame_idx == at {
                    timeline_truncate(tl, tl.moments.len - 1);
                }
                timeline_push_moment(tl, at, state);
            }

            if !sc.paused || sc.advancing {
                // The platform queues startup preferences and completed asset
                // loads before script input. Only loading overlays request Ready.
                var queued: EventRecord[>..] = [];
                services_take_answers(svcs, queued);
                if frames_run == 0 {
                    let loaded = cat.meshes.len + cat.materials.len + asset_store.dependencies.len;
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
            if !session_request(sess, game_mod, game_vm, OP_FRAME, input_pkt, render_pkt) {
                write_stderr("error: frame "); write_stderr(sess.err); write_stderr("\n");
                return 1;
            }
            var verr: u8[>..] = [];
            let lay = validate_scene(retained,render_pkt, sess.schema, cat, verr);
            if lay.valid {
                session_accept(sess);
                if opts.gpu { mesh_updates(gpu_scene,render_pkt,lay,input_pkt[0]); }
                if !replay_mode {
                    services_answer_frame(svcs, render_pkt, lay, cat);
                    let start = lay.preferences_start;
                    if !keep_settings(svcs, data_dir, render_pkt[start..start+lay.preferences_lanes]) { return 1; }
                    kernel_submit(kh, game_mod, k_vm, render_pkt, lay);
                }
                services_rendered(svcs, render_pkt, lay, cat, dt);
                // Keep the published packet intact until another frame is
                // accepted. Only a report or the final summary needs its hash.
                let previous: f32[>..]& = last_pkt;
                last_pkt .= render_pkt;
                render_pkt .= previous;
                last_lay = lay;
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
                if !replay_loads(retained,sess, game_mod, game_vm, history, fidx) {
                    write_stderr("error: could not apply recorded load\n");
                    return 1;
                }
            } else {
                rec_push_frame(history, input_pkt);
                if lay.valid && (lay.scene_save_requested || lay.scene_load_requested || lay.save_requested || lay.load_requested) {
                    let ok, loaded = player_requests(retained, sess, game_mod, game_vm, history, lay,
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
                    if !session_request(sess, game_mod, game_vm, OP_SNAPSHOT, empty_f32, msnap) {
                        write_stderr("error: checkpoint failed\n");
                        return 1;
                    }
                    session_accept(sess);
                    timeline_push_moment(tl, history.frames.len, msnap);
                }
            }
        }

        if !opts.headless && last_lay.valid && sess.published && (!sc.paused || sc.advancing) {
            prepare_frame_assets(assets_dir,cat,asset_store,last_pkt,last_lay,retained);
            if !render_picture(fb,last_pkt,last_lay,asset_store,retained,svcs,assets_dir,graphics,gpu_scene,opts.gpu) { return 1; }
            if !Display(true,events,fb.rgba,cat,last_pkt,last_lay,assets_dir) { break; }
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
            if fb.width != opts.width || fb.height != opts.height {
                fb_init(fb, opts.width, opts.height);
            }
            prepare_frame_assets(assets_dir, cat, asset_store, last_pkt, last_lay, retained);
            if !render_picture(fb,last_pkt,last_lay,asset_store,retained,svcs,assets_dir,graphics,gpu_scene,opts.gpu) { return 1; }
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
        if fb.width != opts.width || fb.height != opts.height {
            fb_init(fb, opts.width, opts.height);
        }
        prepare_frame_assets(assets_dir, cat, asset_store, last_pkt, last_lay, retained);
        if !render_picture(fb,last_pkt,last_lay,asset_store,retained,svcs,assets_dir,graphics,gpu_scene,opts.gpu) { return 1; }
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

    if !session_stop(sess, game_mod, game_vm) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
    }
    let elapsed_ms = ((clock_ns() - t_start) as f64) / 1000000.0;

    var hhex: u8[>..] = [];
    append_hex_u64(hhex, hash_published_frame(last_pkt,last_lay,retained));
    let summary = str("frames=", frames_run, " schema=", sess.schema, " fnv1a=", hhex,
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
// `pen packets DIR` (writes schema.txt, input/NNNNN.f32, output/NNNNN.f32, hashes.txt)
// =========================================================================

fn packet_write_error(path: const u8[:]) -> i64 {
    write_stderr("error: cannot write ");
    write_stderr(path);
    write_stderr("\n");
    return 1;
}

fn cmd_packets(opts: const RunOpts&) -> i64 {
    var sc = ScriptRunner {};
    if !read_script(opts, sc) { return 1; }
    var wasm_bytes: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var cat = Catalog {};
    var err: u8[>..] = [];

    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(target_dir, wasm_bytes, assets_dir, scene_path, cat, err, opts.checkout) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    var game_mod = WasmModule {};
    var game_vm = WasmVm {};
    var sess = PenSession {};
    if opts.aot { sess.aot_slot = 1; }
    if !session_start(sess, game_mod, game_vm, wasm_bytes) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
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
                if session_request(sess, game_mod, game_vm, OP_LOAD_SCENE, slanes, resp) {
                    session_accept(sess);
                }
            }
        }
    }

    var in_dir: u8[>..] = [];
    var out_dir: u8[>..] = [];
    path_join(opts.packets_dir, "input", in_dir);
    path_join(opts.packets_dir, "output", out_dir);
    if !make_dir(opts.packets_dir) || !make_dir(in_dir) || !make_dir(out_dir) {
        write_stderr("error: cannot create packet directories\n");
        return 1;
    }

    var sc_path: u8[>..] = [];
    path_join(opts.packets_dir, "schema.txt", sc_path);
    var sc_txt: u8[>..] = [];
    format(sc_txt, sess.schema);
    if !write_file(sc_path, sc_txt) { return packet_write_error(sc_path); }

    if sc.steps.len == 0 && opts.frames < 0 {
        let _ = script_parse(sc, "wait=120", err);
    }
    let scripted = opts.frames < 0;
    let total_frames = if opts.frames >= 0 { opts.frames } else { 1000000 };

    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var render_pkt: f32[>..] = [];
    var hashes_txt: u8[>..] = [];
    var retained = RetainedScene {};
    var written: i64 = 0;

    for i in total_frames {
        if scripted && script_done(sc) { break; }
        events.clear();
        if sc.steps.len > 0 { script_tick(sc, opts.width, events); }
        if i == 0 {
            var pref: EventRecord[>..] = [];
            pref.push(ev_make(EV_SESSION_STARTED, 0.0, 0.0, 0.0, 0.0));
            pref.push(ev_make(EV_RENDERER_READY, 0.0, 0.0, 0.0, 0.0));
            for ev in events { pref.push(ev); }
            events.clear();
            for ev in pref { events.push(ev); }
        }
        let dt = if i == 0 { 0.0 } else { 1.0 / 60.0 };
        if !encode_input_frame(dt, opts.width, opts.height, events, empty_f32, input_pkt) {
            write_stderr("error: invalid input frame\n"); return 1;
        }
        if has_mod { let _ = mod_apply_frame(pm, mod_mod, mod_vm, i, input_pkt); }
        if !session_request(sess, game_mod, game_vm, OP_FRAME, input_pkt, render_pkt) {
            write_stderr("error: frame "); write_stderr(sess.err); write_stderr("\n");
            return 1;
        }
        var verr: u8[>..] = [];
        let lay = validate_scene(retained,render_pkt, sess.schema, cat, verr);
        if !lay.valid {
            write_stderr("error: invalid frame packet: "); write_stderr(verr); write_stderr("\n");
            return 1;
        }
        session_accept(sess);

        var fname: u8[>..] = [];
        fmt_pad5(fname, i);
        fname.append(".f32");
        var ipath: u8[>..] = [];
        var opath: u8[>..] = [];
        path_join(in_dir, fname, ipath);
        path_join(out_dir, fname, opath);
        if !write_f32_file(ipath, input_pkt) { return packet_write_error(ipath); }
        if !write_f32_file(opath, render_pkt) { return packet_write_error(opath); }

        let in_sha = sha256_f32_le(input_pkt);
        let out_sha = sha256_f32_le(render_pkt);
        let fnv = hash_published_frame(render_pkt,lay,retained);
        format(hashes_txt, i, " ");
        append_sha256_hex(hashes_txt, in_sha);
        hashes_txt.push(' ');
        append_sha256_hex(hashes_txt, out_sha);
        hashes_txt.push(' ');
        append_hex_u64(hashes_txt, fnv);
        hashes_txt.push('\n');
        written += 1;
    }

    var hpath: u8[>..] = [];
    path_join(opts.packets_dir, "hashes.txt", hpath);
    if !write_file(hpath, hashes_txt) { return packet_write_error(hpath); }

    // Write final snapshot witness matching Rust `pen packets`.
    var final_snap: f32[>..] = [];
    if session_request(sess, game_mod, game_vm, OP_SNAPSHOT, empty_f32, final_snap) {
        session_accept(sess);
        var snap_bytes: u8[>..] = [];
        encode_save_file(sess.schema, final_snap, snap_bytes);
        var sn_path: u8[>..] = [];
        path_join(opts.packets_dir, "native.snapshot", sn_path);
        if !write_file(sn_path, snap_bytes) { return packet_write_error(sn_path); }
    } else {
        write_stderr("error: failed to snapshot final packet state\n");
        return 1;
    }

    if !session_stop(sess, game_mod, game_vm) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
    }
    print("wrote ", written, " frame packet pairs to ", opts.packets_dir, " (schema=", sess.schema, ")");
    return 0;
}

// =========================================================================
// `pen bench` (guest execution timing without rendering)
// =========================================================================

fn cmd_bench(opts: const RunOpts&) -> i64 {
    var wasm_bytes: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene_path: u8[>..] = [];
    var cat = Catalog {};
    var err: u8[>..] = [];

    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(target_dir, wasm_bytes, assets_dir, scene_path, cat, err, opts.checkout) {
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    let t_load0 = clock_ns();
    var game_mod = WasmModule {};
    var game_vm = WasmVm {};
    var sess = PenSession {};
    if opts.aot { sess.aot_slot = 1; }
    if !session_start(sess, game_mod, game_vm, wasm_bytes) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
    }
    let load_ms = ((clock_ns() - t_load0) as f64) / 1000000.0;

    var empty_f32: f32[>..] = [];
    var resp: f32[>..] = [];
    if !session_request(sess, game_mod, game_vm, OP_CREATE, empty_f32, resp) {
        write_stderr("error: Create failed\n");
        return 1;
    }
    session_accept(sess);

    let total = if opts.frames > 0 { opts.frames } else { 600 };
    let warmup = if total > 120 { 120 } else { total / 5 };
    var times: f64[>..] = [];
    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var render_pkt: f32[>..] = [];

    for i in total {
        events.clear();
        if i == 0 {
            events.push(ev_make(EV_SESSION_STARTED, 0.0, 0.0, 0.0, 0.0));
            events.push(ev_make(EV_RENDERER_READY, 0.0, 0.0, 0.0, 0.0));
        }
        let dt = if i == 0 { 0.0 } else { 1.0 / 60.0 };
        if !encode_input_frame(dt, opts.width, opts.height, events, empty_f32, input_pkt) {
            write_stderr("error: invalid input frame\n"); return 1;
        }
        let t0 = clock_ns();
        if !session_request(sess, game_mod, game_vm, OP_FRAME, input_pkt, render_pkt) {
            write_stderr("error: bench frame failed\n");
            return 1;
        }
        let dt_ms = ((clock_ns() - t0) as f64) / 1000000.0;
        session_accept(sess);
        if i >= warmup {
            times.push(dt_ms);
        }
    }

    if !session_stop(sess, game_mod, game_vm) {
        write_stderr("error: "); write_stderr(sess.err); write_stderr("\n");
        return 1;
    }
    if times.len == 0 {
        print("bench: 0 measured frames");
        return 0;
    }
    sort(times) { a, b => a < b };
    var sum = 0.0;
    for t in times { sum += t; }
    let mean = sum / (times.len as f64);
    let med = times[times.len / 2];
    let p95 = times[(times.len * 95) / 100];
    let mn = times[0];
    let mx = times[times.len - 1];
    let fps = if med > 0.0 { 1000.0 / med } else { 0.0 };
    print("bench frames=", total, " measured=", times.len, " load_ms=", load_ms);
    print("  min=", mn, "ms median=", med, "ms p95=", p95, "ms max=", mx, "ms mean=", mean, "ms (~", fps, " fps)");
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
