// The session polls developer clients between turns. Only copied numeric
// packets and explicit snapshots enter a response.
import live;
import std;
import dev_log;
import engine;
import browser_replay;
import browser_hooks;
import os;
import binary;
import packets;
import protocol;
import guest;
import script;
import recording;
import reload;
import edits;
import ink_restore;
import debug_state;
import debug_memory;
import system_trace;
import debug_profile;
import semantic_history;
import semantic_query;
import semantic_pages;
import developer_assets;
import tool_atlas;
import audio_monitor;
import developer_tuning;
import capture_paths;
import assets;
import debug_packets;
import ui_audit;
import retained_scene;
import socket_stream;
import pending_frames;
import math_ext;

struct RemotePeer {
    watch: StateWatch = StateWatch {},
    queried: i64 = 0,
    frame: i64 = -1,
}

root struct RemoteHost {
    observations: Observations&,
    assets: DeveloperAssets&,
    atlas: ToolAtlas&,
    monitor: AudioMonitor&,
    pipe: u8[>..] = [],
    adapter: u8[>..] = [],
    project: u8[>..] = [],
    baking: bool = false,
    tools_interval: f64 = 0.0,
    measuring: bool = false,
    peers: RemotePeer[>..] = [],
    events: u8[>..] = [],
    wire: u8[>..] = [],
    step: i64 = 0,
    seek: i64 = -1,
    cursor: i64 = -1,
    replaying: bool = false,
    recent: f64 = -1.0,
    peak: i64 = 0,
    base: i64 = 0,
    keep: bool = false,
    recording: bool = false,
    live_local: bool = false,
    record_path: u8[>..] = [],
    record_pending: bool = false,
    record_default: bool = false,
    record_first: i64 = 0,
    record_state: f32[>..] = [],
    record_edits: u8[>..] = [],
    shots: u8[>..] = [],
    prune_shots: bool = false,
    save_exports: u8[>..] = [],
    save_imports: u8[>..] = [],
    prune_exports: bool = false,
    capture: bool = false,
    summaries: f32[>..] = [],
    queued: EventRecord[>..] = [],
    numbers: f32[>..] = [],
    log: DevLog&,
    live: LiveControl? = null,
}

fn remote_log(h: RemoteHost&,msg: const u8[:],error: bool) {
    const if WEB_GUEST { page_note(msg); }
    log_line(h,5.0,msg,error);
}

fn log_line(h: RemoteHost&,source: f32,msg: const u8[:],error: bool) {
    log_keep(h.log,source,msg,error);
}

fn remote_begin(h: RemoteHost&,pending: PendingFrames&,address: const u8[:],
                width: i64,height: i64,recording: bool) -> bool {
    if !env("PEN_LINK_PIPE",h.pipe) || h.pipe.len == 0 { return false; }
    var spec: u8[>..] = [];
    if !stream_address(address,spec) { return false; }
    let port = link_call(h.pipe,LINK_SERVE,spec);
    if port == 0 || port > 65535 { return false; }
    var end = address.len;
    while address[end-1] != ':' { end -= 1; }
    let line = str("devtools: remote dev tools listen on ",address[..end],port);
    write_stderr(str(line,"\n"));
    pending.slots.resize(STREAM_CLIENTS,PendingFrame {});
    remote_setup(h,width,height,recording);
    return true;
}

// The checkout program has a separate peer slot, independent of TCP clients.
fn remote_setup(h: RemoteHost&,width: i64,height: i64,recording: bool) {
    h.peers.resize(STREAM_CLIENTS+1,RemotePeer {});
    h.recording = recording;
    h.numbers.resize(DEVTOOLS_FRAME_COUNT,0.0);
    for i in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_PACKET+1 { h.numbers[i] = -1.0; }
    for i in DEVTOOLS_FRAME_GPU_SHADOW..DEVTOOLS_FRAME_COUNT { h.numbers[i] = -1.0; }
    h.numbers[DEVTOOLS_FRAME_RECORDING] = if recording { 0.0 } else { -1.0 };
    h.numbers[DEVTOOLS_FRAME_WIDTH] = width as f32;
    h.numbers[DEVTOOLS_FRAME_HEIGHT] = height as f32;
    h.numbers[DEVTOOLS_FRAME_RENDER_SCALE] = 1.0;
}

