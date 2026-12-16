// A checkout can supply its console as a second guest. It has no access to
// game memory, saves or the input stream. Only explicit service requests can
// change the timeline or enqueue commands for the game.
import std;
import engine;
import viewport;
import browser_saves;
import os;
import protocol;
import packets;
import guest;
import wasm_dec;
import wasm_vm;
import retained_scene;
import reload;
import saves;
import script;
import recording;
import remote_host;
import debug_packets;
import ui_audit;
import socket_stream;

fn tool_environment() -> bool {
    var value: u8[>..] = [];
    return env("PEN_OVERLAY",value) && value[..] != "0";
}

fn tool_script(s: const u8[:]) -> bool {
    for i in s.len {
        if starts_with(s[i..],"overlay=") || starts_with(s[i..],"overlay-shot=") { return true; }
    }
    return false;
}

root struct ToolsGuest {
    previous: i64 = 0,
    packet: f32[>..] = [],
    events: EventRecord[>..] = [],
    keys: EventRecord[>..] = [],
    pending: i64 = 0,
    opening: bool = false,
    typing: bool = false,
    console: bool = false,
    over: bool = false,
    pointer_x: f32 = 0.0,
    pointer_y: f32 = 0.0,
    buttons: u32 = 0,
    layout: PacketLayout,
    err: u8[>..] = [],
}

fn tools_tap(keys: EventRecord[>..]&,code: f32) {
    keys.push(ev_make(EV_KEY_DOWN,code,0.0,0.0,0.0));
    keys.push(ev_make(EV_KEY_UP,code,0.0,0.0,0.0));
}

fn tools_command(t: ToolsGuest&,line: const u8[:]) {
    if !t.console && t.keys.len == 0 { t.opening = true; }
    var chars: f32[>..] = [];
    utf8_to_codepoints(line,chars);
    for c in chars { tools_tap(t.keys,c); }
    tools_tap(t.keys,KEY_ENTER as f32);
}

