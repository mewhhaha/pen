// High-level Pen CLI commands implemented in pure Goose:
// run/--game, bench, packets, inspect, test-guest, test (visual), new, check, diverge, codegen.
import engine;
import preload;
import viewport;
import frame_profile;
import game_clock;
import startup;
import graphics_presets;
import browser_access;
import browser_replay;
import browser_saves;
import browser_hooks;
import developer_tuning;
import asset_data;
import std;
import dev_log;
import mods;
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
import system_trace;
import system_types;
import report_queue;
import semantic_history;
import assets;
import script;
import recording;
import spectate;
import broadcast;
import remote_host;
import developer_assets;
import tool_atlas;
import asset_preview;
import capture_paths;
import tools_guest;
import ui_audit;
import ui_dump;
import audio_monitor;
import debug_packets;
import pending_frames;
import net_link;
import net_inputs;
import net_wire;
import net_rollback;
import bugreport;
import png;
import render;
import retained_scene;
import live;
import scene_text;
import canonical;
import gpu;
import gpu_scene;
import gpu_temporal;
import gpu_volume;
import window_wire;
import codegen;
import services;
import settings;
import saves;
import edits;
import ink_saved;
import kernels;
import worker_package;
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
    startup: i64 = 0,
    packaged: bool = false,
    shipping: bool = false,
    checkout: bool = false,
    dev_dir: u8[>..] = [],
    aot: bool = false,
    no_wasm_cache: bool = false,
    game_dir: u8[>..] = [],
    asset_path: u8[>..] = [],
    scene_file: u8[>..] = [],
    data_dir: u8[>..] = [],
    mod_paths: u8[>..] = [],
    script_text: u8[>..] = [],
    file_steps: u8[>..] = [],
    script_steps: ScriptStep[>..] = [],
    script_pool: u8[>..] = [],
    shots_dir: u8[>..] = [],
    game_build: BuildReport = BuildReport {},
    tools_build: BuildReport = BuildReport {},
    overlay: bool = false,
    overlay_file: u8[>..] = [],
    shot_file: u8[>..] = [],
    trace_file: u8[>..] = [],
    movie_dir: u8[>..] = [],
    history: bool = false,
    mute: bool = false,
    audio_pipe: bool = false,
    audio_buffer: i64 = 0,
    record_file: u8[>..] = [],
    replay_file: u8[>..] = [],
    spectator: u8[>..] = [],
    net_spec: u8[>..] = [],
    listen: u8[>..] = [],
    broadcast_to: u8[>..] = [],
    packets_dir: u8[>..] = [],
    against: u8[>..] = [],
    width: i64 = 960,
    size_set: bool = false,
    height: i64 = 640,
    frames: i64 = -1,
    fps: f64 = 60.0,
    steady_fps: bool = false,
    frame_budget: f32 = 0.0,
    visual: bool = false,
    deadline_ns: i64 = 0,
    headless: bool = true,
    overlap: bool = false,
    settle: bool = false,
    no_settle: bool = false,
    gpu: bool = false,
    browser: bool = false,
    clipboard: bool = false,
    verbose: bool = false,
}

// Only the candidate uses explicit paths in a two-bundle comparison.
// The checkout plugin and the reference retain their own source trees.
fn playback_paths(dir: const u8[:], wasm: u8[>..]&, assets: u8[>..]&, scene: u8[>..]&,
                  err: u8[>..]&, opts: const RunOpts&, reference: bool) -> bool {
    let source = !reference && (opts.checkout || opts.dev_dir.len > 0);
    if !resolve_game_paths(dir,wasm,assets,scene,err,source) { return false; }
    if !reference && !source {
        if opts.asset_path.len > 0 { assets.clear(); assets.append(opts.asset_path); }
        if opts.scene_file.len > 0 { scene.clear(); scene.append(opts.scene_file); }
    }
    return true;
}