// Wall clock intervals for one completed game tick. The browser waits
// before polling input, so that wait precedes the measured turn.
struct FrameClock {
    queued_ns: i64 = 0,
    start: i64 = 0,
    sent: i64 = 0,
    received: i64 = 0,
    decoded: i64 = 0,
    checked: i64 = 0,
    draw: i64 = 0,
    show: i64 = 0,
    end: i64 = 0,
    acquire: f64 = 0.0,
    repaint: f64 = 0.0,
    pacing: i64 = 0,
    gpu_wait: i64 = 0,
}

fn remote_completed(h: RemoteHost&, t: const FrameClock&, poll: i64) {
    let total = (clock_ns()-t.start+poll)/1000000.0;
    let wait = (t.received-t.sent)/1000000.0;
    let decode = (t.decoded-t.received)/1000000.0;
    let validate = (t.checked-t.decoded)/1000000.0;
    // A pipelined frame can wait for the preceding GPU submission after
    // validation. Attribute the exposed wait to rendering once.
    let draw = (t.end-t.draw+t.gpu_wait)/1000000.0;
    let pace = (poll+t.pacing)/1000000.0+t.repaint;
    let available = max(0.0,draw-t.acquire-t.repaint);
    let present = if t.show == 0 { 0.0 } else { min(available,(t.end-t.show)/1000000.0) };
    let other = max(0.0,total-wait-decode-validate-available-pace-t.acquire);
    // The queued span includes concurrent preparation up to the reply
    // read. Only the exposed wait contributes to this frame's total.
    h.numbers[DEVTOOLS_FRAME_GUEST] = (wait+t.queued_ns/1000000.0) as! f32;
    h.numbers[DEVTOOLS_FRAME_WAIT] = wait as f32;
    h.numbers[DEVTOOLS_FRAME_DECODE] = decode as f32;
    h.numbers[DEVTOOLS_FRAME_VALIDATE] = validate as f32;
    h.numbers[DEVTOOLS_FRAME_RENDER] = (available-present) as f32;
    h.numbers[DEVTOOLS_FRAME_ACQUIRE] = t.acquire as f32;
    h.numbers[DEVTOOLS_FRAME_PRESENT] = present as f32;
    h.numbers[DEVTOOLS_FRAME_PACE] = pace as f32;
    h.numbers[DEVTOOLS_FRAME_HOUSEKEEPING] = other as f32;
    h.numbers[DEVTOOLS_FRAME_TOTAL] = total as f32;
}

fn remote_frame(h: RemoteHost&,position: i64,input: const f32[:],packet: const f32[:],
                lay: const PacketLayout&,scene: const RetainedScene&,trace: PacketTrace&) {
    h.numbers[DEVTOOLS_FRAME_PACKET] = (packet.len*4) as f32;
    h.numbers[DEVTOOLS_FRAME_RENDER_SCALE] = packet[HDR_QUALITY_SCALE];
    h.numbers[DEVTOOLS_FRAME_MESHES] = (lay.draws_count+scene.order.len) as f32;
    h.numbers[DEVTOOLS_FRAME_BRUSHES] = lay.solids_count as f32;
    if !h.capture { return; }
    let width = DEVTOOLS_PACKET_COUNT;
    var at = h.summaries.len;
    while at > 0 && h.summaries[at-width] >= position as f32 { at -= width; }
    let shift = at == width*120;
    if shift {
        at -= width;
        for i in at { h.summaries[i] = h.summaries[i+width]; }
    }
    h.summaries.resize(at,0.0);
    trace_frame(trace,at/width,shift,input,packet,lay,scene);
    var requests: i64 = 0;
    if lay.save_requested { requests |= 1; }
    if lay.load_requested { requests |= 2; }
    if lay.scene_save_requested { requests |= 4; }
    if lay.scene_load_requested { requests |= 8; }
    if lay.checkpoint_requested { requests |= 16; }
    if lay.undo_requested { requests |= 32; }
    if lay.redo_requested { requests |= 64; }
    if lay.exit_requested { requests |= 128; }
    let retained = if lay.retained_enabled { scene.order.len } else { 0 };
    let summary: f32[DEVTOOLS_PACKET_COUNT] = [
        position as f32,input[3],input.len as f32,packet.len as f32,1.0,
        (lay.draws_count+retained) as f32,lay.solids_count as f32,lay.decals_count as f32,
        lay.sounds_count as f32,lay.sprites_count as f32,lay.insets_count as f32,
        lay.fields_count as f32,lay.ui_count as f32,lay.services_count as f32,
        lay.buses_count as f32,lay.voices_count as f32,requests as f32,
    ];
    h.summaries.append(summary);
}