fn tools_inside(t: const ToolsGuest&,x: f32,y: f32) -> bool {
    var at = t.layout.ui_start;
    for _ in t.layout.ui_count {
        if t.packet[at+LANE_UI_NODE_ROLE] == UI_ROLE_DIALOG as f32 && t.packet[at+LANE_UI_NODE_HIDDEN] == 0.0 {
            let left = t.packet[at+LANE_UI_NODE_X];
            let top = t.packet[at+LANE_UI_NODE_Y];
            if x >= left && y >= top && x < left+t.packet[at+LANE_UI_NODE_WIDTH] &&
                y < top+t.packet[at+LANE_UI_NODE_HEIGHT] { return true; }
        }
        at += UI_NODE_FLOATS+(t.packet[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
    }
    return false;
}

// Use the previous layout for window events. A drag begun outside a dialog
// belongs to the game until release, even if it crosses the dialog.
fn tools_route(t: ToolsGuest&,events: EventRecord[>..]&,start: i64,v: Viewport&,inspect: bool,running: bool) {
    var kept = start;
    for offset in events.len-start {
        let i = start+offset;
        let ev = events[i];
        let tag = ev.a as! i64;
        if inspect && (tag == EV_KEY_DOWN || tag == EV_KEY_UP) && ev.b == KEY_F8 as f32 {
            if running { t.events.push(ev); }
            if tag == EV_KEY_DOWN { let _ = viewport_command(v,"/viewport toggle"); }
            continue;
        }
        if running && (tag == EV_KEY_DOWN || tag == EV_KEY_UP || tag == EV_TEXT_INPUT || tag == EV_COMPOSITION) {
            t.events.push(ev);
            if t.typing || ((tag == EV_KEY_DOWN || tag == EV_KEY_UP) && ev.b == 96.0) { continue; }
        } else if tag >= EV_POINTER_DOWN && tag <= EV_WHEEL {
            if running { t.events.push(ev); }
            let over = running && tools_inside(t,ev.c,ev.d);
            if inspect && tag != EV_WHEEL {
                v.x = ev.c;
                v.y = ev.d;
                if v.enabled && tag == EV_POINTER_DOWN && ev.b == 0.0 && !over && t.buttons == 0 {
                    v.pending = true;
                    v.click_x = v.x;
                    v.click_y = v.y;
                }
            }
            t.pointer_x = ev.c;
            t.pointer_y = ev.d;
            t.over = over;
            if tag == EV_WHEEL && over { continue; }
            if (tag == EV_POINTER_MOVE || tag == EV_POINTER_DOWN) && t.buttons == 0 && over { continue; }
            if (tag == EV_POINTER_DOWN || tag == EV_POINTER_UP) && ev.b >= 0.0 && ev.b < 32.0 {
                let bit: u32 = 1 << (ev.b as! u32);
                if tag == EV_POINTER_DOWN { t.buttons |= bit; } else { t.buttons &= ~bit; }
            }
        } else if tag == EV_FOCUS_LOST {
            if running { t.events.push(ev); }
            t.buttons = 0;
            t.over = false;
        }
        events[kept] = ev;
        kept += 1;
    }
    events.resize(kept,ev_make(0,0.0,0.0,0.0,0.0));
}

fn tools_frame(t: ToolsGuest&,program: LiveGame&,cat: const Catalog&,w: i64,h: i64,dt: f64) -> bool {
    var input: f32[>..] = [];
    var empty: f32[>..] = [];
    if !encode_input_frame(dt,w,h,t.events,empty,input) ||
       !session_request(program.sess,program.code,program.vm,OP_FRAME,input,t.packet) { return false; }
    t.events.clear();
    t.layout = validate_scene(program.scene,t.packet,program.sess.schema,cat,t.err);
    if !t.layout.valid { return false; }
    session_accept(program.sess);
    return true;
}

fn tools_start(t: ToolsGuest&,program: LiveGame&,cat: const Catalog&,root_dir: const u8[:],
               w: i64,h: i64,open: bool) -> bool {
    t.err.clear();
    program.bytes.clear();
    retained_clear(program.scene);
    t.events.clear();
    if !read_file(str(root_dir,"/.pen/runtime/devtools.wasm"),program.bytes) ||
       !session_start(program.sess,program.code,program.vm,program.bytes) { return false; }
    var state: f32[>..] = [];
    var answer: f32[>..] = [];
    var restored = false;
    const if WEB_GUEST { restored = read_page_save("pen.devtools",program.sess.schema,state); }
    else { restored = read_saved(str(root_dir,"/.pen/devtools.state"),program.sess.schema,state); }
    if restored && !session_request(program.sess,program.code,program.vm,OP_RESTORE,state,answer) {
        if !restart_program(program.sess,program.code,program.vm) { return false; }
        restored = false;
    }
    if !restored {
        state.clear();
        if !session_request(program.sess,program.code,program.vm,OP_CREATE,state,answer) { return false; }
    }
    session_accept(program.sess);
    t.previous = 0;
    t.opening = open;
    t.events.push(ev_make(EV_SESSION_STARTED,if restored { 1.0 } else { 0.0 },0.0,0.0,0.0));
    return tools_frame(t,program,cat,w,h,0.0);
}

// The console owns one worker. Keep the last accepted Wasm and a copied
// checkpoint until its replacement has successfully produced a frame.
fn tools_resume(t: ToolsGuest&,program: LiveGame&,cat: const Catalog&,w: i64,h: i64,
                schema: i64,code: const u8[:],state: const f32[:]) -> bool {
    if !session_start(program.sess,program.code,program.vm,code) { return false; }
    retained_clear(program.scene);
    t.events.clear();
    if program.sess.schema != schema { t.err.append("developer state schema changed"); return false; }
    var reply: f32[>..] = [];
    if !reload_state(program,OP_RESTORE,state,reply,t.err) { return false; }
    t.previous = 0;
    t.events.push(ev_make(EV_SESSION_STARTED,1.0,0.0,0.0,0.0));
    return tools_frame(t,program,cat,w,h,0.0);
}

fn tools_reload(t: ToolsGuest&,program: LiveGame&,cat: const Catalog&,root_dir: const u8[:],
                w: i64,h: i64) -> bool {
    t.err.clear();
    var replacement: u8[>..] = [];
    if !read_file(str(root_dir,"/.pen/runtime/devtools.wasm"),replacement) {
        t.err.append("unreadable developer module");
        return true;
    }
    var empty: f32[>..] = [];
    var state: f32[>..] = [];
    let schema = program.sess.schema;
    if !reload_state(program,OP_SNAPSHOT,empty,state,t.err) { return program.sess.alive; }
    let _ = session_stop(program.sess,program.code,program.vm);
    if tools_resume(t,program,cat,w,h,schema,replacement,state) {
        program.bytes.clear();
        program.bytes.append(replacement);
        return true;
    }
    var reason: u8[>..] = [];
    format(reason,t.err,program.sess.err);
    let _ = session_stop(program.sess,program.code,program.vm);
    let restored = tools_resume(t,program,cat,w,h,schema,program.bytes,state);
    t.err.clear();
    t.err.append(reason);
    return restored;
}

fn tools_tick(t: ToolsGuest&,program: LiveGame&,game: LiveGame&,w: i64,h: i64,
              events: EventRecord[>..]&,host: RemoteHost&,trace: PacketTrace&,audit: UiAudit&,sc: ScriptRunner&,
              history: const RecordingData&,tl: const Timeline&) -> bool {
    if t.opening {
        tools_tap(t.events,96.0);
        t.opening = false;
    } else if t.pending < t.keys.len {
        while t.pending < t.keys.len {
            let ev = t.keys[t.pending];
            t.pending += 1;
            t.events.push(ev);
            if ev.a == EV_KEY_UP as f32 && ev.b == KEY_ENTER as f32 { break; }
        }
        if t.pending == t.keys.len { t.keys.clear(); t.pending = 0; }
    }
    // The tools keep polling during a pause, independently of game time.
    let now = clock_ns();
    host.tools_interval = if t.previous == 0 { 0.0 } else { (now-t.previous)/1000000000.0 };
    t.previous = now;
    if !tools_frame(t,program,game.cat,w,h,host.tools_interval) { return false; }
    var reply: f32[>..] = [];
    var cur = t.layout.services_start;
    for _ in t.layout.services_count {
        let r = service_request(t.packet,cur);
        let end = r.vals_start+r.vals_len;
        if !remote_answer(host,trace,audit,STREAM_CLIENTS,sc,game,history,tl,t.packet[cur..end],reply) { return false; }
        push_service_answer_events(r.request_id,reply[1] as! i64,reply[2],reply[4..],t.events);
        cur = end;
    }
    let was_typing = t.typing;
    t.typing = false;
    t.console = false;
    var at = t.layout.ui_start;
    for _ in t.layout.ui_count {
        if t.packet[at+LANE_UI_NODE_FOCUSED] != 0.0 {
            t.typing = true;
            if t.packet[at+LANE_UI_NODE_ROLE] == UI_ROLE_TEXTBOX as f32 { t.console = true; }
        }
        at += UI_NODE_FLOATS+(t.packet[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
    }
    t.over = tools_inside(t,t.pointer_x,t.pointer_y);
    if t.typing && !was_typing { events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0)); }
    return true;
}

fn tools_stop(program: LiveGame&,root_dir: const u8[:],keep: bool) {
    if keep {
        var empty: f32[>..] = [];
        var state: f32[>..] = [];
        if session_request(program.sess,program.code,program.vm,OP_SNAPSHOT,empty,state) {
            session_accept(program.sess);
            var bytes: u8[>..] = [];
            encode_save_file(program.sess.schema,state,bytes);
            var saved = false;
            const if WEB_GUEST { saved = page_save_write("pen.devtools",bytes); }
            else { saved = write_file_atomic(str(root_dir,"/.pen/devtools.state"),bytes); }
            if !saved {
                write_stderr("warning: could not save developer tools state\n");
            }
        }
    }
    let _ = session_stop(program.sess,program.code,program.vm);
}