fn load_game_and_catalog(
    dir: const u8[:],
    wasm_bytes: u8[>..]&,
    assets_dir: u8[>..]&,
    scene_path: u8[>..]&,
    cat: Catalog&,
    err: u8[>..]&,
    opts: const RunOpts&,
    reference: bool,
) -> bool {
    var wasm_path: u8[>..] = [];
    if !playback_paths(dir,wasm_path,assets_dir,scene_path,err,opts,reference) {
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

fn remote_shots(debug: RemoteHost&, image: const Framebuffer&) {
    var png: u8[>..] = [];
    let ok = png_encode_rgba(image.width,image.height,image.rgba,png);
    for path in split(debug.shots,0) {
        if path.len == 0 { continue; }
        const if WEB_GUEST { if ok { page_download(true,path,png); continue; } }
        if !ok || !write_file_atomic(path,png) {
            remote_log(debug,str("could not save screenshot ",path),true);
        }
    }
    debug.shots.clear();
    if debug.prune_shots {
        capture_prune(str(debug.project,"/.pen/shots"),".png");
        debug.prune_shots = false;
    }
}

fn prepare_script(opts: RunOpts&) -> bool {
    var err: u8[>..] = [];
    if opts.script_text.len == 0 && opts.file_steps.len == 0 { return true; }
    var parsed = ScriptBuilder { steps: opts.script_steps, text: opts.script_pool };
    if !script_parse(parsed,opts.script_text,err) || !script_parse(parsed,opts.file_steps,err) {
        write_stderr(str("error: ",err,"\n")); return false;
    }
    return true;
}

// Requests to a running session are checked against its declarations.
fn live_capture(live: LiveControl&, sc: const ScriptRunner&, image: const Framebuffer&, packet: const f32[:],
                lay: const PacketLayout&, frame: i64) {
    if !live_name(sc.shot_name) {
        if live.error.len == 0 { live.error.append("a picture name cannot contain a directory"); }
        return;
    }
    let path = str(live.shots,"/",sc.shot_name,if ends_with(sc.shot_name,".png") { "" } else { ".png" });
    var item: u8[>..] = [];
    let saved = ensure_directory(live.shots) && capture_shot(sc,image,path,packet,lay,frame,item);
    if saved { live_item(live.captures,item); }
    else if live.error.len == 0 { format(live.error,"could not save ",path); }
}

// Region and point steps use the page's units, a picture uses pixels.
fn capture_shot(sc: const ScriptRunner&, image: const Framebuffer&, path: const u8[:], packet: const f32[:],
                lay: const PacketLayout&, frame: i64, item: u8[>..]&) -> bool {
    if sc.shot_kind == STEP_SHOT {
        item.append("{\"kind\":\"shot\"");
        live_text(item,"path",path);
        format(item,",\"frame\":",frame,"}");
        return save_fb_png(image,path);
    }
    let scale = (image.width as f32)/PAGE_WIDTH;
    let a = sc.shot_area;
    return capture_area(image,path,a[0]*scale,a[1]*scale,a[2]*scale,a[3]*scale,packet,lay,frame,item);
}

fn write_scene(path: const u8[:], schema: i64, scene: const f32[:]) -> bool {
    var bytes: u8[>..] = [];
    encode_save_file(schema,scene,bytes);
    return write_file_atomic(path,bytes);
}

fn read_script(opts: const RunOpts&, sc: ScriptRunner&, decl: Declarations&) -> bool {
    var err: u8[>..] = [];
    if opts.script_steps.len > 0 || opts.packets_dir.len > 0 {
        let dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
        if !read_declarations(decl,dir,err) {
            write_stderr(str("error: ",err,"\n")); return false;
        }
    }
    sc.text.append(opts.script_pool);
    sc.steps.append(opts.script_steps);
    for &step in sc.steps {
        if step.kind == STEP_GAME {
            let lanes: f32[3] = [step.b as! f32,step.c as! f32,step.d as! f32];
            let name = sc.text[step.text_span.start..step.text_span.start+step.text_span.len];
            let tag = event_tag(decl,name,lanes[..step.count],err);
            if tag < 0 { write_stderr(str("error: ",err,"\n")); return false; }
            step.a = tag as f64;
        }
    }
    return true;
}

fn start_history(game: LiveGame&, edits: EditHistory&, history: RecordingData&, tl: Timeline&) -> bool {
    history.frames.clear();
    history.inputs_pool.clear();
    history.loads.clear();
    history.load_states.clear();
    history.schema = game.sess.schema;
    if !checkpoint_scene(game,edits) { write_stderr("error: could not read initial scene\n"); return false; }
    history.scene_header.clear();
    write_edits(edits,history.scene_header);
    if !session_state_lanes(game,OP_SNAPSHOT,history.start_state) {
        write_stderr("error: could not snapshot initial game state\n");
        return false;
    }
    timeline_push_moment(tl,edits,0,history.start_state,1,0.0);
    return true;
}

// A displayed restore is evaluated at zero time, then restored again
// explicitly. The validation frame is never published to the guest.
// Unseen rewind prefixes use a fresh instance without that extra tick.
fn validate_checkpoint(game: LiveGame&, state: const f32[:], width: i64, height: i64,
                       picture: f32[>..]&) -> bool {
    var events: EventRecord[>..] = [];
    var empty: f32[>..] = [];
    var input: f32[>..] = [];
    if !encode_input_frame(0.0,width,height,events,empty,input) ||
       !session_request(game.sess,game.code,game.vm,OP_FRAME,input,picture) { return false; }
    var scratch = RetainedScene {};
    let layout = validate_scene(scratch,picture,game.sess.schema,game.cat,game.sess.err);
    return layout.valid && restore_fresh(game.adapter,game.sess,game.code,game.vm,state);
}

fn keep_moment(game: LiveGame&, tl: Timeline&, edits: const EditHistory&, at: i64, renderer: const GpuScene&) -> bool {
    var state: f32[>..] = [];
    if !session_state_lanes(game,OP_SNAPSHOT,state) {
        write_stderr("error: checkpoint failed\n");
        return false;
    }
    timeline_push_moment(tl,edits,at,state,renderer.post.effects.frame,renderer.elapsed);
    return true;
}

fn replay_prepare(game: LiveGame&, frame: RecFrameSpan, width: i64, height: i64) -> bool {
    if !frame.restored { return true; }
    var state: f32[>..] = [];
    var picture: f32[>..] = [];
    if !session_state_lanes(game,OP_SNAPSHOT,state) ||
       !restore_game(game.adapter,game.sess,game.code,game.vm,state) { return false; }
    retained_clear(game.scene);
    return validate_checkpoint(game,state,width,height,picture);
}

// =========================================================================
// `pen run` / `pen --game DIR` (headless playback, scripts, shots, mods, rewind, record/replay)
// =========================================================================

// Keep independent builders separate from all borrowed slices so that the
// device can clear its upload and readback buffers between pictures.
fn reload_picture(graphics: GpuFrame&, renderer: GpuScene&, cat: const Catalog&,
                  packet: const f32[:], layout: const PacketLayout&, keep_time: bool) {
    let elapsed = renderer.elapsed;
    let frame = renderer.post.effects.frame;
    mesh_reset(graphics,renderer,cat.materials.len);
    if layout.valid { mesh_updates(renderer,packet,layout,0.0); }
    if keep_time {
        renderer.elapsed = elapsed;
        renderer.post.effects.frame = frame;
    }
}

fn render_picture<Display>(fb: Framebuffer&, packet: const f32[:], lay: const PacketLayout&, assets: AssetStore&,
                           retained: const RetainedScene&, services: const HostServices&, dir: const u8[:],
                           graphics: GpuFrame&, renderer: GpuScene&, opts: const Replacement&, events: EventRecord[>..]&,
                           catalog: const Catalog&) -> bool {
    if fb.width != opts.width || fb.height != opts.height { fb_init(fb,opts.width,opts.height); }
    prepare_frame_assets(dir,catalog,assets,packet,lay,retained,opts.gpu);
    if !opts.gpu { render_packet(fb,packet,lay,assets,retained); }
    else if !Display(WINDOW_GPU,events,fb.rgba,catalog,packet,lay,dir,graphics,renderer,assets,retained) {
        if !graphics.submission_failed { write_stderr("error: WebGPU frame failed\n"); }
        return false;
    }
    if !graphics.local_picture && !graphics.timing.skip_pixels { display_filter(fb,services); }
    return true;
}

// A frame that can replace the timeline or has outstanding kernel
// requests needs a complete render before another guest call can start.
fn overlap_safe(sc: const ScriptRunner&, kh: const KernelHost&, past: bool, replacing: bool,
                packet: const f32[:], lay: const PacketLayout&) -> bool {
    if past || replacing || sc.quit_hit || sc.has_save || sc.has_load || sc.paused || sc.advancing ||
       kh.ready.len != 0 || kh.pending.len != 0 { return false; }
    if !lay.valid || lay.checkpoint_requested || lay.undo_requested || lay.redo_requested ||
       lay.save_requested || lay.load_requested || lay.scene_save_requested || lay.scene_load_requested ||
       lay.exit_requested { return false; }
    var cursor = lay.services_start;
    for _ in lay.services_count {
        let request = service_request(packet,cursor);
        if request.service == SERVICE_KERNEL { return false; }
        cursor = request.vals_start+request.vals_len;
    }
    return true;
}

// Only fixed headless ticks with a known empty input can run early.
// Checkpoints, timeline edits, service replies and script actions keep
// their original ordering. The caller has already checked overlap_safe.
fn fixed_picture(game: LiveGame&, graphics: GpuFrame&, scene: GpuScene&, assets: AssetStore&,
                 dir: const u8[:], packet: const f32[:], lay: const PacketLayout&, pixels: u8[>..]&,
                 width: i64, height: i64, dt: f64, timed: bool) -> bool {
    prepare_frame_assets(dir,game.cat,assets,packet,lay,game.scene,true);
    var events: EventRecord[>..] = [];
    var state: f32[>..] = [];
    var input: f32[>..] = [];
    if !encode_input_frame(dt,width,height,events,state,input) { return false; }
    let c .= game.sess;
    c.req_buf.clear();
    c.req_buf.push(1.0);
    c.req_buf.push(OP_FRAME as f32);
    c.req_buf.append(input);
    var flight = AotFrame {session:c,code:game.code,vm:game.vm,timed:timed};
    let ok = gpu_present(graphics,scene,dir,assets,game.cat,packet,lay,game.scene,width,height,pixels,flight);
    if !flight.ready && c.err.len > 0 { write_stderr(str("error: frame ",c.err,"\n")); }
    else if !ok && !graphics.submission_failed { write_stderr("error: WebGPU frame failed\n"); }
    return ok;
}

fn read_picture(graphics: GpuFrame&, fb: Framebuffer&, svcs: const HostServices&) -> bool {
    if !gpu_collect(graphics) || !g_read_target(graphics,fb.rgba) {
        write_stderr("error: could not read WebGPU picture\n");
        return false;
    }
    display_filter(fb,svcs);
    return true;
}

fn draw_tools<Display>(dst: Framebuffer&,clean: const Framebuffer&,tools: const ToolsGuest&,g: GpuFrame&,atlas: const ToolAtlas&,
              dir: const u8[:],assets: AssetStore&,svcs: const HostServices&,opts: const RunOpts&,
              game: LiveGame&,renderer: GpuScene&,running: bool,inspect: bool) -> bool {
    if !running || (inspect && tools.layout.sprites_count == 0) { return true; }
    if !inspect {
        dst.width = clean.width;
        dst.height = clean.height;
    }
    if opts.gpu && (tools.layout.sprites_count > 0 || g.local_picture) {
        var empty: EventRecord[>..] = [];
        var ready = g_console(g,atlas,dir,assets,tools.packet,tools.layout) { chunk =>
            if opts.browser {
                if !Display(WINDOW_OVERLAY_MORE,empty,dst.rgba,game.cat,tools.packet,tools.layout,
                            dir,chunk,renderer,assets,game.scene) { abort("WebGPU overlay upload failed"); }
                chunk.bytes.clear();
                chunk.streaming = true;
            } else { g_chunk(chunk,true); }
        };
        if opts.browser {
            if !g.local_picture { dst.rgba.resize(clean.width*clean.height*4,0); }
            ready = ready && Display(WINDOW_OVERLAY_END,empty,dst.rgba,game.cat,tools.packet,tools.layout,
                                     dir,g,renderer,assets,game.scene);
            g.streaming = false;
        } else if ready || g.streaming { ready = g_finish(g,g.width,g.height,dst.rgba) && ready; }
        if !ready {
            write_stderr("error: could not draw developer tools\n");
            return false;
        }
        if !g.local_picture { display_filter(dst,svcs); }
    } else {
        dst.rgba.clear();
        dst.rgba.append(clean.rgba);
        let decode = srgb_decode_table();
        for i in tools.layout.sprites_count {
            let at = tools.layout.sprites_start+i*SPRITE_FLOATS;
            let id = tools.packet[at+LANE_SPRITE_MATERIAL] as! i64;
            prepare_sprite(dir,assets,id);
            if id == atlas.material && atlas.info.levels > 0 {
                sprite_pixels(dst,tools.packet,at,assets.materials[id],atlas.info,atlas.pixels,decode);
            } else { draw_sprite_2d(dst,tools.packet,at,assets,decode); }
        }
    }
    return true;
}

fn display_filter(fb: Framebuffer&, services: const HostServices&) {
    if services.simulate >= 0 { filter_picture(fb, services.simulate, 1.0, true); }
    else { filter_picture(fb, services.pref_color_filter, services.pref_filter_strength, false); }
}

// Wait for the device to release stdin before switching back to CLI output.
fn finish_device() -> bool {
    send_word(0);
    var ack: u8[>..] = [];
    return read_exact(ack,4) && binary::u32le(ack,0) == 0;
}

extern fn begin_web_timing() = "wgpu_begin_timing";
extern fn end_web_timing(values: f64[:]) = "wgpu_end_timing";

// Keyboard transport controls share the development timeline.
extern fn browser_shortcut() -> i32 = "pen_shortcut";
extern fn browser_transport(frame: i64, paused: bool, replaying: bool) = "pen_transport";

fn transport_shortcut(debug: RemoteHost&, sc: ScriptRunner&, history: const RecordingData&, tl: const Timeline&, key: i64) {
    if key == 'P' {
        set_paused(sc,!sc.paused);
        if !sc.paused { debug.step = 0; }
    } else if key == '.' {
        set_paused(sc,true);
        debug.step += 1;
    } else if key == ',' && tl.moments.len > 0 {
        let at = if debug.seek >= 0 { debug.seek } else { remote_cursor(debug,history) };
        debug.seek = max(tl.moments[0].frame_idx,at-1);
        debug.recent = -1.0;
        debug.step = 0;
        set_paused(sc,true);
    } else if key == 'R' && history.frames.len > 0 {
        debug.seek = -1;
        debug.step = 0;
        debug.recent = 5.0;
    }
}

fn desktop_shortcuts(debug: RemoteHost&, sc: ScriptRunner&, history: const RecordingData&, tl: const Timeline&,
                      events: EventRecord[>..]&, allow_travel: bool) -> bool {
    var report = false;
    var n: i64 = 0;
    for i in events.len {
        let e = events[i];
        if e.a == WINDOW_SHORTCUT as f32 {
            if e.b == 'B' as f32 { report = true; }
            else if e.b == 'M' as f32 {
                let live = debug.live;
                if live { let _ = live_mark(live,"mark",live.pointer[0],live.pointer[1],0.0,0.0); }
            }
            else if allow_travel { transport_shortcut(debug,sc,history,tl,e.b as i64); }
        } else {
            events[n] = e;
            n += 1;
        }
    }
    if n < events.len { events.resize(n,ev_make(0,0.0,0.0,0.0,0.0)); }
    return report;
}

fn session_note(text: const u8[:]) {
    const if WEB_GUEST { page_note(text); }
    else { write_stderr(str(text,"\n")); }
}

fn autosave_page(slot: PageSlot&, name: const u8[:], game: LiveGame&) {
    // A snapshot must never consume the pending rejection bit.
    if !game.sess.published || !page_save_due(slot,name) { return; }
    var state: f32[>..] = [];
    if session_state_lanes(game,OP_SNAPSHOT,state) {
        keep_page_save(slot,name,game.sess.schema,state);
    } else { write_stderr(str("warning: could not snapshot ",name,"\n")); }
}

// Trace positions count simulation ticks, including the unseen prefix
// replayed from a checkpoint. Only acceptance changes the packet witness.
struct FrameTrace {
    position: i64 = 0,
    packet: u64 = 0,
    bytes: u8[>..] = [],
}

fn trace_flush(trace: FrameTrace&, path: const u8[:]) -> bool {
    if trace.bytes.len == 0 { return true; }
    if !append_file(path,trace.bytes) {
        write_stderr(str("error: writing trace ",path,"\n")); return false;
    }
    trace.bytes.clear();
    return true;
}

fn trace_tick(trace: FrameTrace&, path: const u8[:], input: const f32[:], packet: const f32[:],
              layout: const PacketLayout&, scene: const RetainedScene&) -> bool {
    if path.len == 0 { return true; }
    if layout.valid { trace.packet = hash_published_frame(packet,layout,scene); }
    var h = fnv1a_init();
    hash_values(h,input);
    trace.bytes.append(str(trace.position," "));
    append_hex_u64(trace.bytes,h);
    trace.bytes.push(' ');
    append_hex_u64(trace.bytes,trace.packet);
    trace.bytes.push('\n');
    trace.position += 1;
    return trace.bytes.len < 8192 || trace_flush(trace,path);
}

// Own the game source and its renderer for one run or one visual suite.
// A case always has its own guest VM, services, retained scene and saves.
// The renderer keeps only copied data between cases.
root struct GameSource {
    compiled: bool = false,
    wasm: u8[>..] = [],
    assets: u8[>..] = [],
    scene: u8[>..] = [],
}

struct Presentation {
    source: GameSource&,
    code: WasmModule&,
    catalog: Catalog&,
    frame: GpuFrame&,
    scene: GpuScene&,
    assets: AssetStore&,
}

// The window adapter supplies input before the tick and receives the
// published picture after it. Both players share the session and services.
fn run_game<Display>(opts: const RunOpts&, monitor: AudioMonitor&, view: Presentation?) -> i64 {
    return drive_session<Display>(opts,monitor,view,false) { game,events,packet,layout,fb,pictured,tick,ended => DRIVE_TICK };
}

// External drivers can inspect the published frame, request a picture
// without ticking or enqueue a tick's input. Snapshots go through the
// regular guest protocol. The driver never receives guest memory.
const DRIVE_STOP: i64 = 0;
const DRIVE_TICK: i64 = 1;
const DRIVE_PICTURE: i64 = 2;

fn draw_history<Display>(fb: Framebuffer&, packet: const f32[:], lay: const PacketLayout&, assets: AssetStore&,
                         active: const LiveGame&, dir: const u8[:], graphics: GpuFrame&, renderer: GpuScene&,
                         events: EventRecord[>..]&) -> bool {
    prepare_frame_assets(dir,active.cat,assets,packet,lay,active.scene,true);
    graphics.history_only = true;
    let ok = Display(WINDOW_GPU,events,fb.rgba,active.cat,packet,lay,dir,graphics,renderer,assets,active.scene);
    graphics.history_only = false;
    return ok;
}

fn advance_picture(scene: const GpuScene&, p: const f32[:]) -> bool {
    return p[HDR_CAMERA_TARGET_COUNT] > 0.0 || scene.swarm.pending || needs_history(p) || fog_level(p) > 0 ||
           p[HDR_QUALITY_DDGI] > 0.0 || p[HDR_QUALITY_RAY_TRACING] > 0.0 ||
           scene.reflections.planned > 0 ||
           (p[HDR_EXPOSURE_AUTO] != 0.0 &&
           (p[HDR_EXPOSURE_DT] > 0.0 || p[HDR_EXPOSURE_CUT] > 0.0 ||
            scene.post.meter.reset || scene.post.exposure == 0));
}

const PAGE_POLL: i64 = -1;

fn drive_session<Display,Advance>(opts: const RunOpts&, monitor: AudioMonitor&, view: Presentation?, driven: bool) -> i64 {
    return drive_devices<Display,Advance>(opts,monitor,view,driven) { svcs,service,op,id,values => false };
}

fn drive_devices<Display,Advance,Page>(opts: const RunOpts&, monitor: AudioMonitor&, view: Presentation?, driven: bool) -> i64 {
    if view { return drive_view<Display,Advance,Page>(opts,monitor,view,driven); }
    var module = WasmModule {};
    var source = GameSource {};
    var catalog = Catalog {};
    var frame = GpuFrame {};
    var scene = GpuScene {};
    var assets = AssetStore {};
    var local_view = Presentation {source,module,catalog,frame,scene,assets};
    return drive_view<Display,Advance,Page>(opts,monitor,local_view,driven);
}

fn drive_view<Display,Advance,Page>(opts: const RunOpts&, monitor: AudioMonitor&, view: Presentation&, driven: bool) -> i64 {
    var capture = SystemCapture {};
    if !systems_file(capture) { return 1; }
    var session_a = PenSession {};
    if opts.checkout || opts.dev_dir.len > 0 || capture.path.len > 0 { session_a.capture .= capture; }
    var metrics = ReportTimings {};
    if opts.packaged && !opts.checkout && !opts.browser && opts.replay_file.len == 0 &&
       opts.spectator.len == 0 && !driven {
        var path: u8[>..] = [];
        if opts.data_dir.len > 0 { path.append(opts.data_dir); }
        else { settings_directory(opts.game_dir,false,path); }
        report_open(metrics,opts.game_dir,path,opts.shipping);
    }
    let status = play_session<Display,Advance,Page>(opts,monitor,driven,session_a,metrics,
        view.frame,view.scene,view.assets,view.source,view.code,view.catalog);
    // Also drain on an early guest or host error, before device shutdown.
    const if !WEB_GUEST { if !gpu_collect(view.frame) { return 1; } }
    if metrics.started > 0 { report_frame(metrics,clock_ns()-metrics.started); }
    const if !WEB_GUEST {
        if status == 0 { save_preload(view.frame.loads); }
    }
    if metrics.crash_at > 0 && metrics.crash_at == metrics.count {
        let why = str("PEN_CRASH_TEST: a crash at frame ",metrics.count,", as asked");
        report_stopped(metrics,why,true);
        return 101;
    } else {
        if metrics.count > 0 && (report_consent(metrics.dir)&2) != 0 { report_performance(metrics); }
        if status == 1 && metrics.crashes.len > 0 {
            report_stopped(metrics,session_a.err,false);
        }
    }
    if !system_close(capture) { write_stderr("cannot finish system trace\n"); return 1; }
    return status;
}

fn log_build(host: RemoteHost&, name: const u8[:], build: BuildReport) {
    if build.elapsed_ns < 0 { return; }
    var line = str("plugins: ",name," compiled (");
    phase_ms(line,(build.elapsed_ns/1000000000.0) as! f32,100);
    if build.changed { line.append(" s)"); } else { line.append(" s, unchanged)"); }
    log_line(host,1.0,line,false);
}

// Write the scene as it is now, both as the game's own file and as text.
fn keep_scene(game: LiveGame&, map: SceneText&, path: const u8[:], error: u8[>..]&) -> bool {
    var scene: f32[>..] = [];
    var why: u8[>..] = [];
    if !game.sess.has_scenes { why.append("this game has no scenes"); }
    else if !session_state_lanes(game,OP_SCENE,scene) { format(why,"could not read the scene: ",game.sess.err); }
    else if !write_scene(path,game.sess.schema,scene) { format(why,"could not write ",path); }
    else if map.on && !scene_text_write(map,scene) { format(why,"could not write ",map.path,": ",map.error); }
    if why.len > 0 && error.len == 0 { error.append(why); }
    return why.len == 0;
}

fn finish_film(film: Film&, live: LiveControl&, fps: f64) {
    var item: u8[>..] = [];
    let saved = film_end(film,fps,item);
    if !saved {
        write_stderr(str("warning: could not save the film ",film.path,"\n"));
        if live.active && !film.player && live.error.len == 0 { format(live.error,"could not save the film ",film.path); }
    }
    else if film.player { live_item(live.marks,item); }
    else { live_item(live.captures,item); }
}

fn play_session<Display,Advance,Page>(opts: const RunOpts&, monitor: AudioMonitor&, driven: bool,
                                      session_a: PenSession&, metrics: ReportTimings&,
                                      graphics: GpuFrame&, gpu_scene: GpuScene&, asset_store: AssetStore&,
                                      source: GameSource&, module_a: WasmModule&, cat_a: Catalog&) -> i64 {
    if opts.frame_budget > 0.0 && !opts.gpu {
        write_stderr("error: --frame-budget requires --gpu\n"); return 2;
    }
    let developing = opts.dev_dir.len > 0;
    var dev = Development {};
    // Why the loaded assets are older than their files, if they are.
    var assets_refused: u8[>..] = [];
    if developing {
        if opts.replay_file.len > 0 { write_stderr("error: cannot reload during replay\n"); return 2; }
        let _,_ = dev_poll(dev,opts.dev_dir);
    }
    var module_b = WasmModule {};
    var vm_a = WasmVm {};
    var vm_b = WasmVm {};
    vm_a.deadline_ns = opts.deadline_ns;
    vm_b.deadline_ns = opts.deadline_ns;
    var session_b = PenSession {};
    if !opts.browser && opts.deadline_ns == 0 {
        // Development engines interrupt after five seconds in guest
        // code. Other native players allow a minute for a reply.
        session_a.turn_seconds = if developing { 5 } else { 60 };
        session_b.turn_seconds = session_a.turn_seconds;
    }
    session_b.capture .= session_a.capture;
    if opts.browser { session_a.web_slot = 1; session_b.web_slot = 2; }
    if opts.aot {
        session_a.aot_slot = 1;
        session_a.aot_cache = !opts.no_wasm_cache;
    }
    var bytes_b: u8[>..] = [];
    var cat_b = Catalog {};
    var scene_a = RetainedScene {};
    var scene_b = RetainedScene {};
    var adapter_a = StateAdapter {};
    var adapter_b = StateAdapter {};
    var slot_a = LiveGame { session_a,module_a,vm_a,source.wasm,cat_a,scene_a,adapter_a };
    var slot_b = LiveGame { session_b,module_b,vm_b,bytes_b,cat_b,scene_b,adapter_b };
    var active: LiveGame& = slot_a;
    var spare: LiveGame& = slot_b;
    var assets_dir: u8[>..]& = source.assets;
    var scene_path: u8[>..]& = source.scene;
    var err: u8[>..] = [];

    let target_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if active.bytes.len == 0 && !load_game_and_catalog(target_dir, active.bytes, assets_dir, scene_path, active.cat, err, opts, false) {
        active.sess.err.append(err);
        write_stderr("error: "); write_stderr(err); write_stderr("\n");
        return 1;
    }

    if !read_adapter(active.adapter,assets_dir,false) { return 1; }

    let offer = !opts.aot && !opts.no_wasm_cache && !developing && !driven;
    if source.compiled { session_a.aot_slot = 1; }
    if offer { session_a.aot_cache = true; }
    if !session_start(active.sess,active.code,active.vm,active.bytes,if offer { 1 } else { 0 },source.compiled) {
        write_stderr("error: "); write_stderr(active.sess.err); write_stderr("\n");
        return 1;
    }

    if session_a.aot_slot != 0 {
        session_b.aot_slot = 2;
        session_b.aot_cache = session_a.aot_cache;
    }

    var mod_mod = WasmModule {};
    var mod_vm = WasmVm {};
    var pm = Mods {};
    if !mods_load(pm,mod_mod,mod_vm,opts.mod_paths) { return 1; }
    var first_picture = opts.startup != 0 && !driven;
    const if !WEB_GUEST {
        if first_picture {
            startup_mark(opts.startup,"program loaded");
            if opts.gpu && !startup_device(opts.startup) {
                write_stderr("could not initialize GPU\n");
                return 1;
            }
        }
    }

    var data_dir: u8[>..] = [];
    if opts.data_dir.len > 0 { data_dir.append(opts.data_dir); }
    else { settings_directory(target_dir, opts.checkout, data_dir); }
    var quicksave: u8[>..] = [];
    var edited: u8[>..] = [];
    path_join(data_dir, "quicksave.bin", quicksave);
    path_join(data_dir, "main.scene", edited);
    let kept_scene = opts.scene_file.len == 0 || opts.scene_file[..] == edited[..] ||
                     opts.scene_file[..] == quicksave[..];
    if opts.scene_file.len > 0 { edited.clear(); edited.append(scene_path); }
    var empty_f32: f32[>..] = [];
    var initial: f32[>..] = [];
    var response: f32[>..] = [];
    // Optional replay mode
    var primary = RecordingData {};
    var alternate = RecordingData {};
    var history: RecordingData& = primary;
    var candidate: RecordingData& = alternate;
    let from_file = opts.replay_file.len > 0;
    let watching = opts.spectator.len != 0;
    let recorded = from_file || watching;
    let networking = opts.net_spec.len > 0;
    var link = NetLink {};
    var net = NetSession {};
    if networking && (watching || opts.replay_file.len > 0 || developing) {
        write_stderr("error: --net needs a live game\n"); return 2;
    }
    let streaming = opts.broadcast_to.len != 0;
    var stream = Broadcast {};
    if streaming && (watching || developing) {
        write_stderr("error: --broadcast needs a live game or recording\n"); return 2;
    }
    var watch = Watch {};
    if watching {
        if opts.replay_file.len > 0 || developing || opts.script_text.len > 0 || opts.file_steps.len > 0 {
            write_stderr("error: --spectate supplies its own input and game timeline\n");
            return 2;
        }
        if !watch_connect(watch,opts.spectator) || !watch_receive(watch,history,active.sess.schema) {
            write_stderr(str("error: could not start stream at ",opts.spectator,"\n"));
            return 1;
        }
        write_stderr(str("watching ",opts.spectator," from frame ",watch.next,"\n"));
    }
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
    }

    var sc = ScriptRunner {};
    var decl = Declarations {};
    if !read_script(opts,sc,decl) { return 1; }
    let has_script = sc.steps.len > 0;
    let listening = opts.listen.len != 0;
    if listening && (has_script || recorded || networking || streaming || driven) {
        write_stderr("error: --devtools-listen needs a live local session without scripted controls\n"); return 2;
    }
    let open_tools = opts.overlay || tool_environment();
    var asked = open_tools || opts.overlay_file.len != 0;
    var script_history = false;
    for step in sc.steps {
        if step.kind == STEP_REWIND || step.kind == STEP_REPLAY || step.kind == STEP_REPORT { script_history = true; }
        if step.kind == STEP_OVERLAY || (step.kind == STEP_SHOT && step.a != 0.0) { asked = true; }
    }
    var tools = ToolsGuest {layout:empty_layout()};
    var access = PageAccess {};
    var cursor_hidden = false;
    var tools_code = WasmModule {};
    var tools_vm = WasmVm {};
    var tools_session = PenSession {};
    tools_session.turn_seconds = session_a.turn_seconds;
    if opts.browser { tools_session.web_slot = 3; }
    if opts.aot { tools_session.aot_slot = 3; tools_session.aot_cache = !opts.no_wasm_cache; }
    var tools_bytes: u8[>..] = [];
    var tools_catalog = Catalog {};
    var tools_scene = RetainedScene {};
    var tools_adapter = StateAdapter {};
    var program = LiveGame {tools_session,tools_code,tools_vm,tools_bytes,tools_catalog,tools_scene,tools_adapter};
    var composite = Framebuffer {};
    let local = !networking && !recorded && !streaming;
    // An agent steers any local development session through its checkout.
    let steerable = developing && local && !driven && !opts.browser;
    let inspectable = !opts.browser && opts.gpu && (opts.checkout || developing) && local && !driven;
    let available = (!developing || dev.tools > 0) && (asked || steerable || (!opts.headless && local)) && !driven &&
        (!opts.checkout || opts.tools_build.elapsed_ns >= 0) && file_exists(str(target_dir,"/.pen/runtime/devtools.wasm"));
    if available && !local {
        write_stderr("error: the developer console needs a local live session\n"); return 2;
    }
    var running = available;
    if running && !tools_start(tools,program,active.cat,target_dir,opts.width,opts.height,open_tools) {
        write_stderr(str("devtools: startup failed ",tools.err,tools_session.err,"\n"));
        let _ = session_stop(program.sess,program.code,program.vm);
        if asked && !developing { return 1; }
        running = false;
    }
    var hooks = PageHooks {};
    const if WEB_GUEST { hooks.enabled = page_qualify(); }
    var live = LiveControl {};
    var film = Film {};
    var map = SceneText {};
    var map_lanes: f32[>..] = [];
    var map_due = false;
    let debugging = listening || running || steerable || (hooks.enabled && local) ||
        (developing && local && (opts.browser || file_exists(str(opts.dev_dir,"/tools"))));
    var profile = FrameProfile {};
    const if !WEB_GUEST {
        if !driven && !configure_profile(profile) { return 1; }
    }
    let limit = if opts.frames >= 0 { opts.frames } else { profile.smoke };
    let max_frames: i64 = if watching {
        if limit > 0 { limit } else { 2147483647 }
    } else if from_file && limit <= 0 && !has_script && opts.headless {
        history.frames.len
    } else if limit >= 0 {
        limit
    } else if !opts.headless || developing || listening || profile.wanted >= 0 {
        2147483647
    } else if has_script {
        1000000
    } else {
        1
    };

    // Keep a single history for rewind and recording. Serialize only the
    // surviving branch, including any saves loaded between input ticks.
    let recording_active = opts.record_file.len > 0;
    var trace = FrameTrace {};
    if opts.trace_file.len > 0 && (!ensure_directory(path_dir(opts.trace_file)) || !write_file(opts.trace_file,"")) {
        write_stderr(str("error: creating trace ",opts.trace_file,"\n")); return 1;
    }
    var tl = Timeline {};
    var edits = EditHistory {};
    var replacement = Replacement {width: opts.width,height: opts.height,gpu: opts.gpu,layout: empty_layout()};
    replacement.assets.append(assets_dir);
    if recorded && !read_edits(edits,history.scene_header) { return 1; }
    var interface = TreeDump {};
    const if !WEB_GUEST {
        if !tree_dump_open(interface,target_dir,opts.checkout,!opts.headless) { return 1; }
    }
    var audit = UiAudit {};
    if !opts.browser && !audit_open(audit) { return 1; }
    var fb = Framebuffer {};
    let cold = graphics.target == 0;
    let making_movie = opts.movie_dir.len > 0;
    let settle = !opts.no_settle && (opts.settle || opts.headless || making_movie);
    // A replay, external driver or editor can display a picture before
    // the first live input. Keep their catalog available immediately.
    var deferred = !settle && !driven && !recorded && !developing && !debugging && !networking;
    if cold && !deferred { load_assets(assets_dir,active.cat,asset_store); }
    if opts.gpu && !opts.browser {
        var value: u8[>..] = [];
        graphics.timing.detail = profile.wanted > 0;
        graphics.timing.log = env("PEN_GPU_TIMES",value);
        graphics.timing.budget = opts.frame_budget;
        graphics.timing.enabled = graphics.timing.detail || graphics.timing.log || opts.frame_budget > 0.0;
    }
    graphics.report_visibility = debugging;
    let overlap_pictures = opts.overlap && opts.headless && opts.gpu && !opts.browser;
    let offscreen_overlap = overlap_pictures && local && !debugging && !driven && !developing && !making_movie;
    var need_render = overlap_pictures || (first_picture && opts.gpu) || profile.active || (opts.gpu && opts.settle && settle) || graphics.timing.enabled || making_movie || !opts.headless || driven || debugging || audit.file.len > 0 || opts.shots_dir.len > 0 || opts.shot_file.len > 0 || opts.overlay_file.len > 0;
    for step in sc.steps {
        if step.kind == STEP_SHOT || step.kind == STEP_REGION || step.kind == STEP_POINT || step.kind == STEP_FILM {
            need_render = true; break;
        }
    }

    if opts.gpu {
        gpu_scene.fields.resize(active.cat.materials.len,FieldImage {});
    }
    const if !WEB_GUEST {
        // The readable scene is part of the source, next to main.scene.
        if steerable && active.sess.has_scenes && opts.scene_file.len == 0 &&
           !scene_text_open(map,assets_dir,str(target_dir,"/src/main.scene.json"),false) {
            scene_text_refuse(map);
            write_stderr(str(map.error,"\n"));
        }
    }
    // A replay starts at the snapshot *after* validation. Recover the
    // opening display history in an independent invocation when drawing.
    let start_display = !recorded || (opts.gpu && need_render);
    var resumed = false;
    const if WEB_GUEST { resumed = page_spectate_active() == 0 && read_page_save("pen.autosave",active.sess.schema,initial); }
    else { resumed = !recorded && read_saved(quicksave, active.sess.schema, initial); }
    if start_display {
        let ready = if resumed { restore_fresh(active.adapter,active.sess,active.code,active.vm,initial) }
                    else { session_request(active.sess,active.code,active.vm,OP_CREATE,initial,response) };
        if !ready {
            write_stderr("error: could not initialize game: "); write_stderr(active.sess.err); write_stderr("\n");
            return 1;
        }
        if !resumed { session_accept(active.sess); }
        if !resumed && active.sess.has_scenes {
            let path = if !recorded && !map.on && file_exists(edited) { edited[..] } else { scene_path[..] };
            var described = false;
            const if !WEB_GUEST {
                if map.on && read_file(map.path,map.seen) {
                    described = scene_text_parse(map.description,map.seen,initial,map.error);
                    if !described { scene_text_refuse(map); write_stderr(str(map.path,": ",map.error,"\n")); }
                }
            }
            if described || read_saved(path, active.sess.schema, initial) {
                if !load_scene_state(active.adapter,active.sess,active.code,active.vm,initial) {
                    write_stderr("error: startup scene refused\n"); return 1;
                }
            }
        }
    }

    var front: f32[>..] = [];
    var last_lay = empty_layout();
    var startup_loading = false;
    var loading = false;
    if start_display {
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
        const if WEB_GUEST {
            if resumed { page_note("resuming the saved state"); }
        }
        if first_picture { startup_mark(opts.startup,"game's first frame"); }
        if cold && opts.gpu { mesh_updates(gpu_scene,output,first,0.0); }
        // A newly opened game starts with catalog geometry pending. The
        // engine's own sky, terrain and water already contribute light.
        // Preserve that meter reading even when adaptation dt stays zero.
        let meter_first = output[HDR_EXPOSURE_AUTO] != 0.0 || needs_history(output);
        // Decode the opening materials while the device meters the sky and
        // the host loads the meshes. Browser devices own their asset queues.
        var queued_images = false;
        const if !WEB_GUEST {
            if cold && settle && opts.gpu && need_render && !driven {
                if !gpu_open_features(graphics,asset_store) { return 1; }
                if graphics.open_images {
                    queued_images = opening_textures(assets_dir,asset_store,output,first,active.scene);
                }
            }
        }
        if cold && settle && opts.gpu && need_render && meter_first {
            graphics.loading_assets = true;
            graphics.history_only = true;
            if !Display(WINDOW_GPU,starting,fb.rgba,active.cat,output,first,assets_dir,
                        graphics,gpu_scene,asset_store,active.scene) { return 1; }
            graphics.history_only = false;
            graphics.loading_assets = false;
        }
        // Prepare the opening picture without a guest tick, input or audio.
        if cold && settle && need_render && !driven && !opts.browser {
            let since = clock_ns();
            prepare_frame_assets(assets_dir,active.cat,asset_store,output,first,active.scene,opts.gpu);
            if opts.gpu {
                let timed = graphics.timing.enabled;
                graphics.timing.enabled = false;
                // Rust keeps drawing under the 0.6 s loading veil. Settle
                // indirect light probes in regular play too. A fixed 60 Hz
                // interval makes this independent of disk and GPU speed.
                let temporal = needs_history(output) || output[HDR_QUALITY_RAY_TRACING] > 0.0 ||
                               output[HDR_QUALITY_VOLUMETRICS] > 0.0;
                let warm = output[HDR_QUALITY_DDGI] > 0.0 || (opts.visual && temporal);
                let drawn: i64 = if meter_first { 1 } else { 0 };
                let draws: i64 = if warm { 36-drawn } else { 1 };
                // The startup picture warms assets without a live retained
                // table. Assign persistent slots on the first normal tick.
                graphics.settling = true;
                for i in draws {
                    graphics.history_only = i+1 < draws;
                    if warm && i+drawn > 0 { gpu_scene.post.effects.frame += 1; }
                    if !Display(WINDOW_GPU,starting,fb.rgba,active.cat,output,first,assets_dir,
                                graphics,gpu_scene,asset_store,active.scene) { return 1; }
                }
                const if !WEB_GUEST { if queued_images { opening_end(); } }
                graphics.settling = false;
                graphics.timing.enabled = timed;
                if first_picture {
                    startup_mark(opts.startup,"first complete frame");
                    first_picture = false;
                }
            }
            if opts.startup != 0 && opts.gpu { startup_mark(opts.startup,"settled"); }
            if opts.settle || opts.verbose {
                write_stderr(str("settled in ",(clock_ns()-since)/1000000," ms\n"));
            }
        }
        if driven { front.append(output); last_lay = first; }
        loading = output[HDR_LOADING] != 0.0;
        startup_loading = loading;
    }
    // Keep an initial moment only for sessions that retain inputs.
    let keep_inputs = opts.history || !opts.headless || developing || debugging || networking ||
        streaming || recording_active || script_history || driven;
    if recorded {
        if start_display {
            retained_clear(active.scene);
            if !restart_program(active.sess,active.code,active.vm) {
                write_stderr("error: could not reopen recording guest\n");
                return 1;
            }
        }
        var validation: f32[>..] = [];
        if !restore_fresh(active.adapter,active.sess,active.code,active.vm,history.start_state) ||
           !validate_checkpoint(active,history.start_state,opts.width,opts.height,validation) {
            write_stderr("error: failed to restore recording start state\n");
            return 1;
        }
        if from_file && keep_inputs {
            timeline_push_moment(tl,edits,0,history.start_state,1,0.0);
        }
    } else if keep_inputs && !start_history(active,edits,history,tl) { return 1; }

    if networking {
        if !net_open(link,opts.net_spec,target_dir,opts.checkout) { return 1; }
        net_setup(net,link,active.bytes,history,opts.width,opts.height);
        while !net.connected { if !net_poll(net,link,true) { return 1; } }
        if net.adopted {
            if !watch_start(net.moment,history,active.sess.schema) || !read_edits(edits,history.scene_header) ||
               !restore_game(active.adapter,active.sess,active.code,active.vm,history.start_state) {
                write_stderr("net: host moment refused\n"); return 1;
            }
            retained_clear(active.scene);
            timeline_truncate(tl,0);
            timeline_push_moment(tl,edits,0,history.start_state,1,0.0);
            write_stderr("net: playing from the host's moment\n");
        }
    }

    if need_render && !driven {
        fb_init(fb, opts.width, opts.height);
        if opts.shots_dir.len > 0 {
            let _ = make_dir(opts.shots_dir);
        }
    }

    var svcs = HostServices {};
    services_init(svcs, assets_dir, opts.browser);
    svcs.reports_dir.append(metrics.dir);
    let measure_frames = metrics.dir.len > 0 || metrics.crashes.len > 0 || metrics.crash_at > 0;
    // Keep recent frame times for a local report even in an unpackaged
    // checkout. Queued performance reports still measure live play only.
    let local_timings = !measure_frames && !opts.browser && !driven;
    svcs.urls = !opts.headless && !opts.browser && !driven;
    svcs.display = !opts.headless && !opts.browser && !driven && !recorded && !networking;
    var steam_app: u8[>..] = [];
    svcs.steam = !opts.headless && !opts.browser && !driven && env("SteamAppId",steam_app);
    if svcs.steam { svcs.workshop_scene.append(edited); }
    svcs.clipboard = opts.clipboard && !opts.headless && !opts.browser;
    load_settings(svcs, data_dir);
    const if !WEB_GUEST {
        if opts.gpu {
            var raw: u8[>..] = [];
            if env("PEN_RAY_PREFERENCES",raw) {
                let base, ok = parse_i64_simple(raw);
                if !ok || base < 0 || base > ENGINE_PREFERENCES-3 {
                    write_stderr("PEN_RAY_PREFERENCES requires a game preference index from 0 to 61\n");
                    return 1;
                }
                svcs.ray_base = base;
                let surface = svcs.game_preferences.len > base && svcs.game_preferences[base] == 1.0;
                let neural = svcs.game_preferences.len > base+1 && svcs.game_preferences[base+1] == 1.0;
                let vulkan = ray_defaults(graphics,surface,neural);
                svcs.ray_count = if vulkan { 2 } else { 1 };
                svcs.ray_values = [if graphics.surfels { 1.0 } else { 0.0 },
                                   if graphics.neural_enabled { 1.0 } else { 0.0 }];
            }
        }
        if svcs.display && !opts.size_set { restore_display(data_dir,svcs); }
        if !driven && !recorded && svcs.game_preferences.len == 0 {
            first_graphics_preset(svcs,assets_dir,opts.headless,opts.gpu);
        }
    }
    var kh = KernelHost {};
    var k_vm = WasmVm {};
    var k_code = WasmModule {};
    kernel_init(kh, active.code);
    if !recorded && !networking { kernel_devices(kh,active.bytes); }
    if kh.enabled {
        let manifest_dir = if opts.asset_path.len == 0 { path_dir(assets_dir) }
                           else if file_exists(target_dir) { path_dir(target_dir) } else { target_dir };
        let bounded,valid = worker_deadlines(manifest_dir);
        if !valid { write_stderr("invalid worker_deadlines in game.json\n"); return 1; }
        if bounded || developing { kh.batch_budget_ns = BATCH_DEADLINE_NS; }
    }

    var events: EventRecord[>..] = [];
    var input_pkt: f32[>..] = [];
    var back: f32[>..] = [];
    var render_pkt: f32[>..]& = back;
    var last_pkt: f32[>..]& = front;
    var pictured = false;
    var pending_history = false;
    var opening_assets = true;
    var frames_run: i64 = 0;
    var shots_written: i64 = 0;
    var rejected_frames: i64 = 0;
    var reset_time = true;
    // Recorded frames never tick the steady clock, including when a
    // second replay starts immediately at the end of the first one.
    var first_live = true;
    var restored_next = false;
    var exit_requested = false;

    if streaming && !broadcast_open(stream,opts.broadcast_to) {
        write_stderr(str("error: could not broadcast on ",opts.broadcast_to,"\n")); return 1;
    }
    let t_start = clock_ns();

    var editor = DeveloperAssets {};
    var atlas = ToolAtlas {};
    var observations = Observations {};
    var debug = RemoteHost {observations:observations,assets:editor,atlas:atlas,monitor:monitor,
                            recording:recording_active,live_local:!recorded && !networking && !streaming,log:process_log};
    debug.record_path.append(opts.record_file);
    debug.keep = opts.history || !opts.headless || developing || recorded || script_history;
    var packet_trace = PacketTrace {};
    var fragments = PendingFrames {};
    if profile.active && !debugging { debug.numbers.resize(DEVTOOLS_FRAME_COUNT,0.0); }
    log_build(debug,"dev tools",opts.tools_build);
    log_build(debug,"game",opts.game_build);
    if active.sess.restore_note.len > 0 { log_line(debug,0.0,active.sess.restore_note,false); }
    if debugging && !listening { remote_setup(debug,opts.width,opts.height,recording_active); }
    if listening && !remote_begin(debug,fragments,opts.listen,opts.width,opts.height,recording_active) {
        write_stderr(str("cannot listen for dev tools on ",opts.listen,"\n")); return 1;
    }
    const if !WEB_GUEST {
        if steerable {
            if !live_open(live,target_dir,opts.dev_dir) { write_stderr("warning: `pen live` cannot reach this session\n"); }
            debug.live .= live;
            if map.error.len > 0 { log_line(debug,5.0,map.error,true); }
        }
    }
    if opts.gpu && !opts.browser {
        if !g_adapter(metrics.adapter) { return 1; }
        if metrics.adapter.len > 0 { write_stderr(str("GPU: ",metrics.adapter,"\n")); }
        if debugging { debug.adapter.append(metrics.adapter); }
    }
    if debugging {
        debug.project.append(target_dir);
        editor.dir.append(assets_dir);
        if !opts.headless && !opts.browser && !opts.mute {
            send_word(WINDOW_AUDIO);
            var device: u8[>..] = [];
            if !read_exact(device,4) { return 1; }
            monitor.buffer = binary::u32le(device,0) as i64;
        }
    }
    // A replay file is a timeline with the cursor at the first input.
    // The same transport handles stepping, rewinding and playing on live.
    var file_playback = from_file && history.frames.len > 0;
    if file_playback {
        debug.cursor = 0;
        debug.replaying = true;
    }
    var saves = PageSaves {};
    const if WEB_GUEST { saves.previous = clock_ns(); }
    var pending_save = false;
    var imported_name: u8[>..] = [];
    var imported: f32[>..] = [];
    let live_window = !opts.headless && !opts.browser && local && !debugging && !driven &&
        !developing && !has_script && !making_movie;
    let desktop = !opts.headless && !opts.browser && !driven;
    // The native GPU retains the last game target. Developer views and
    // scenario drivers may use that same target for a different picture.
    let retain_target = opts.gpu && !opts.browser && !driven && !debugging && (opts.headless || !inspectable);
    let realtime = !opts.headless && !driven && !opts.steady_fps && !making_movie && !networking;
    let paced = desktop || (opts.headless && interface.dir.len > 0);
    var clock = GameClock {};
    var prefetched = false;
    var closed = false;
    var web_watching = false;
    var web_stream_closed = false;
    const if WEB_GUEST {
        if page_spectate_active() != 0 {
            web_watching = true;
            debug.live_local = false;
            debug.replaying = true;
            set_paused(sc,false);
        }
    }
    for turn in max_frames {
        if watching {
            while watch.cursor == history.frames.len && !watch.ended {
                if opts.record_file.len == 0 && watch.cursor > 0 {
                    rec_truncate(history,0);
                    watch.cursor = 0;
                }
                if !watch_receive(watch,history,active.sess.schema) {
                    write_stderr(str("error: stream interrupted or invalid at frame ",watch.next,"\n"));
                    return 1;
                }
                if watch.body[5] == 1 {
                    if !read_edits(edits,history.scene_header) ||
                       !restore_game(active.adapter,active.sess,active.code,active.vm,history.start_state) {
                        write_stderr("error: could not restore stream checkpoint\n");
                        return 1;
                    }
                    retained_clear(active.scene);
                    services_forget(svcs);
                    kernel_fence(kh);
                    mesh_forget(gpu_scene);
                    pending_history = false;
                    pictured = false;
                }
            }
            if watch.ended { break; }
        }
        var fidx = if watching { watch.cursor } else { turn };
        if watching { watch.cursor += 1; }
        if has_script && !watching && opts.frames < 0 && script_done(sc) && !(developing && !opts.headless) {
            break;
        }
        var reloaded = false;
        var refreshed = false;
        // An interrupted invocation is gone. Reconstruct the accepted
        // cursor before a build, tool or script asks for live state.
        let recovering = dev.restore;
        if recovering {
            debug.seek = remote_cursor(debug,history);
            sc.has_shot = false;
            sc.has_save = false;
            sc.has_load = false;
            sc.has_report = false;
            sc.rewind_frames = -1;
            sc.replay_seconds = 0.0;
            dev.restore = false;
        } else if developing {
            if opts.headless { dev_pace(dev); }
            let last_tools = dev.tools;
            let changed,art = dev_poll(dev,opts.dev_dir);
            if dev.stopped { break; }
            if debugging && local && dev.tools > last_tools {
                if running {
                    running = tools_reload(tools,program,active.cat,target_dir,replacement.width,replacement.height);
                } else {
                    running = tools_start(tools,program,active.cat,target_dir,replacement.width,replacement.height,open_tools);
                }
                if running && tools.err.len == 0 {
                    write_stderr("devtools: reloaded\n");
                    log_line(debug,2.0,"devtools: reloaded",false);
                } else {
                    let why = str("devtools: reload rejected ",tools.err,tools_session.err);
                    write_stderr(str(why,"\n")); log_line(debug,2.0,why,true);
                }
            }
            if changed {
                var layout = empty_layout();
                var start: f32[>..] = [];
                dev.refused.clear();
                if replace_program<Display>(active,spare,target_dir,replacement.width,replacement.height,render_pkt,layout,start,edits,opts.gpu,dev.refused) {
                    let old: LiveGame& = active;
                    active .= spare;
                    spare .= old;
                    let previous: f32[>..]& = last_pkt;
                    last_pkt .= render_pkt;
                    render_pkt .= previous;
                    last_lay = layout;
                    loading = last_pkt[HDR_LOADING] != 0.0;
                    startup_loading = loading;
                    sem_reset(observations,SEM_REBUILT);
                    // Reload preserves the cursor and input on both sides.
                    // A recording boundary is independent of rewind cadence.
                    tl.build += 1;
                    let at = remote_cursor(debug,history);
                    if tl.moments.len > 0 && tl.moments[tl.moments.len-1].frame_idx == at {
                        timeline_truncate(tl,tl.moments.len-1);
                        timeline_push_moment(tl,edits,at,start,1,0.0);
                    }
                    if debug.recording {
                        // Export only the part run by this executable.
                        debug.record_first = at;
                        debug.record_state.clear();
                        debug.record_state.append(start);
                        debug.record_edits.clear();
                        write_edits(edits,debug.record_edits);
                        if debugging { debug.numbers[DEVTOOLS_FRAME_RECORDING] = (debug.base+at) as f32; }
                    }
                    services_forget(svcs);
                    mesh_cut(gpu_scene);
                    kernel_fence(kh);
                    clear_module(k_code);
                    kernel_init(kh,active.code);
                    kernel_devices(kh,active.bytes);
                    if dev.rejected {
                        if sc.resume_after_reload { set_paused(sc,false); }
                        dev.rejected = false;
                    }
                    const if WEB_GUEST { page_rejection(""); }
                    reloaded = true;
                    assets_refused.clear();
                    let note = str("game reloaded at frame ",frames_run,", state preserved");
                    session_note(note);
                    log_line(debug,2.0,note,false);
                } else { log_line(debug,2.0,str("reload rejected: ",dev.refused),true); }
            }
            if art && !reloaded {
                let _ = read_adapter(active.adapter,assets_dir,false);
                var why: u8[>..] = [];
                if replace_assets<Display>(active,spare.cat,assets_dir,replacement.width,replacement.height,last_pkt,last_lay,opts.gpu,why) {
                    refreshed = true;
                    session_note(str("assets reloaded at frame ",frames_run));
                    assets_refused.clear();
                } else {
                    let message = str("asset reload rejected: ",why);
                    write_stderr(str(message,"\n"));
                    log_line(debug,2.0,message,true);
                    assets_refused.clear();
                    assets_refused.append(message);
                }
            }
            if reloaded || refreshed {
                editor.originals.clear();
                editor.versions.clear();
                atlas_reset(atlas);
                pictured = false;
                load_assets(assets_dir,active.cat,asset_store);
                services_reload_text(svcs,assets_dir);
                if opts.gpu { reload_picture(graphics,gpu_scene,active.cat,last_pkt,last_lay,refreshed); }
            }
        }
        if !prefetched { events.clear(); }
        if driven {
            var next = Advance(active,events,last_pkt,last_lay,fb,pictured,frames_run,exit_requested);
            while next == DRIVE_PICTURE {
                if pictured || !last_lay.valid ||
                   !render_picture<Display>(fb,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                            graphics,gpu_scene,replacement,events,active.cat) { return 1; }
                pictured = true;
                next = Advance(active,events,last_pkt,last_lay,fb,pictured,frames_run,exit_requested);
            }
            if exit_requested || next != DRIVE_TICK { break; }
        }
        // Advance the meter, probe captures and camera history on skipped headless frames.
        // A shot of the final packet will already do this when it is drawn.
        if pending_history && !pictured && last_lay.valid {
            if !draw_history<Display>(fb,last_pkt,last_lay,asset_store,active,assets_dir,graphics,gpu_scene,events) { return 1; }
        }
        pending_history = false;
        // The applying frame was encoded at the previous resolution. Switch
        // the input grid, device and render targets together on the next tick.
        // Movie encoders need a fixed frame size for the entire recording.
        const if !WEB_GUEST {
            let w = svcs.display_choice.width as i64;
            let h = svcs.display_choice.height as i64;
            if svcs.display && !making_movie && w > 0 && h > 0 &&
               (w != replacement.width || h != replacement.height) {
                if opts.gpu && !gpu_collect(graphics) { return 1; }
                var view = GpuFrame {width: w as u32, height: h as u32};
                if !Display(WINDOW_RESIZE,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                            view,gpu_scene,asset_store,active.scene) { return 1; }
                replacement.width = w;
                replacement.height = h;
                if opts.gpu { reload_picture(graphics,gpu_scene,active.cat,last_pkt,last_lay,true); }
                pictured = false;
                if debug.numbers.len > 0 {
                    debug.numbers[DEVTOOLS_FRAME_WIDTH] = w as f32;
                    debug.numbers[DEVTOOLS_FRAME_HEIGHT] = h as f32;
                }
            }
        }
        if prefetched {
            prefetched = false;
            if closed { break; }
        } else if !opts.headless {
            if !Display(WINDOW_POLL,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                         graphics,gpu_scene,asset_store,active.scene) { break; }
        }
        const if !WEB_GUEST {
            if !opts.headless { access_window_input(interface,events,tools.events,running,watching || debug.replaying); }
            if interface.dir.len > 0 {
                access_input(interface,events,tools.events,running,watching || debug.replaying);
            }
        }
        var request_report = false;
        if desktop {
            sc.advancing = false;
            sc.has_report = false;
            request_report = desktop_shortcuts(debug,sc,history,tl,events,!networking && !watching && !recovering);
        }
        if inspectable && !debugging { tools_route(tools,events,0,gpu_scene.inspector,true,false); }
        var timing = FrameClock {};
        if profile.active || debug.measuring { timing.start = clock_ns(); }
        var past = false;
        if !recovering && (debugging || opts.browser) {
            if listening && opts.headless && !developing { dev_pace(dev); }
            sc.advancing = false;
            const if WEB_GUEST {
                page_actions(events,tools.events,running);
                let now = clock_ns();
                if !web_watching && now-saves.previous >= 5000000000 {
                    saves.previous = now;
                    autosave_page(saves.game,"pen.autosave",active);
                    if running {
                        saves.tools.dirty = true;
                        autosave_page(saves.tools,"pen.devtools",program);
                    }
                }
                while true {
                    let key = browser_shortcut();
                    if key == 0 { break; }
                    if !web_watching { transport_shortcut(debug,sc,history,tl,key); }
                }
                while web_watching && !web_stream_closed {
                    var raw: u8[>..] = [];
                    let size = page_spectate_poll(raw) as i64;
                    if size == 0 { break; }
                    if size < 0 {
                        web_stream_closed = true;
                        if !watch.started && !watch.ended {
                            write_stderr("error: could not connect to stream\n");
                            return 1;
                        }
                        break;
                    }
                    if size > STREAM_MESSAGE {
                        write_stderr("error: stream message too large\n");
                        return 1;
                    }
                    raw.resize(size,0);
                    if page_spectate_poll(raw) != size {
                        write_stderr("error: could not read stream message\n");
                        return 1;
                    }
                    if !watch_apply(watch,raw,history,active.sess.schema) {
                        write_stderr(str("error: stream interrupted or invalid at frame ",watch.next,"\n"));
                        return 1;
                    }
                    if raw[5] == 1 {
                        replacement.checkpoint = true;
                        let accepted = read_edits(edits,history.scene_header) &&
                            replace_state<Display>(active,spare,history.start_state,false,empty_f32,replacement);
                        replacement.checkpoint = false;
                        if !accepted {
                            write_stderr("error: could not restore stream checkpoint\n");
                            return 1;
                        }
                        retained_clear(active.scene);
                        sem_reset(observations,SEM_REBUILT);
                        restored_next = false;
                        timeline_truncate(tl,0);
                        timeline_push_moment(tl,edits,0,history.start_state,1,0.0);
                        last_pkt.clear();
                        last_pkt.append(replacement.packet);
                        last_lay = replacement.layout;
                        pictured = false;
                        pending_history = false;
                        if opts.gpu { reload_picture(graphics,gpu_scene,active.cat,last_pkt,last_lay,false); }
                        services_forget(svcs);
                        svcs.replay_preferences = false;
                        kernel_fence(kh);
                        mesh_forget(gpu_scene);
                        mesh_cut(gpu_scene);
                        clock = GameClock {};
                        debug.queued.clear();
                        debug.base = watch.next as i64;
                        debug.cursor = 0;
                        debug.step = 0;
                        debug.seek = -1;
                        debug.replaying = true;
                        debug.live_local = false;
                        set_paused(sc,false);
                        pending_save = false;
                        file_playback = false;
                        replacement.changed = false;
                        page_note(str("watching stream from frame ",watch.next));
                    } else if raw[5] == 2 && debug.cursor < 0 {
                        debug.cursor = watch.cursor;
                    }
                }
                if web_watching {
                    if !watch.started || watch.cursor >= history.frames.len {
                        if watch.ended || web_stream_closed {
                            web_watching = false;
                            debug.cursor = -1;
                            debug.replaying = false;
                            debug.live_local = true;
                            set_paused(sc,true);
                            browser_transport(debug.base+watch.cursor,true,false);
                            page_note(str(if watch.ended { "the stream ended at frame " }
                                          else { "the stream closed at frame " },
                                          debug.base+watch.cursor,", paused"));
                        } else {
                            browser_transport(debug.base+watch.cursor,false,true);
                        }
                        continue;
                    }
                    let at = history.frames[watch.cursor].input_start;
                    let sw,swok = whole_nonneg(history.inputs_pool[at+1]);
                    let sh,shok = whole_nonneg(history.inputs_pool[at+2]);
                    if swok && shok && sw >= 1 && sh >= 1 && sw <= 8192 && sh <= 8192 &&
                       (sw != replacement.width || sh != replacement.height) {
                        replacement.width = sw;
                        replacement.height = sh;
                        var view = GpuFrame {width: sw as u32, height: sh as u32};
                        if !Display(WINDOW_RESIZE,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                                    view,gpu_scene,asset_store,active.scene) { return 1; }
                        if debug.numbers.len > 0 {
                            debug.numbers[DEVTOOLS_FRAME_WIDTH] = sw as f32;
                            debug.numbers[DEVTOOLS_FRAME_HEIGHT] = sh as f32;
                        }
                    }
                }
                let width,height = page_arrival(candidate,active.sess.schema,imported,pending_save,imported_name);
                if width > 0 {
                    // Only commit to the new timeline and display size after
                    // the spare guest has accepted the starting checkpoint.
                    let old_w = replacement.width;
                    let old_h = replacement.height;
                    replacement.width = width;
                    replacement.height = height;
                    replacement.checkpoint = true;
                    let accepted = candidate.schema == active.sess.schema &&
                        replace_state<Display>(active,spare,candidate.start_state,false,empty_f32,replacement);
                    replacement.checkpoint = false;
                    if accepted {
                        if width != old_w || height != old_h {
                            var view = GpuFrame {width: width as u32,height: height as u32};
                            if !Display(WINDOW_RESIZE,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                                        view,gpu_scene,asset_store,active.scene) { return 1; }
                        }
                        let old: RecordingData& = history;
                        history .= candidate;
                        candidate .= old;
                        sem_reset(observations,SEM_REBUILT);
                        restored_next = false;
                        if !read_edits(edits,history.scene_header) { return 1; }
                        timeline_truncate(tl,0);
                        timeline_push_moment(tl,edits,0,history.start_state,1,0.0);
                        last_pkt.clear();
                        last_pkt.append(replacement.packet);
                        last_lay = replacement.layout;
                        pictured = false;
                        pending_history = false;
                        if opts.gpu { reload_picture(graphics,gpu_scene,active.cat,last_pkt,last_lay,false); }
                        services_forget(svcs);
                        svcs.replay_preferences = false;
                        kernel_fence(kh);
                        mesh_cut(gpu_scene);
                        clock = GameClock {};
                        debug.queued.clear();
                        debug.base = 0;
                        debug.cursor = 0;
                        debug.step = 0;
                        debug.seek = -1;
                        debug.replaying = true;
                        debug.recording = false;
                        debug.record_pending = false;
                        debug.live_local = false;
                        if debug.numbers.len > 0 {
                            debug.numbers[DEVTOOLS_FRAME_RECORDING] = -1.0;
                            debug.numbers[DEVTOOLS_FRAME_WIDTH] = width as f32;
                            debug.numbers[DEVTOOLS_FRAME_HEIGHT] = height as f32;
                        }
                        set_paused(sc,false);
                        pending_save = false;
                        web_watching = false;
                        file_playback = true;
                        replacement.changed = false;
                    } else {
                        replacement.width = old_w;
                        replacement.height = old_h;
                        write_stderr("could not restore recording\n");
                    }
                }
                if debug.baking {
                    var message: u8[>..] = [];
                    message.resize(MAX_SERVICE_DATA,0);
                    let size = browser_baked(message) as i64;
                    if size != 0 {
                        debug.baking = false;
                        remote_log(debug,str("bake: ",message[..abs(size)]),size < 0);
                    }
                }
            }
            if !audit.captured && last_lay.valid {
                let ui = last_pkt[last_lay.ui_start..last_lay.services_start];
                if ui != audit.previous[..] {
                    var empty: u8[>..] = [];
                    audit_read(audit,ui,empty,0,0,0);
                }
            }
            if running || inspectable { tools_route(tools,events,0,gpu_scene.inspector,inspectable,running); }
            if running && !tools_tick(tools,program,active,replacement.width,replacement.height,
                                     events,debug,packet_trace,audit,sc,history,tl) {
                write_stderr(str("devtools: stopped ",tools.err,tools_session.err,"\n"));
                let _ = session_stop(program.sess,program.code,program.vm);
                if asked && !developing { return 1; }
                running = false;
            }
            const if WEB_GUEST {
                if debugging && hooks.enabled && page_command(hooks) {
                    if !remote_answer(debug,packet_trace,audit,0,sc,active,history,tl,hooks.request,hooks.reply) {
                        hooks.reply.clear();
                        hooks.reply.append([1.0,SERVICE_STATUS_FAILED as f32,0.0,0.0]);
                    }
                    page_reply(hooks.reply);
                }
            }
            if listening && !remote_poll(debug,packet_trace,audit,fragments,sc,active,history,tl) { return 1; }
            const if !WEB_GUEST {
                if live.on {
                    for ev in events {
                        if ev.a == EV_POINTER_MOVE as f32 { live.pointer = [ev.c,ev.d]; }
                    }
                    live_poll(live,sc,replacement.width,replacement.height,debug.base+remote_cursor(debug,history));
                    if live.dropped {
                        live.dropped = false;
                        if !film.player { film.on = false; film.cells.clear(); }
                    }
                }
                if !map_due && scene_text_changed(map) {
                    if scene_text_parse(map.description,map.seen,map_lanes,map.error) { map_due = true; map.refused.clear(); }
                    else { scene_text_refuse(map); log_line(debug,5.0,map.refused,true); }
                }
            }
            if editor.rebound || editor.changed {
                pictured = false;
                if editor.rebound {
                    load_assets(assets_dir,active.cat,asset_store);
                    if opts.gpu { reload_picture(graphics,gpu_scene,active.cat,last_pkt,last_lay,true); }
                }
                for &preview in atlas.previews { preview.drawn = false; }
                editor_apply(editor,active.cat,asset_store);
            }
            if !draw_previews<Display>(atlas,active.cat,assets_dir,asset_store,opts.gpu) {
                remote_log(debug,"devtools: could not draw asset preview",true);
            }
            if debug.record_pending {
                // Both playback and this live branch start by validating
                // the displayed checkpoint, then restoring it again. The
                // simulation clock continues from the preceding input.
                debug.record_pending = false;
                debug.record_state.clear();
                debug.record_edits.clear();
                let at = remote_cursor(debug,history);
                replacement.checkpoint = true;
                let ready = session_state_lanes(active,OP_SNAPSHOT,debug.record_state) &&
                    replace_state<Display>(active,spare,debug.record_state,false,empty_f32,replacement);
                replacement.checkpoint = false;
                if ready {
                    if at < history.frames.len { history.frames[at].restored = true; }
                    else { restored_next = true; }
                    write_edits(edits,debug.record_edits);
                    debug.record_first = at;
                    debug.recording = true;
                    debug.numbers[DEVTOOLS_FRAME_RECORDING] = (debug.base+at) as f32;
                    const if WEB_GUEST { remote_log(debug,str("recording input from frame ",debug.base+at),false); }
                    else { remote_log(debug,str("recording input to ",debug.record_path," from frame ",debug.base+at),false); }
                    var keep = tl.moments.len;
                    while keep > 0 && tl.moments[keep-1].frame_idx >= at { keep -= 1; }
                    timeline_truncate(tl,keep);
                    timeline_push_moment(tl,edits,at,debug.record_state,gpu_scene.post.effects.frame,gpu_scene.elapsed);
                    last_pkt.clear();
                    last_pkt.append(replacement.packet);
                    last_lay = replacement.layout;
                    if opts.gpu { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
                    pictured = false;
                    services_forget(svcs);
                    svcs.replay_preferences = false;
                    kernel_fence(kh);
                    mesh_cut(gpu_scene);
                } else { remote_log(debug,"recording: could not restore the starting checkpoint",true); }
            }
        }
        if !recovering && (debugging || opts.browser || desktop) {
            if debug.seek < 0 && debug.recent < 0.0 {
                if debug.step > 0 { sc.advancing = true; debug.step -= 1; }
                if sc.paused && debug.save_imports.len > 0 { sc.advancing = true; }
                if sc.paused && !sc.advancing && debug.save_exports.len > 0 { remote_exports(debug,active); }
                if sc.paused && !sc.advancing && !running && !has_script && !reloaded && !refreshed && !audit.wanted && debug.shots.len == 0 && !request_report &&
                   !live.active && sc.release_tag == 0 && live.wanted.len == 0 && !map_due {
                    const if WEB_GUEST {
                        browser_transport(debug.base+remote_cursor(debug,history),true,debug.replaying);
                    }
                    clock = GameClock {};
                    if desktop { sleep_ms(8); }
                    continue;
                }
            }
        }
        // The overlay laid out this tick before the asset notifications.
        // Its focus changes belong with the window events already received.
        let live_count = events.len;
        // A cancelled request still releases the key or button it pressed.
        let steering = live.active || sc.release_tag != 0;
        if (has_script || steering) && !watching && !recovering {
            let stepping = (desktop || debugging) && sc.advancing;
            script_tick(sc, replacement.width, events);
            // The tools consume script input on their next tick. Route
            // against the layout they just published, preserving live input.
            if running { tools_route(tools,events,live_count,gpu_scene.inspector,false,true); }
            if inspectable {
                for ev in events[live_count..] {
                    if ev.a == EV_POINTER_MOVE as f32 {
                        gpu_scene.inspector.x = ev.c;
                        gpu_scene.inspector.y = ev.d;
                    }
                }
            }
            if stepping { sc.advancing = true; }
            const if !WEB_GUEST {
                let still = sc.paused && !sc.advancing;
                if steering && (still || debug.queued.len > 0) {
                    // Input for a paused game waits for its next frame, and
                    // goes there behind the input that already waits.
                    debug.queued.append(events[live_count..]);
                    events.resize(live_count,ev_make(0,0.0,0.0,0.0,0.0));
                }
                if steering && still {
                    // Nothing moves until the player or the compiler answers.
                    if sc.held != 0 && desktop { sleep_ms(8); }
                }
                if sc.held == STEP_MARK && (!live.on || live.marks.len > 0) { script_answered(sc); }
                if sc.held == STEP_AWAIT_BUILD && !map_due && scene_text_settled(map) {
                    let refused: const u8[:] = if dev.refused.len > 0 { dev.refused } else if assets_refused.len > 0 { assets_refused } else { map.refused };
                    live_built(live,sc,dev.build,dev.assets,refused);
                }
                if sc.ask_line.len > 0 && live.active {
                    var request: f32[>..] = [];
                    var answer: f32[>..] = [];
                    let op = live_operation(sc.ask_line,request);
                    let answered = op >= 0 && remote_answer(debug,packet_trace,audit,0,sc,active,history,tl,request,answer);
                    live_answer(live,if answered { op } else { -1 },answer);
                }
                if sc.has_scene && !keep_scene(active,map,scene_path,live.error) && !live.active {
                    write_stderr(str("error: ",live.error,"\n")); return 1;
                }
            }
            if sc.overlay_line.len > 0 && !(inspectable && viewport_command(gpu_scene.inspector,sc.overlay_line)) && running {
                tools_command(tools,sc.overlay_line);
            }
        }
        if request_report && !sc.has_report && !watching {
            sc.has_report = true;
            sc.report_path.clear();
        }
        const if !WEB_GUEST {
            // Finish the previous film before the frame that starts another.
            if film.on && (sc.film_cut || sc.film_every > 0 || live.film == -1) {
                finish_film(film,live,opts.fps);
            }
            if sc.film_every > 0 || live.film > 0 {
                let dir = if live.on { live.shots[..] } else if opts.shots_dir.len > 0 { opts.shots_dir[..] } else { "." };
                film.player = sc.film_every == 0;
                var name: u8[>..] = [];
                if film.player { live.mark_count += 1; format(name,"film-",live.mark_count); }
                else { name.append(sc.film_name); }
                if !ensure_directory(dir) || !film_begin(film,dir,name,if film.player { live.film } else { sc.film_every },frames_run) {
                    if !live.on { write_stderr(str("error: could not film to ",name,"\n")); return 1; }
                    if live.error.len == 0 { format(live.error,"could not film to ",name); }
                }
            }
            live.film = 0;
        }
        let seconds = if sc.replay_seconds > 0.0 { sc.replay_seconds } else { debug.recent };
        let recent = !recovering && seconds >= 0.0;
        debug.recent = -1.0;
        // Travel and paused script commands can replace the current picture
        // without executing the next guest call.
        const if !WEB_GUEST {
            if graphics.pending_frame != 0 && (sc.paused || sc.rewind_frames >= 0 || recent || sc.has_load ||
               sc.has_save || sc.has_report || sc.quit_hit) && !gpu_collect(graphics) { return 1; }
        }
        // Both scripted and interactive stepping consume recorded input
        // while it exists. Only resuming live play abandons the suffix.
        if debug.cursor >= 0 && debug.seek < 0 && sc.rewind_frames < 0 && !recent {
            if sc.advancing || (debug.replaying && !sc.paused) {
                past = true;
                fidx = debug.cursor;
                const if WEB_GUEST {
                    if !web_watching && debug.replaying && !sc.paused {
                        let at = history.frames[fidx].input_start;
                        if !replay_ready(clock,history.inputs_pool[at]) { continue; }
                    }
                }
            } else if !web_watching && (!sc.paused || sc.has_load || map_due) {
                restored_next = history.frames[debug.cursor].restored;
                sem_branch(observations,debug.base+debug.cursor);
                rec_truncate(history,debug.cursor);
                var count = tl.moments.len;
                while count > 1 && tl.moments[count-1].frame_idx > debug.cursor { count -= 1; }
                timeline_truncate(tl,count);
                debug.cursor = -1;
                if file_playback {
                    file_playback = false;
                    debug.live_local = !streaming;
                    if !opts.browser { kernel_devices(kh,active.bytes); }
                }
            }
        }
        if debugging && !past && debug.seek < 0 && (!sc.paused || sc.advancing) {
            events.append(debug.queued);
            debug.queued.clear();
        }
        var cap_strip: i64 = 0;
        if sc.paused { clock = GameClock {}; }

        if !watching && !past {
            if networking && (recent || sc.rewind_frames >= 0 || sc.has_load || sc.paused) {
                write_stderr("net: time travel and local loads are unavailable in net sessions\n"); return 2;
            }
            if sc.rewind_frames >= 0 {
                set_paused(sc,true);
                let earliest = debug.base+tl.moments[0].frame_idx;
                let wanted = debug.base+remote_cursor(debug,history)-sc.rewind_frames;
                if earliest > 0 && wanted < earliest {
                    write_stderr(str("time travel: the history starts at frame ",earliest,"\n"));
                    sc.rewind_frames = -1;
                    set_paused(sc,true);
                }
            }
            if recovering || ((recent || sc.rewind_frames >= 0 || debug.seek >= 0) && history.frames.len > 0) {
                // At the live head, pending asset notifications belong to
                // this tick. Starting another replay replaces its input.
                if recent && debug.cursor < 0 && (settle || frames_run > 0) {
                    opening_assets = false;
                    startup_loading = false;
                }
                var target = if recent { history_before(history,history.frames.len,seconds) }
                             else if debug.seek >= 0 { debug.seek }
                             else { remote_cursor(debug,history)-sc.rewind_frames };
                if target < 0 { target = 0; }
                // A rewind redraws the last frame before the target. An
                // interrupted guest still has the accepted picture there.
                var m_idx: i64 = 0;
                for mi in tl.moments.len {
                    let at = tl.moments[mi].frame_idx;
                    if at < target || ((recovering || recent) && at == target) { m_idx = mi; }
                }
                let mom = tl.moments[m_idx];
                // Recent replay starts at the last checkpoint covering the
                // requested duration. The first recorded input runs this tick.
                if recent { target = mom.frame_idx; }
                if debug.recording && target < debug.record_first && !remote_finish_record(debug,history) {
                    write_stderr("could not finish input recording before rewind\n"); return 1;
                }
                if !read_edits(edits,tl.histories[mom.edits.start..mom.edits.start+mom.edits.len]) ||
                   !restore_game(active.adapter,active.sess,active.code,active.vm,tl.states_pool[mom.state_start..mom.state_start+mom.state_len]) {
                    write_stderr("error: could not restore rewind checkpoint\n");
                    return 1;
                }
                services_forget(svcs);
                // Time travel uses a quiet host. It drops pending answers
                // without replaying the player's preferences.
                svcs.replay_preferences = false;
                kernel_fence(kh);
                let exact = recovering && mom.frame_idx == target;
                if exact {
                    // In particular, do not replay a stalled first tick as
                    // a zero-time validation of the initial checkpoint.
                    active.scene.started = false;
                    mesh_cut(gpu_scene);
                } else {
                    retained_clear(active.scene);
                    if opts.gpu {
                        mesh_forget(gpu_scene);
                        gpu_scene.elapsed = mom.elapsed;
                        gpu_scene.post.effects.frame = mom.display_frame;
                    }
                    last_lay = empty_layout();
                    pictured = false;
                    last_pkt.clear();
                }
                if mom.frame_idx < history.frames.len { history.frames[mom.frame_idx].restored = true; }
                else { restored_next = true; }
                if mom.frame_idx == target && !exact {
                    let state = tl.states_pool[mom.state_start..mom.state_start+mom.state_len];
                    if !validate_checkpoint(active,state,replacement.width,replacement.height,last_pkt) {
                        write_stderr("error: could not validate rewind checkpoint\n"); return 1;
                    }
                    last_lay = validate_scene(active.scene,last_pkt,active.sess.schema,active.cat,err);
                    if !last_lay.valid { return 1; }
                    active.scene.started = false;
                    if opts.gpu { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
                }
                if mom.build != tl.build {
                    // Input after this restore will run on the new program.
                    // Its state can no longer be inferred from later moments.
                    timeline_truncate(tl,m_idx);
                    if !keep_moment(active,tl,edits,mom.frame_idx,gpu_scene) { return 1; }
                }
                trace.position = debug.base+mom.frame_idx;
                for idx in mom.frame_idx..target {
                    if idx%MOMENT_INTERVAL == 0 && tl.moments[tl.moments.len-1].frame_idx < idx &&
                       !keep_moment(active,tl,edits,idx,gpu_scene) { return 1; }
                    // Replay display history in lockstep with the restored guest.
                    // Defer the last frame so a shot of it cannot advance twice.
                    if pending_history && last_lay.valid {
                        if !draw_history<Display>(fb,last_pkt,last_lay,asset_store,active,assets_dir,graphics,gpu_scene,events) { return 1; }
                    }
                    pending_history = false;
                    let rf = history.frames[idx];
                    if idx > mom.frame_idx && !replay_prepare(active,rf,replacement.width,replacement.height) {
                        write_stderr("error: failed to restore recorded checkpoint\n");
                        return 1;
                    }
                    if rf.restored { active.scene.started = false; mesh_cut(gpu_scene); }
                    let inp = history.inputs_pool[rf.input_start..rf.input_start + rf.input_len];
                    if !session_request(active.sess, active.code, active.vm, OP_FRAME, inp, render_pkt) {
                        write_stderr("error: rewind frame failed\n");
                        return 1;
                    }
                    var rverr: u8[>..] = [];
                    let rlay = validate_scene(active.scene,render_pkt, active.sess.schema, active.cat, rverr);
                    if rlay.valid {
                        session_accept(active.sess);
                        if opts.gpu {
                            mesh_updates(gpu_scene,render_pkt,rlay,inp[0]);
                            pending_history = need_render && advance_picture(gpu_scene,render_pkt);
                        }
                        let previous: f32[>..]& = last_pkt;
                        last_pkt .= render_pkt;
                        render_pkt .= previous;
                        last_lay = rlay;
                    }
                    if recovering {
                        trace.position += 1;
                    } else if !trace_tick(trace,opts.trace_file,inp,last_pkt,rlay,active.scene) { return 1; }
                    replacement.changed = false;
                    if (rlay.valid && !follow_edits<Display>(active,spare,edits,rlay,replacement)) ||
                       !replay_loads<Display>(active,spare,edits,replacement,history,idx) {
                        write_stderr("error: could not apply load during rewind\n");
                        return 1;
                    }
                    if replacement.changed {
                        last_pkt.clear();
                        last_pkt.append(replacement.packet);
                        last_lay = replacement.layout;
                        if opts.gpu { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
                    }
                    if rlay.valid {
                        let _ = sem_record(observations,debug.base+idx+1,last_pkt,last_lay,rf.restored || replacement.changed,false);
                    }
                }
                // Rewind resumes the simulation clock at the restored
                // position, including when the next tick is a single step.
                reset_time = false;
                debug.cursor = if target < history.frames.len { target } else { -1 };
                if debug.seek >= 0 {
                    remote_log(debug,str("at frame ",debug.base+target," (",history.frames.len-target," recorded frames ahead)"),false);
                }
                if recent {
                    clock = GameClock {};
                    debug.replaying = debug.cursor >= 0;
                    set_paused(sc,false);
                    if debug.replaying {
                        past = true;
                        fidx = debug.cursor;
                    }
                } else if !recovering { set_paused(sc,true); }
            }

        }
        if (sc.has_save && sc.paused && !sc.advancing) || sc.has_report {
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
                if metrics.system.len == 0 && !env("PEN_REPORT_SYSTEM",metrics.system) { metrics.system.append("linux"); }
                if !write_report(path,target_dir,opts.checkout,metrics,debug.log,active.bytes,
                                 history,tl,bytes,debug.base,remote_cursor(debug,history),
                                 rejected_frames,hash_published_frame(last_pkt,last_lay,active.scene),opts.headless,opts.gpu) {
                    write_stderr("error: could not write bug report\n"); return 1;
                }
                let notice = str("bug report written to ",path);
                write_stderr(str(notice,"\n"));
                remote_log(debug,notice,false);
            } else if !write_file(sc.save_path, bytes) { write_stderr("error: save write failed\n"); return 1; }
        }

        // Save a checkpoint just before its input, once any travel
        // has been handled. Taking it on the preceding tick can evict
        // a rewind target while the user is still on the boundary.
        let checkpoint = if past {
            !web_watching && (tl.build > 0 || (file_playback && keep_inputs))
        } else {
            keep_inputs && !networking && !watching && (!streaming || has_script) &&
                (!sc.paused || sc.advancing) && last_lay.valid
        };
        let at = if past { fidx } else { history.frames.len };
        if checkpoint && at%MOMENT_INTERVAL == 0 && tl.moments.len > 0 &&
           tl.moments[tl.moments.len-1].frame_idx < at {
            if streaming && !has_script { timeline_truncate(tl,0); }
            if !keep_moment(active,tl,edits,at,gpu_scene) { return 1; }
            if !streaming && !driven { remote_trim(debug,tl,history); }
        }
        if watching || past {
            // A recorded input replaces the pending local input, including
            // preferences queued by a load on the preceding frame.
            svcs.replay_preferences = false;
            let rf = history.frames[fidx];
            if !recent && (fidx > 0 || ((watching || web_watching) && watch.played)) &&
               !replay_prepare(active,rf,replacement.width,replacement.height) {
                write_stderr("error: failed to restore recording checkpoint\n");
                return 1;
            }
            if watching || web_watching { watch.played = true; }
            if rf.restored { active.scene.started = false; mesh_cut(gpu_scene); }
            input_pkt.clear();
            for i in rf.input_len {
                input_pkt.push(history.inputs_pool[rf.input_start + i]);
            }
        } else {
            // A map edited outside the game is a load like any other: undo,
            // recordings and rewind all include it.
            let load_paused = sc.has_load && sc.paused && !sc.advancing;
            if load_paused || map_due {
                var state: f32[>..] = [];
                let scene = map_due;
                map_due = false;
                if scene { state.append(map_lanes); }
                let loaded = (scene || read_saved(sc.load_path,active.sess.schema,state)) &&
                    apply_load<Display>(active,spare,edits,replacement,scene,state);
                const if !WEB_GUEST {
                    if scene {
                        if loaded {
                            log_line(debug,5.0,"loaded the edited main.scene.json",false);
                            if !write_scene(scene_path,active.sess.schema,state) { log_line(debug,5.0,"could not write main.scene",true); }
                        } else {
                            map.error.clear();
                            format(map.error,"the game refused the scene: ",spare.sess.err);
                            scene_text_refuse(map);
                            log_line(debug,5.0,map.refused,true);
                        }
                    }
                }
                if loaded {
                    if keep_inputs {
                        var snapshot: f32[>..] = [];
                        if !session_state_lanes(active,OP_SNAPSHOT,snapshot) { return 1; }
                        let at = history.frames.len;
                        if at == 0 {
                            history.start_state.clear();
                            history.start_state.append(snapshot);
                            history.scene_header.clear();
                            write_edits(edits,history.scene_header);
                        } else { rec_push_load(history,state,if scene { 1 } else { 0 }); }
                        if tl.moments[tl.moments.len-1].frame_idx == at { timeline_truncate(tl,tl.moments.len-1); }
                        timeline_push_moment(tl,edits,at,snapshot,gpu_scene.post.effects.frame,gpu_scene.elapsed);
                    }
                    last_pkt.clear();
                    last_pkt.append(replacement.packet);
                    last_lay = replacement.layout;
                    if opts.gpu { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
                    pictured = false;
                    services_forget(svcs);
                    mesh_cut(gpu_scene);
                    kernel_fence(kh);
                    reset_time = true;
                }
            }

            if !sc.paused || sc.advancing {
                // The platform queues startup preferences and completed asset
                // loads before script input. Only loading overlays request Ready.
                var queued: EventRecord[>..] = [];
                if opts.browser { let _ = Page(svcs,PAGE_POLL,0,0 as u32,empty_f32); }
                if svcs.workshop_pending > 0 && !workshop_poll(svcs) {
                    write_stderr("error: invalid Workshop response from display device\n");
                    return 1;
                }
                services_take_preferences(svcs,queued);
                queued.append(events[..live_count]);
                if reloaded || refreshed || (opening_assets && (settle || frames_run > 0)) {
                    opening_assets = false;
                    let loaded = active.cat.meshes.len + active.cat.materials.len + asset_store.dependencies.len;
                    for _ in loaded { queued.push(ev_make(EV_ASSET_CHANGED, 0.0, 0.0, 0.0, 0.0)); }
                }
                if startup_loading && !opening_assets {
                    queued.push(ev_make(EV_RENDERER_READY, 0.0, 0.0, 0.0, 0.0));
                    startup_loading = false;
                }
                services_take_answers(svcs,queued);
                if queued.len > 0 {
                    queued.append(events[live_count..]);
                    events.clear();
                    events.append(queued);
                }
                actions_map_events(svcs, events);
                let dt = if realtime { live_seconds(clock,reset_time || reloaded,sc.paused) }
                    else if first_live || reset_time || reloaded { 0.0 } else { 1.0 / opts.fps };
                first_live = false;
                if !encode_input_frame(dt, replacement.width, replacement.height, events, empty_f32, input_pkt) {
                    write_stderr("error: invalid input or too many events\n");
                    return 1;
                }
                mods_frame(pm,mod_mod,mod_vm,input_pkt);
                if networking {
                    if !net_local(net,input_pkt) || !net_ready(net,link,tl,active.sess.published) { return 1; }
                    if net.wrong >= 0 {
                        if !net_correct<Display>(net,active,spare,tl,history,edits,replacement,last_pkt,last_lay) {
                            write_stderr("net: could not correct the predicted input\n"); return 1;
                        }
                        mesh_forget(gpu_scene);
                        pictured = false;
                    }
                    if net.next >= net_confirmed(net) {
                        net.predicted += 1;
                        if !net_checkpoint(active,tl,history,edits) { return 1; }
                    }
                    if !net_merge(net,net.next,input_pkt) { return 1; }
                } else { cap_strip = kernel_splice_live_events(kh, input_pkt); }
            }
        }

        if paced && (!sc.paused || sc.advancing) && (!realtime || watching || past) {
            let before = if timing.start != 0 { clock_ns() } else { 0 };
            pace_input(clock,input_pkt[0]);
            if before != 0 { timing.pacing = clock_ns()-before; }
        }
        metrics.started = if local_timings || (measure_frames && (!sc.paused || sc.advancing) && !past) { clock_ns() } else { 0 };
        var picture_due = false;
        var thumbnail: i64 = -1;
        var lay = empty_layout();
        var verr: u8[>..] = [];
        var rejected_now = false;
        var submitted = false;
        let more = turn+1 < max_frames && !(has_script && opts.frames < 0 && script_done(sc));
        if !sc.paused || sc.advancing {
            if profile.active || debug.measuring {
                timing.sent = clock_ns();
                if timing.start == 0 { timing.start = timing.sent; }
                timing.received = timing.sent;
                timing.queued_ns = active.sess.queued_ns;
            }
            if !session_request_at(active.sess,active.code,active.vm,OP_FRAME,input_pkt,render_pkt,timing.received) {
                if !developing || !active.sess.timed_out || tl.moments.len == 0 {
                    write_stderr("error: frame "); write_stderr(active.sess.err); write_stderr("\n");
                    return 1;
                }
                dev.restore = true;
                verr.append(active.sess.err);
            }
            if timing.sent != 0 { timing.decoded = clock_ns(); }
            if deferred {
                load_assets(assets_dir,active.cat,asset_store);
                deferred = false;
            }
            if !dev.restore { lay = validate_scene(active.scene,render_pkt,active.sess.schema,active.cat,verr); }
            if timing.sent != 0 && lay.valid { timing.checked = clock_ns(); }
            else if debugging {
                // A later query must not return timings from a previous tick.
                for i in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_TOTAL+1 { debug.numbers[i] = -1.0; }
            }
            const if !WEB_GUEST {
                // Keep the new packet private until the previous picture has
                // succeeded. A submission failure belongs to its own frame.
                if graphics.pending_frame != 0 {
                    // Prepare a continuous offscreen picture while the device
                    // finishes the previous one. Its reply must arrive before
                    // the first upload, session acceptance or service calls.
                    if offscreen_overlap && graphics.timing.budget <= 0.0 && !sc.has_shot && !film.on &&
                       !audit.wanted && audit.file.len == 0 &&
                       overlap_safe(sc,kh,past,replacement.changed,render_pkt,lay) {
                        if timing.checked != 0 { timing.draw = clock_ns(); }
                        mesh_updates(gpu_scene,render_pkt,lay,input_pkt[0]);
                        graphics.timing.skip_pixels = true;
                        graphics.timing.submission = profile.log && timing.checked != 0;
                        if more { graphics.queue_frame = frames_run+1; }
                        let idle = sc.release_tag == 0 && (sc.pos >= sc.steps.len || sc.steps[sc.pos].kind == STEP_WAIT);
                        let next_checkpoint = keep_inputs && (history.frames.len+1)%MOMENT_INTERVAL == 0;
                        let profiling_end = profile.wanted >= 0 && frames_run+1 >= profile.warmup+profile.wanted;
                        if more && idle && !next_checkpoint && !sc.has_report && !paced && !profiling_end && profile.trace.len == 0 &&
                           active.sess.aot_slot > 0 && !active.sess.systems.active && pm.entries.len == 0 &&
                           !kh.enabled && lay.services_count == 0 && svcs.workshop_pending == 0 && !svcs.replay_preferences &&
                           !startup_loading && !opening_assets && render_pkt[HDR_LOADING] == 0.0 {
                            if !fixed_picture(active,graphics,gpu_scene,asset_store,assets_dir,render_pkt,lay,fb.rgba,
                                              replacement.width,replacement.height,1.0/opts.fps,timing.sent != 0) { return 1; }
                        } else if !render_picture<Display>(fb,render_pkt,lay,asset_store,active.scene,svcs,assets_dir,
                                                            graphics,gpu_scene,replacement,events,active.cat) { return 1; }
                        graphics.timing.skip_pixels = false;
                        graphics.timing.submission = false;
                        fb.rgba.clear();
                        pending_history = false;
                        submitted = true;
                        if timing.draw != 0 { timing.end = clock_ns(); }
                    } else {
                        if !gpu_collect(graphics) { return 1; }
                        if timing.checked != 0 { timing.gpu_wait = clock_ns()-timing.checked; }
                    }
                }
            }
            if lay.valid {
                session_accept(active.sess);
                if dev.rejected {
                    dev.rejected = false;
                    sc.resume_after_reload = false;
                    const if WEB_GUEST { page_rejection(""); }
                }
                if opts.gpu && !submitted {
                    mesh_updates(gpu_scene,render_pkt,lay,input_pkt[0]);
                    pending_history = need_render && advance_picture(gpu_scene,render_pkt);
                }
                if !watching && !past {
                    services_answer_frame<Page>(svcs, render_pkt, lay, active.cat);
                    let start = lay.preferences_start;
                    let values = render_pkt[start..start+lay.preferences_lanes];
                    if !keep_settings(svcs, data_dir, values) { return 1; }
                    const if !WEB_GUEST {
                        let base = svcs.ray_base;
                        if base >= 0 && values.len > base+1 {
                            svcs.ray_values = [values[base],values[base+1]];
                            ray_options(graphics,values[base] == 1.0,svcs.ray_count == 2 && values[base+1] == 1.0);
                        }
                    }
                    if !networking { kernel_submit(kh, active.code, active.bytes, k_code, k_vm, render_pkt, lay); }
                }
                services_rendered(svcs, render_pkt, lay, active.cat, input_pkt[0]);
                graphics.timing.enabled = opts.gpu && !opts.browser &&
                    (graphics.timing.detail || graphics.timing.log || opts.frame_budget > 0.0 || debug.measuring);
                if atlas.taking && atlas.info.levels > 0 {
                    let pos = debug.base+remote_cursor(debug,history)+1;
                    if pos%MOMENT_INTERVAL == 0 { thumbnail = pos; }
                }
                picture_due = overlap_pictures || profile.active || making_movie || graphics.timing.enabled || (debugging && opts.gpu && !opts.browser) || thumbnail >= 0;
                let covered = render_pkt[HDR_LOADING] != 0.0;
                startup_loading = startup_loading || (covered && !loading);
                loading = covered;
                // Keep the published packet intact until another frame is
                // accepted. Hash it on demand for playback diagnostics.
                let previous: f32[>..]& = last_pkt;
                last_pkt .= render_pkt;
                render_pkt .= previous;
                last_lay = lay;
                pictured = submitted;
            } else {
                // The guest already ran. Keep its live mutation but publish
                // neither its candidate nor the input as a timeline frame.
                kernel_fence(kh);
                if !developing {
                    write_stderr(str("error: rejected frame: ",verr,"\n"));
                    return 1;
                }
                rejected_frames += 1;
                dev.rejected = true;
                sc.resume_after_reload = !sc.paused;
                rejected_now = true;
                sc.paused = true;
                sc.advancing = false;
                debug.step = 0;
                debug.replaying = false;
                debug.queued.clear();
                debug.queued.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
                reset_time = true;
                metrics.started = 0;
                let message = str("dev: frame ",debug.base+remote_cursor(debug,history)+1,
                                  " rejected: ",verr,"\ngame paused; fix the source to reload, or use Play to retry");
                write_stderr(str(message,"\n"));
                log_line(debug,0.0,message,true);
                const if !WEB_GUEST { live_stop(live,sc,message); }
                const if WEB_GUEST { page_rejection(message); }
            }
        }
        if !sc.paused || sc.advancing {
            // Law #6: strip live-only unrecorded CAP events before timeline/recording!
            if cap_strip > 0 {
                strip_trailing_input_events(input_pkt, cap_strip);
            }
            const if WEB_GUEST { page_ran(hooks,input_pkt); }
            if !trace_tick(trace,opts.trace_file,input_pkt,last_pkt,lay,active.scene) { return 1; }
            if debugging {
                if lay.valid {
                    remote_frame(debug,debug.base+remote_cursor(debug,history),input_pkt,last_pkt,lay,
                                 active.scene,packet_trace);
                } else { remote_log(debug,verr,true); }
            }
            if networking {
                net.hashes[net.next%NET_HISTORY] = hash_published_frame(last_pkt,last_lay,active.scene);
                net.next += 1;
                if !net_settle(net) { return 1; }
                if net.next%128 == 0 { net_forget(net); }
            }
            frames_run += 1;
            const if WEB_GUEST { if !web_watching { saves.game.dirty = true; } }
            exit_requested = lay.valid && lay.exit_requested;
            if debug.save_exports.len > 0 { remote_exports(debug,active); }
            if debug.save_imports.len > 0 && (past || watching) {
                remote_log(debug,"import requires a local, live game",true);
                debug.save_imports.clear();
            }
            replacement.changed = false;
            if lay.valid && !follow_edits<Display>(active,spare,edits,lay,replacement) {
                write_stderr("error: could not follow scene edit\n"); return 1;
            }
            if watching || past {
                if !replay_loads<Display>(active,spare,edits,replacement,history,fidx) {
                    write_stderr("error: could not apply recorded load\n"); return 1;
                }
            } else {
                rec_push_frame(history,input_pkt);
                if restored_next {
                    history.frames[history.frames.len-1].restored = true;
                    restored_next = false;
                }
                if !networking && lay.valid && (lay.scene_save_requested || lay.scene_load_requested || lay.save_requested || lay.load_requested) &&
                   !player_requests<Display>(active,spare,edits,replacement,history,lay,quicksave,edited,scene_path,kept_scene) { return 1; }
                const if !WEB_GUEST {
                    if map.on && lay.valid && lay.scene_save_requested {
                        var why: u8[>..] = [];
                        if keep_scene(active,map,scene_path,why) { log_line(debug,5.0,str("saved the scene to ",map.path),false); }
                        else { log_line(debug,5.0,why,true); }
                    }
                }
                if sc.has_save {
                    var snapshot: f32[>..] = [];
                    if !session_state_lanes(active,OP_SNAPSHOT,snapshot) { return 1; }
                    var bytes: u8[>..] = [];
                    encode_save_file(active.sess.schema,snapshot,bytes);
                    if !write_file(sc.save_path,bytes) { write_stderr("error: save write failed\n"); return 1; }
                }
                if debug.save_imports.len > 0 {
                    for path in split(debug.save_imports,0) {
                        if path.len == 0 { continue; }
                        if load_player_file<Display>(active,spare,edits,replacement,history,path,false) {
                            remote_log(debug,str("loaded ",path),false);
                        } else { remote_log(debug,str("could not load ",path),true); }
                    }
                    debug.save_imports.clear();
                }
                const if WEB_GUEST {
                    if pending_save {
                        pending_save = false;
                        if load_on_page<Display>(active,spare,edits,replacement,false,imported,imported_name) {
                            rec_push_load(history,imported,0);
                            remote_log(debug,str("loaded ",imported_name),false);
                            if !write_page_save("pen.quicksave",active.sess.schema,imported) {
                                write_stderr("could not keep imported save\n");
                            }
                        } else { write_stderr("imported save refused\n"); }
                        imported.clear();
                    }
                }
                if sc.has_load {
                    let _ = load_player_file<Display>(active,spare,edits,replacement,history,sc.load_path,false);
                }
            }
            reset_time = replacement.changed;
            if replacement.changed {
                services_forget(svcs);
                mesh_cut(gpu_scene);
                kernel_fence(kh);
                last_pkt.clear();
                last_pkt.append(replacement.packet);
                last_lay = replacement.layout;
                pictured = false;
                if opts.gpu { mesh_updates(gpu_scene,last_pkt,last_lay,0.0); }
            }
            // Save and scene replacements publish a validation picture.
            // Observe that final state without firing transition watches.
            if observations.tag > 0 && lay.valid {
                let frame = if past || watching { fidx } else { history.frames.len-1 };
                let restored = replacement.changed || history.frames[frame].restored;
                if sem_record(observations,debug.base+frame+1,last_pkt,last_lay,restored,true) {
                    set_paused(sc,true);
                    debug.replaying = false;
                    debug.step = 0;
                    remote_log(debug,str("semantic watch: paused at position ",observations.paused_at),false);
                }
            }
            if networking {
                if lay.valid && net.next%NET_INTERVAL == 0 && !net_checkpoint(active,tl,history,edits) { return 1; }
            } else if past {
                if web_watching {
                    watch.cursor += 1;
                    debug.cursor = watch.cursor;
                    if tl.build > 0 && watch.cursor%MOMENT_INTERVAL == 0 &&
                       tl.moments[tl.moments.len-1].frame_idx < watch.cursor &&
                       !keep_moment(active,tl,edits,watch.cursor,gpu_scene) { return 1; }
                } else {
                    debug.cursor += 1;
                    if debug.cursor == history.frames.len {
                        debug.cursor = -1;
                        if file_playback {
                            if limit <= 0 {
                                if opts.headless { exit_requested = true; }
                                else {
                                    // Present this final tick and wait for an explicit resume.
                                    set_paused(sc,true);
                                    sc.advancing = true;
                                }
                            }
                            file_playback = false;
                            debug.live_local = !streaming;
                            if from_file && (limit > 0 || !opts.headless) { kernel_devices(kh,active.bytes); }
                        }
                        const if WEB_GUEST {
                            if debug.replaying {
                                page_note(str("the replay ended at frame ",debug.base+history.frames.len,
                                          if sc.paused { ", paused" } else { ", playing live" }));
                            }
                        }
                        debug.replaying = false;
                        clock = GameClock {};
                    }
                }
            } else if !watching && !keep_inputs {
                // A headless run without a history consumer can
                // release each input immediately.
                rec_truncate(history,0);
            } else if streaming && (watching || !has_script) && lay.valid {
                // New viewers need the latest completed checkpoint.
                let at = if watching { frames_run } else { history.frames.len };
                if at%MOMENT_INTERVAL == 0 {
                    timeline_truncate(tl,0);
                    if !keep_moment(active,tl,edits,at,gpu_scene) { return 1; }
                }
            }
        }

        let sought = debug.seek >= 0;
        if sought {
            debug.seek = -1;
            if debug.cursor < 0 { debug.replaying = false; }
        }
        let final_end = if networking { net.settled-net.base } else if watching { frames_run } else { remote_cursor(debug,history) };
        const if WEB_GUEST {
            if sought || reloaded { saves.game.dirty = true; }
            browser_transport(debug.base+final_end,sc.paused,debug.replaying);
        }
        if streaming && !broadcast_advance(stream,history,tl,final_end,false) {
            write_stderr("error: failed to stream frame\n"); return 1;
        }
        // With no scripted rewind or recording, the latest checkpoint
        // and its suffix are sufficient for all future viewers.
        if networking {
            let removed = net_prune(net,tl,history,recording_active);
            if streaming { stream.sent -= removed; stream.base += removed; }
        } else if streaming && !watching && !recording_active && !has_script &&
           tl.moments.len > 0 && tl.moments[0].frame_idx == history.frames.len {
            stream.base += stream.sent;
            stream.sent = 0;
            tl.moments[0].frame_idx = 0;
            rec_truncate(history,0);
        }
        var filming = false;
        const if !WEB_GUEST { filming = film_due(film,frames_run,(!sc.paused || sc.advancing) && lay.valid); }
        let shooting = sc.has_shot || filming || live.wanted.len > 0;
        let presenting = !opts.headless && (active.sess.published || dev.rejected) &&
            (running || sought || reloaded || refreshed || !sc.paused || sc.advancing || rejected_now);
        let tool_shot = debug.shots.len > 0;
        let overlay = (running || gpu_scene.inspector.enabled) && (presenting || sc.overlay_shot || tool_shot);
        let inspect = overlay && gpu_scene.inspector.enabled;
        let audit_due = audit.wanted || (audit.file.len > 0 && last_lay.valid &&
            (!audit.captured || audit.previous[..] != last_pkt[last_lay.ui_start..last_lay.services_start]));
        if !submitted && last_lay.valid && (presenting || shooting || audit_due || picture_due || tool_shot) {
            if timing.checked != 0 {
                timing.draw = clock_ns();
                const if WEB_GUEST { if opts.gpu { begin_web_timing(); } }
            }
            // Keep the accepted packet on the player, and the pixels on
            // the device when no following operation needs to read them.
            let need_cpu_pixels = making_movie || thumbnail >= 0 ||
                shooting || tool_shot || audit_due || (!retain_target && (opts.shot_file.len > 0 || opts.overlay_file.len > 0)) ||
                svcs.simulate >= 0 || svcs.pref_color_filter != 0;
            graphics.local_picture = (desktop || opts.browser) && opts.gpu && presenting &&
                (!pictured || overlay) && !need_cpu_pixels;
            // Consume exactly one poll per tick. The copied events let the
            // next tick start while SDL presents or the GPU completes. A
            // close still lets this tick finish before leaving the loop.
            let overlap = opts.overlap && more && !exit_requested &&
                overlap_safe(sc,kh,past,replacement.changed,last_pkt,last_lay);
            let choice = svcs.display_choice;
            let resizing = choice.width != 0 && (choice.width as i64 != replacement.width ||
                                                 choice.height as i64 != replacement.height);
            if overlap && live_window && presenting && !resizing {
                prefetched = true;
                events.clear();
                closed = !Display(WINDOW_POLL,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                                  graphics,gpu_scene,asset_store,active.scene);
            }
            graphics.timing.skip_pixels = retain_target && opts.headless && picture_due &&
                (overlap_pictures || graphics.timing.enabled || profile.active) && !making_movie &&
                !shooting && !tool_shot && !audit_due && thumbnail < 0;
            // The overlay submission presents the final texture. Preserve the
            // clean target on the GPU so pausing need not re-run the game.
            if opts.browser && overlay && graphics.local_picture { graphics.timing.skip_pixels = true; }
            graphics.timing.submission = !opts.browser && (profile.log || (graphics.timing.detail && !overlap_pictures)) && timing.checked != 0;
            if overlap && offscreen_overlap && graphics.native_overlap &&
               graphics.timing.skip_pixels && !pictured && !inspect {
                graphics.queue_frame = frames_run;
            }
            // Captures, history and audits consume the clean frame. Only
            // render both targets when both are needed. Neither pass calls
            // the guest again, including while inspecting a paused frame.
            if graphics.local_picture { fb.rgba.clear(); }
            // A paused script may request pixels of an earlier submission.
            if retain_target && pictured && fb.rgba.len == 0 && !graphics.local_picture &&
               !graphics.timing.skip_pixels && !read_picture(graphics,fb,svcs) { return 1; }
            let clean = !inspect || opts.headless || making_movie || thumbnail >= 0 || audit_due ||
                        filming || live.wanted.len > 0 || (sc.has_shot && !sc.overlay_shot) || opts.shot_file.len > 0;
            let need_clean = !pictured || (!graphics.local_picture && fb.rgba.len == 0);
            if clean && need_clean && !render_picture<Display>(fb,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                                              graphics,gpu_scene,replacement,events,active.cat) { return 1; }
            if inspect {
                gpu_scene.inspector.showing = true;
                if !render_picture<Display>(composite,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                            graphics,gpu_scene,replacement,events,active.cat) { return 1; }
                gpu_scene.inspector.showing = false;
            }
            if first_picture && !pictured {
                startup_mark(opts.startup,"first complete frame");
                first_picture = false;
            }
            if opts.headless && graphics.timing.skip_pixels { fb.rgba.clear(); }
            graphics.timing.submission = false;
            graphics.timing.skip_pixels = false;
            pictured = !inspect;
            if inspect { pending_history = false; }
            if debugging && opts.gpu {
                let d = graphics.stats;
                debug.numbers[DEVTOOLS_FRAME_DRAW_CALLS] = d.calls as f32;
                debug.numbers[DEVTOOLS_FRAME_INSTANCED_DRAW_CALLS] = d.instanced as f32;
                debug.numbers[DEVTOOLS_FRAME_INSTANCES] = d.instances as f32;
                debug.numbers[DEVTOOLS_FRAME_CULLED] = d.culled as f32;
                debug.numbers[DEVTOOLS_FRAME_SHADOW_CULLED] = d.shadow_culled as f32;
                debug.numbers[DEVTOOLS_FRAME_TRIANGLES] = d.triangles as f32;
            }
            if debugging && graphics.timing.enabled {
                debug.numbers[DEVTOOLS_FRAME_RENDER_SCALE] = graphics.timing.scale;
                for i in 6 { debug.numbers[DEVTOOLS_FRAME_GPU_SHADOW+i] = graphics.timing.ms[i]; }
                debug.numbers[DEVTOOLS_FRAME_GPU_SCENE] = gpu_scene_ms(graphics.timing);
            }
            if picture_due && making_movie && !Display(WINDOW_MOVIE,events,fb.rgba,active.cat,last_pkt,last_lay,assets_dir,
                                     graphics,gpu_scene,asset_store,active.scene) {
                write_stderr("error: could not record frame\n"); return 1;
            }
            if audit_due {
                audit_read(audit,last_pkt[last_lay.ui_start..last_lay.services_start],fb.rgba,fb.width,fb.height,turn);
                audit.wanted = false;
            }
            if thumbnail >= 0 { atlas_capture(atlas,thumbnail,fb); }
            if overlay && !draw_tools<Display>(composite,fb,tools,graphics,atlas,assets_dir,asset_store,svcs,opts,active,gpu_scene,running,inspect) { return 1; }
            if tool_shot {
                if overlay { remote_shots(debug,composite); }
                else { remote_shots(debug,fb); }
            }
            if presenting {
                var image: Framebuffer& = fb;
                if overlay { image .= composite; }
                let kind = if sc.paused && !sc.advancing { WINDOW_PAUSED } else { WINDOW_SHOW };
                const if WEB_GUEST {
                    page_access(access,svcs,last_pkt,last_lay,tools.packet,tools.layout,overlay,tools.over);
                } else {
                    if !driven && last_lay.valid {
                        let hide = last_pkt[HDR_HIDE_CURSOR] != 0.0 && !(overlay && tools.over);
                        if hide != cursor_hidden {
                            cursor_hidden = hide;
                            send_word(WINDOW_CURSOR);
                            send_word(if hide { 0 } else { 1 });
                        }
                    }
                }
                if timing.draw != 0 { timing.show = clock_ns(); }
                if !Display(kind,events,image.rgba,active.cat,last_pkt,last_lay,assets_dir,
                            graphics,gpu_scene,asset_store,active.scene) { break; }
                const if WEB_GUEST {
                    if hooks.enabled {
                        page_drawn(debug.base+final_end,hash_published_frame(last_pkt,last_lay,active.scene),
                                   page_quality(last_pkt));
                    } else { page_drawn(0,0,""); }
                }
            }
            if timing.draw != 0 {
                timing.end = clock_ns();
                const if WEB_GUEST {
                    if opts.gpu {
                        var values: f64[2] = [0.0;2];
                        end_web_timing(values);
                        timing.acquire = values[0];
                        timing.repaint = values[1];
                    }
                }
            }
            graphics.local_picture = false;
        }
        const if !WEB_GUEST {
            let position = debug.base+final_end;
            if filming && !film_picture(film,fb,position) {
                write_stderr(str("error: could not write film ",film.path,"\n"));
                if !live.on { return 1; }
                log_line(debug,5.0,"could not write the film",true);
                if live.active && !film.player && live.error.len == 0 { format(live.error,"could not write the film ",film.path); }
                film.on = false;
            }
            if live.wanted.len > 0 && last_lay.valid { live_marks(live,fb,last_pkt,last_lay,position); }
            if sc.has_shot && live.active {
                if last_lay.valid { live_capture(live,sc,if overlay && sc.overlay_shot { composite } else { fb },last_pkt,last_lay,position); }
                else if live.error.len == 0 { live.error.append("the game has not drawn a picture yet"); }
                sc.has_shot = false;
            }
            if live.active && script_done(sc) {
                if film.on && !film.player { finish_film(film,live,opts.fps); }
                live_reply(live,sc.paused,position,replacement.width,replacement.height);
                script_settle(sc);
            }
        }
        if sc.has_shot && last_lay.valid {
            var spath: u8[>..] = [];
            if opts.shots_dir.len > 0 {
                var fname: u8[>..] = [];
                fname.append(sc.shot_name);
                if !ends_with(fname, ".png") { fname.append(".png"); }
                if opts.visual && !visual_file(fname) {
                    write_stderr(str("invalid visual shot name: ",fname,"\n"));
                    return 1;
                }
                path_join(opts.shots_dir, fname, spath);
            } else {
                spath.append(sc.shot_name);
                if !ends_with(spath, ".png") { spath.append(".png"); }
            }
            var item: u8[>..] = [];
            let saved = capture_shot(sc,if overlay && sc.overlay_shot { composite } else { fb },spath,last_pkt,last_lay,
                                     debug.base+final_end,item);
            if saved {
                shots_written += 1;
                if opts.verbose { write_stderr(str("wrote shot ", spath,"\n")); }
            } else {
                write_stderr(str("error: could not write ",spath,"\n"));
                return 1;
            }
        }

        const if !WEB_GUEST {
            if (interface.window_active || interface.bus_active) && last_lay.valid {
                access_publish(interface,svcs,last_pkt,last_lay,tools.packet,tools.layout,running,replacement.width,replacement.height);
            }
            if interface.file.len > 0 && last_lay.valid {
                tree_dump(interface,svcs,last_pkt,last_lay,tools.packet,tools.layout,running,max(0,(if keep_inputs { debug.base+final_end } else { frames_run })-1));
            }
        }
        if timing.checked != 0 {
            remote_completed(debug,timing,graphics.timing.poll_ns);
            const if !WEB_GUEST {
                if profile.active && sample_frame(profile,frames_run,debug.numbers,last_pkt.len*4,
                                                  (opts.overlap && live_window) || (offscreen_overlap && graphics.native_overlap),
                                                  graphics.stats,graphics.timing,last_lay,graphics.pending_frame != 0) {
                    exit_requested = true;
                }
            }
        }
        if metrics.started > 0 {
            report_frame(metrics,clock_ns()-metrics.started);
            metrics.started = 0;
            if metrics.count == metrics.crash_at { return 1; }
        }
        if exit_requested && !driven {
            break;
        }
        if sc.quit_hit {
            break;
        }
    }

    const if !WEB_GUEST { if !gpu_collect(graphics) { return 1; } }
    if !trace_flush(trace,opts.trace_file) { return 1; }
    const if WEB_GUEST {
        if !web_watching && active.sess.published {
            var state: f32[>..] = [];
            if !session_state_lanes(active,OP_SNAPSHOT,state) ||
               !write_page_save("pen.autosave",active.sess.schema,state) {
                write_stderr("warning: could not autosave before closing\n");
            }
        }
    }
    const if !WEB_GUEST {
        if film.on { finish_film(film,live,opts.fps); }
        live_close(live);
    }
    if running { tools_stop(program,target_dir,!opts.headless); }
    if listening && !remote_stop(debug) { return 1; }
    if networking {
        let until = clock_ns()+10000000000;
        if !net_poll(net,link,false) { return 1; }
        while (net_acked(net) < net.next || net_confirmed(net) < net.next) && clock_ns() < until {
            if !net_poll(net,link,true) { return 1; }
        }
        if net.wrong >= 0 {
            if !net_correct<Display>(net,active,spare,tl,history,edits,replacement,last_pkt,last_lay) {
                write_stderr("net: final correction failed\n"); return 1;
            }
            mesh_forget(gpu_scene);
            pictured = false;
        }
        if net.settled < net.next {
            write_stderr("net: missing final peer input\n"); return 1;
        }
        // Send the final acknowledgment after the last correction.
        net.sent_frame = -1;
        if !net_poll(net,link,false) { return 1; }
        net_leave(net,link);
    }
    if streaming && !broadcast_advance(stream,history,tl,remote_cursor(debug,history),true) {
        write_stderr("error: failed to finish stream\n"); return 1;
    }
    if (opts.shot_file.len > 0 || opts.overlay_file.len > 0) && last_lay.valid {
        graphics.local_picture = false;
        if !pictured {
            if !render_picture<Display>(fb,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                                      graphics,gpu_scene,replacement,events,active.cat) { return 1; }
            if first_picture { startup_mark(opts.startup,"first complete frame"); }
        } else if retain_target && fb.rgba.len == 0 {
            if !read_picture(graphics,fb,svcs) { return 1; }
        }
        if opts.shot_file.len > 0 {
            if !save_fb_png(fb,opts.shot_file) { write_stderr(str("cannot write ",opts.shot_file,"\n")); return 1; }
            shots_written += 1;
        }
        if opts.overlay_file.len > 0 {
            let inspect = gpu_scene.inspector.enabled;
            if inspect {
                gpu_scene.inspector.showing = true;
                if !render_picture<Display>(composite,last_pkt,last_lay,asset_store,active.scene,svcs,assets_dir,
                                            graphics,gpu_scene,replacement,events,active.cat) { return 1; }
                gpu_scene.inspector.showing = false;
            }
            if running && !draw_tools<Display>(composite,fb,tools,graphics,atlas,assets_dir,asset_store,svcs,opts,active,gpu_scene,running,inspect) { return 1; }
            let saved = if running || inspect { save_fb_png(composite,opts.overlay_file) } else { save_fb_png(fb,opts.overlay_file) };
            if !saved { write_stderr(str("cannot write ",opts.overlay_file,"\n")); return 1; }
            shots_written += 1;
        }
    }

    if !remote_finish_record(debug,history) {
        write_stderr("error: could not write input recording\n");
        return 1;
    }

    if !session_stop(active.sess, active.code, active.vm) {
        write_stderr("error: "); write_stderr(active.sess.err); write_stderr("\n");
        return 1;
    }
    if driven || opts.visual { return 0; }
    let elapsed_ms = ((clock_ns() - t_start) as f64) / 1000000.0;

    var hhex: u8[>..] = [];
    append_hex_u64(hhex, hash_published_frame(last_pkt,last_lay,active.scene));
    let summary = str("frames=", frames_run, " schema=", active.sess.schema, " fnv1a=", hhex,
          " sprites=", last_lay.sprites_count, " draws=", last_lay.draws_count,
          " shots=", shots_written, " rejected=", rejected_frames, " ms=", elapsed_ms);
    if opts.headless && (opts.gpu || opts.audio_pipe) && !finish_device() { return 1; }
    if opts.headless { print(summary); } else { session_note(summary); }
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
    var mod_mod = WasmModule {};
    var mod_vm = WasmVm {};
    var pm = Mods {};
    if !mods_load(pm,mod_mod,mod_vm,opts.mod_paths) { return 1; }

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
        mods_frame(pm,mod_mod,mod_vm,input_pkt);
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
    if !playback_paths(dir,path,assets_dir,scene_path,sess.err,opts,false) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    let started = clock_ns();
    if !read_file(path,wasm) { write_stderr(str("error: cannot read ",path,"\n")); return 1; }
    if opts.aot { sess.aot_slot = 1; }
    if !decode_game(sess,game_mod,wasm,offered_worker(1)) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    if sess.aot_slot != 0 {
        // Bench measures compilation separately. Packet capture uses the
        // same cache and post-handshake publication as ordinary sessions.
        sess.aot_cache = opts.packets_dir.len > 0 && !opts.no_wasm_cache;
        if !aot_stage(sess,wasm,game_mod,sess.err) ||
           (!sess.aot_cache && !aot_build(sess,"","0")) {
            write_stderr(str("error: ",sess.err,"\n")); return 1;
        }
    }
    keep_best(best,3,((clock_ns()-started) as f64)/1000000.0);
    if !read_catalog_file(str(assets_dir,"/catalog.json"),cat,sess.err) {
        write_stderr(str("error: ",sess.err,"\n")); return 1;
    }
    for _ in timing.runs {
        if packet_session(opts,sess,game_mod,cat,scene_path,best) != 0 { return 1; }
    }
    if opts.packets_dir.len == 0 && !bench_report(timing,best,wasm,opts.frames,sess.aot_slot != 0) { return 1; }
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