fn remote_cursor(h: const RemoteHost&,history: const RecordingData&) -> i64 {
    return if h.cursor >= 0 { h.cursor } else { history.frames.len };
}

// A CLI recording begins with the run. A recording started by a tool
// has its own checkpoint and edit stack, even between timeline moments.
fn remote_finish_record(h: RemoteHost&, history: const RecordingData&) -> bool {
    if !h.recording { return true; }
    let end = remote_cursor(h,history);
    if end < h.record_first { return false; }
    var bytes: u8[>..] = [];
    if h.record_edits.len > 0 {
        rec_encode_from(history,h.record_first,end,h.record_state,h.record_edits,bytes);
    } else {
        rec_encode_from(history,0,end,history.start_state,history.scene_header,bytes);
    }
    const if WEB_GUEST {
        share_recording(h.record_path,bytes);
    } else {
        if !write_file_atomic(h.record_path,bytes) {
            remote_log(h,str("could not write input recording ",h.record_path),true);
            return false;
        }
        if h.record_default { capture_prune(path_dir(h.record_path),".penrec"); }
    }
    remote_log(h,str("recorded ",end-h.record_first," frames of input to ",h.record_path),false);
    h.recording = false;
    h.record_state.clear();
    h.record_edits.clear();
    h.record_path.clear();
    if h.numbers.len > 0 { h.numbers[DEVTOOLS_FRAME_RECORDING] = -1.0; }
    return true;
}

// Console saves are addressed by file name inside the project. Exports
// snapshot the guest at a frame boundary. Imports become ordinary recorded
// loads after a live input, even when requested while paused.
fn remote_save_request(h: RemoteHost&, writing: bool, values: const f32[:], reply: f32[>..]&) -> bool {
    const if WEB_GUEST {
        if !writing {
            page_choose();
            utf8_to_codepoints("choose a save or a recording",reply);
        } else {
            if h.save_exports.len >= 65536 { return false; }
            var name: u8[>..] = [];
            codepoints_to_utf8(values,name);
            if name.len == 0 { name.append("game.save"); }
            if contains(name,0) { return false; }
            h.save_exports.append(name);
            h.save_exports.push(0);
            utf8_to_codepoints(name,reply);
        }
        return true;
    }
    let dir = str(h.project,"/.pen/exports");
    var path: u8[>..] = [];
    if values.len == 0 {
        if !writing || !automatic_path(dir,".save",path) { return false; }
        h.prune_exports = true;
    } else {
        var name: u8[>..] = [];
        codepoints_to_utf8(values,name);
        if name.len == 0 || name.len > 255 || name[..] == "." || name[..] == ".." ||
           contains(name,'/') || contains(name,'\\') || contains(name,0) { return false; }
        path_join(dir,name,path);
        if !contains(name[1..],'.') { path.append(".save"); }
    }
    if writing {
        if h.save_exports.len >= 65536 || !ensure_directory(dir) || is_dir(path) { return false; }
        h.save_exports.append(path);
        h.save_exports.push(0);
        utf8_to_codepoints(str("export requested for ",path),reply);
    } else {
        if !h.live_local || h.save_imports.len >= 65536 || !file_exists(path) { return false; }
        h.save_imports.append(path);
        h.save_imports.push(0);
        utf8_to_codepoints(str("import requested for ",path),reply);
    }
    return true;
}

fn remote_exports(h: RemoteHost&, game: LiveGame&) {
    var state: f32[>..] = [];
    var bytes: u8[>..] = [];
    // Export works for opaque state too. A pending renderer rejection
    // must reach the next simulation request before any snapshot request.
    if game.sess.published && session_state_lanes(game,OP_SNAPSHOT,state) {
        encode_save_file(game.sess.schema,state,bytes);
    }
    for path in split(h.save_exports,0) {
        if path.len == 0 { continue; }
        var sent = bytes.len > 0;
        if sent {
            const if WEB_GUEST { page_download(false,path,bytes); }
            else { sent = write_file_atomic(path,bytes); }
        }
        if sent {
            const if WEB_GUEST { remote_log(h,str("exported the game's state as ",path),false); }
            else { remote_log(h,str("saved ",path),false); }
        } else { remote_log(h,str("could not save ",path),true); }
    }
    h.save_exports.clear();
    if h.prune_exports {
        capture_prune(str(h.project,"/.pen/exports"),".save");
        h.prune_exports = false;
    }
}

fn remote_before(h: const RemoteHost&,history: const RecordingData&,seconds: f32) -> i64 {
    return history_before(history,remote_cursor(h,history),seconds);
}

fn remote_state(game: LiveGame&,state: const f32[:],key: i64,offset: i64,reply: f32[>..]&) -> bool {
    var sections: SavedSection[>..] = [];
    if !saved_sections(game.adapter,state,sections) { return false; }
    if key < 0 {
        reply[2] = game.sess.schema as f32;
        for section in sections {
            if reply.len+4 > MAX_SERVICE_DATA+4 { break; }
            reply.push(section.key as f32); reply.push(section.version as f32);
            reply.push(section.width as f32); reply.push(section.len as f32);
        }
        return true;
    }
    for section in sections {
        if section.key != key { continue; }
        reply[2] = section.len as f32;
        let start = section.start+min(section.len,offset);
        reply.append(state[start..min(section.start+section.len,start+256)]);
        return true;
    }
    return false;
}

fn remote_answer(h: RemoteHost&,trace: PacketTrace&,audit: UiAudit&,id: i64,sc: ScriptRunner&,game: LiveGame&,
                 history: const RecordingData&,tl: const Timeline&,request: const f32[:],reply: f32[>..]&) -> bool {
    if request.len < 8 || request[7] != (request.len-8) as f32 { return false; }
    let _,valid = whole_nonneg(request[0]);
    let service,s = whole_nonneg(request[1]);
    let op,o = whole_nonneg(request[2]);
    if !valid || !s || !o { return false; }
    reply.clear(); reply.resize(4,0.0);
    reply[0] = request[0];
    let a = request[3];
    let b = request[4];
    let index,whole = whole_nonneg(a);
    let position = remote_cursor(h,history)+h.base;
    let earliest = if tl.moments.len > 0 { tl.moments[0].frame_idx } else { history.frames.len };
    if service != SERVICE_DEVTOOLS || op >= DEVTOOLS_OP_COUNT {
        reply[1] = SERVICE_STATUS_UNKNOWN as f32;
    } else if !game.adapter.valid && (op == DEVTOOLS_OP_STATE || op == DEVTOOLS_OP_STATE_DIFF ||
              op == DEVTOOLS_OP_TUNED || op == DEVTOOLS_OP_WATCH || op == DEVTOOLS_OP_BAKE) {
        sem_error(reply,str("state_adapter: ",game.adapter.reason),true);
    } else if op == DEVTOOLS_OP_PICTURES || op == DEVTOOLS_OP_PREVIEW {
        if !atlas_request(h.atlas,request,reply) { reply[1] = SERVICE_STATUS_FAILED as f32; }
    } else if op == DEVTOOLS_OP_ASSETS || op == DEVTOOLS_OP_SWAP ||
              op == DEVTOOLS_OP_MATERIAL || op == DEVTOOLS_OP_MATERIAL_SET {
        var message: u8[>..] = [];
        let ok = editor_request(h.assets,game.cat,op,request,reply,message);
        if !ok {
            reply.resize(4,0.0);
            reply[1] = SERVICE_STATUS_FAILED as f32;
        }
        if message.len > 0 { log_line(h,3.0,message,!ok); }
    } else if op == DEVTOOLS_OP_EXPORT || op == DEVTOOLS_OP_IMPORT {
        if !remote_save_request(h,op == DEVTOOLS_OP_EXPORT,request[8..],reply) {
            reply[1] = SERVICE_STATUS_FAILED as f32;
            remote_log(h,if op == DEVTOOLS_OP_EXPORT { "export: give a save name without directories" }
                       else { "import: give an existing save name in a live game" },true);
        }
    } else if op == DEVTOOLS_OP_RECORD {
        if !h.live_local || (!h.recording && !game.sess.published) { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else if h.record_pending { reply[1] = SERVICE_STATUS_FAILED as f32; }
        else if h.recording {
            if !remote_finish_record(h,history) { reply[1] = SERVICE_STATUS_FAILED as f32; }
        } else {
            h.record_path.clear();
            const if WEB_GUEST {
                if request.len > 8 { codepoints_to_utf8(request[8..],h.record_path); }
                else { h.record_path.append("game.penrec"); }
                h.record_pending = true;
            } else {
                if !capture_path(h.project,true,request[8..],h.record_path) {
                    reply[1] = SERVICE_STATUS_FAILED as f32;
                } else {
                    h.record_default = request.len == 8;
                    h.record_pending = true;
                }
            }
        }
    } else if op == DEVTOOLS_OP_MARK || op == DEVTOOLS_OP_FILM {
        var name: u8[>..] = [];
        codepoints_to_utf8(request[8..],name);
        let live = h.live;
        if !live { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else if !live.on { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else if op == DEVTOOLS_OP_FILM {
            if whole && index <= 3600 { live.film = if index == 0 { -1 } else { index }; }
            else { reply[1] = SERVICE_STATUS_FAILED as f32; }
        } else if !live_mark(live,name,a,b,request[5],request[6]) { reply[1] = SERVICE_STATUS_FAILED as f32; }
    } else if op == DEVTOOLS_OP_SHOT {
        var path: u8[>..] = [];
        var ready = h.shots.len < 65536;
        const if WEB_GUEST {
            codepoints_to_utf8(request[8..],path);
            if path.len == 0 { path.append("game.png"); }
            if contains(path,0) { ready = false; }
        } else { ready = ready && capture_path(h.project,false,request[8..],path); }
        if !ready {
            reply[1] = SERVICE_STATUS_FAILED as f32;
        } else {
            h.shots.append(path);
            h.shots.push(0);
            const if !WEB_GUEST { if request.len == 8 { h.prune_shots = true; } }
            remote_log(h,str("a shot with the dev tools to ",path),false);
        }
    } else if op == DEVTOOLS_OP_AUDIO || op == DEVTOOLS_OP_MUTE || op == DEVTOOLS_OP_SOLO {
        if op != DEVTOOLS_OP_AUDIO && (!whole || index >= MAX_BUSES) {
            reply[1] = SERVICE_STATUS_FAILED as f32;
        } else if h.monitor.buffer == 0 {
            reply[1] = SERVICE_STATUS_UNAVAILABLE as f32;
        } else if op == DEVTOOLS_OP_AUDIO { audio_answer(h.monitor,reply); }
        else { monitor_bus(h.monitor,index,op == DEVTOOLS_OP_MUTE,b == 1.0); }
    } else if op == DEVTOOLS_OP_GPU {
        if h.adapter.len == 0 { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else { utf8_to_codepoints(h.adapter,reply); }
    } else if op == DEVTOOLS_OP_FRAME {
        h.measuring = a == 1.0;
        let now = clock_ns();
        let previous = h.peers[id].queried;
        let ran = h.peers[id].frame != position;
        h.peers[id].queried = now; h.peers[id].frame = position;
        h.numbers[DEVTOOLS_FRAME_INTERVAL] = if id == STREAM_CLIENTS { (h.tools_interval*1000.0) as f32 }
            else if previous == 0 { 0.0 } else { ((now-previous)/1000000.0) as f32 };
        h.numbers[DEVTOOLS_FRAME_MEMORY] = guest_memory(game) as f32;
        h.numbers[DEVTOOLS_FRAME_POSITION] = position as f32;
        h.numbers[DEVTOOLS_FRAME_REPLAYING] = if h.replaying { 1.0 } else { 0.0 };
        h.numbers[DEVTOOLS_FRAME_PAUSED] = if sc.paused { 1.0 } else { 0.0 };
        h.numbers[DEVTOOLS_FRAME_HISTORY] = if h.keep { 1.0 } else { 0.0 };
        reply.append(h.numbers);
        if a != 1.0 || !ran {
            for i in DEVTOOLS_FRAME_GUEST..DEVTOOLS_FRAME_PACKET+1 { reply[4+i] = -1.0; }
        }
    } else if op == DEVTOOLS_OP_AUDIT {
        // Report the last completed capture and request the next clean frame.
        audit.wanted = true;
        reply[2] = audit.count as f32;
        reply.append(audit.answer);
    } else if op == DEVTOOLS_OP_LOG {
        log_answer(h.log,index,reply);
    } else if op == DEVTOOLS_OP_PAUSE || op == DEVTOOLS_OP_PLAY || op == DEVTOOLS_OP_STEP {
        set_paused(sc,op != DEVTOOLS_OP_PLAY);
        if op == DEVTOOLS_OP_STEP { h.step += if whole { max(1,min(600,index)) } else { 1 }; }
        if op == DEVTOOLS_OP_PLAY { h.step = 0; }
    } else if op == DEVTOOLS_OP_SEMANTIC {
        let start = if h.keep && tl.moments.len > 0 { h.base+earliest } else { -1 };
        let target = semantic_answer(h.observations,request[8..],reply,start,h.base+history.frames.len);
        if h.observations.tag > 0 { h.keep = true; }
        if target >= 0 {
            h.seek = target-h.base;
            h.step = 0; h.recent = -1.0; h.replaying = false; set_paused(sc,true);
        }
    } else if op == DEVTOOLS_OP_SYSTEMS {
        let first,valid = whole_nonneg(b);
        if !valid || (a != 0.0 && a != 1.0) { reply[1] = SERVICE_STATUS_FAILED as f32; }
        else { systems_page(game.sess,a == 1.0,first,reply); }
    } else if op == DEVTOOLS_OP_PROFILE {
        if !whole { reply[1] = SERVICE_STATUS_FAILED as f32; }
        else if game.sess.aot_slot > 0 { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else { profile_control(game.vm,index,reply); }
    } else if op == DEVTOOLS_OP_FLAME {
        flame_answer(game.code,game.vm.profile,reply);
    } else if op == DEVTOOLS_OP_MEMORY {
        if !memory_answer(game,h.peak,reply) { reply[1] = SERVICE_STATUS_FAILED as f32; }
    } else if op == DEVTOOLS_OP_HISTORY {
        h.keep = true;
    } else if op == DEVTOOLS_OP_SEEK || op == DEVTOOLS_OP_REWIND || op == DEVTOOLS_OP_REPLAY {
        if !h.keep { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
        else if op == DEVTOOLS_OP_SEEK && (!whole || index < h.base+earliest || index > history.frames.len+h.base) {
            reply[1] = SERVICE_STATUS_FAILED as f32;
            utf8_to_codepoints("outside_retained_history",reply);
        } else if op == DEVTOOLS_OP_REPLAY {
            h.seek = -1;
            h.step = 0;
            h.recent = max(0.0,a);
        } else {
            h.seek = if op == DEVTOOLS_OP_SEEK { index-h.base } else { max(earliest,remote_before(h,history,a)) };
            h.step = 0; h.recent = -1.0; h.replaying = false; set_paused(sc,true);
        }
    } else if op == DEVTOOLS_OP_COMMAND || op == DEVTOOLS_OP_TUNE {
        if (op == DEVTOOLS_OP_TUNE && !whole) || h.queued.len >= MAX_EVENTS {
            reply[1] = SERVICE_STATUS_FAILED as f32;
        } else {
            let tag = if op == DEVTOOLS_OP_TUNE { EV_TUNE } else { EV_CONSOLE };
            h.queued.push(ev_make(tag,a,b,0.0,0.0));
        }
    } else if op == DEVTOOLS_OP_PACKETS {
        h.capture = a == 1.0;
        if !h.capture {
            h.summaries.clear();
            trace.frames.clear(); trace.lanes.clear(); trace.next = 0;
        }
        reply[2] = (h.summaries.len/DEVTOOLS_PACKET_COUNT) as f32;
        reply.append(h.summaries);
    } else if op == DEVTOOLS_OP_PACKET_DIFF {
        let other,valid_index = whole_nonneg(b);
        if !whole || !valid_index { reply[1] = SERVICE_STATUS_FAILED as f32; }
        else if !trace_diff(trace,h.summaries,index,other,reply) {
            reply[1] = SERVICE_STATUS_UNAVAILABLE as f32;
        }
    } else if op == DEVTOOLS_OP_WATCH {
        watch_request(h.peers[id].watch,game,position,request,reply);
    } else if op == DEVTOOLS_OP_PRESETS || op == DEVTOOLS_OP_PRESET_SAVE ||
              op == DEVTOOLS_OP_PRESET_LOAD || op == DEVTOOLS_OP_BAKE {
        var message: u8[>..] = [];
        var status = SERVICE_STATUS_UNAVAILABLE;
        const if WEB_GUEST {
            if op == DEVTOOLS_OP_BAKE { status = request_bake(game,h.baking,message); }
        } else {
            status = developer_tuning(h.project,op,if whole { index } else { 0 },request[8..],game,h.queued,reply,message);
        }
        if message.len > 0 { remote_log(h,message,status != SERVICE_STATUS_OK); }
        reply[1] = status as f32;
    } else if op == DEVTOOLS_OP_TUNED {
        var state: f32[>..] = [];
        if !debug_snapshot(game,state) || !ink_tuned(game.adapter,state,reply) {
            reply[1] = SERVICE_STATUS_UNAVAILABLE as f32;
        }
    } else if op == DEVTOOLS_OP_STATE || op == DEVTOOLS_OP_STATE_DIFF {
        let offset,_ = whole_nonneg(b);
        var found = false;
        let key = if whole { index } else { -1 };
        let diff = op == DEVTOOLS_OP_STATE_DIFF;
        if (diff || request[5] > 0.0) && h.keep {
            let frame = remote_before(h,history,if diff { a } else { request[5] });
            for i in tl.moments.len {
                let m = tl.moments[tl.moments.len-i-1];
                if m.frame_idx > frame { continue; }
                let before = tl.states_pool[m.state_start..m.state_start+m.state_len];
                if diff {
                    found = debug_diff(game,before,reply);
                    if found { reply[2] = (m.frame_idx+h.base) as f32; }
                } else { found = remote_state(game,before,key,offset,reply); }
                break;
            }
        } else if !diff && request[5] <= 0.0 && game.adapter.ink {
            var state: f32[>..] = [];
            if debug_snapshot(game,state) { found = remote_state(game,state,key,offset,reply); }
        }
        if !found { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
    } else { reply[1] = SERVICE_STATUS_UNAVAILABLE as f32; }
    reply[3] = (reply.len-4) as f32;
    return true;
}

fn remote_poll(h: RemoteHost&,trace: PacketTrace&,audit: UiAudit&,pending: PendingFrames&,sc: ScriptRunner&,game: LiveGame&,
               history: const RecordingData&,tl: const Timeline&) -> bool {
    h.peak = max(h.peak,game.vm.mem.len);
    if !stream_tick(h.pipe,h.wire,h.events,false) { return false; }
    var cursor: i64 = 0;
    var data: u8[>..] = [];
    var request: f32[>..] = [];
    var reply: f32[>..] = [];
    while cursor < h.events.len {
        if cursor+8 > h.events.len { return false; }
        let id = binary::u32le(h.events,cursor) as i64;
        let size = binary::u32le(h.events,cursor+4);
        cursor += 8;
        if id >= STREAM_CLIENTS { return false; }
        if size == STREAM_OPEN || size == 0 {
            pending_drop(pending,id);
            h.peers[id] = RemotePeer {};
            continue;
        }
        if size > 8192 || cursor+size > h.events.len { return false; }
        data.clear();
        pending_load(pending,id,data);
        data.append(h.events[cursor..cursor+size]);
        cursor += size;
        var pos: i64 = 0;
        var valid = true;
        while pos+4 <= data.len {
            let count = binary::u32le(data,pos) as i64;
            if count < 8 || count > MAX_SERVICE_DATA+8 || h.wire.len > 8*1024*1024 { valid = false; break; }
            if pos+4+4*count > data.len { break; }
            request.clear();
            let _,read = rec_read_lanes(data,pos,MAX_SERVICE_DATA+8,request);
            if !read || !remote_answer(h,trace,audit,id,sc,game,history,tl,request,reply) { valid = false; break; }
            stream_control(id,STREAM_OPEN,h.wire);
            stream_control(id,(4+reply.len*4) as u32,h.wire);
            rec_put_lanes(h.wire,reply);
        }
        if !valid { stream_control(id,0,h.wire); }
        else if pos < data.len { pending_append(pending,id,data[pos..]); }
    }
    if !sc.paused {
        // All watched lanes at a given position read the same snapshot.
        let position = remote_cursor(h,history)+h.base;
        var state: f32[>..] = [];
        var sections: SavedSection[>..] = [];
        for peer,i in h.peers {
            if peer.watch.key < 0 || peer.watch.observed == position { continue; }
            if state.len == 0 && (!debug_snapshot(game,state) || !saved_sections(game.adapter,state,sections)) { break; }
            if watch_update(h.peers[i].watch,position,sections,state) {
                set_paused(sc,true);
                remote_log(h,str("watch: paused at frame ",position),false);
            }
        }
    }
    return true;
}

fn remote_stop(h: RemoteHost&) -> bool {
    return stream_tick(h.pipe,h.wire,h.events,true);
}

fn remote_trim(h: RemoteHost&,tl: Timeline&,history: RecordingData&) {
    if tl.moments.len < 2 { return; }
    var keep = tl.moments.len-1;
    if h.keep {
        // Keep the checkpoint at or before the time cutoff, within the
        // host's bounded snapshot and edit-history regions.
        let start = history_before(history,remote_cursor(h,history),HISTORY_SECONDS);
        keep = 0;
        while keep+1 < tl.moments.len {
            let head = tl.moments[keep];
            if tl.moments[keep+1].frame_idx > start && tl.states_pool.len-head.state_start <= 4194304 &&
               tl.histories.len-head.edits.start <= 16777216 { break; }
            keep += 1;
        }
    }
    if keep == 0 { return; }
    // A replay file already holds all future inputs. Retire only old
    // checkpoints while playing it, avoiding a copy of the entire suffix.
    let cut = if h.recording || h.cursor >= 0 { 0 } else { tl.moments[keep].frame_idx };
    timeline_forget(tl,history,keep,cut);
    h.base += cut;
    if tl.moments.len > 0 {
        sem_trim(h.observations,sem_lower(h.observations,h.base+tl.moments[0].frame_idx));
    }
}
