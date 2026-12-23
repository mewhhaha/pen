// Both native accessibility outputs use the visible game and console
// packets. A text dump works without a window or a running bus.
import std;
import window_wire;
import binary;
import os;
import json;
import json_parse;
import assets;
import game_identity;
import protocol;
import packets;
import services;
import ui_tree;
import math_ext;
import tunables;

root struct TreeDump {
    dir: u8[>..] = [],
    window_active: bool = false,
    bus_active: bool = false,
    next_status: i64 = 0,
    generation: u32 = 0,
    snapshot: u8[>..] = [],
    consumed: i64 = 0,
    file: u8[>..] = [],
    title: u8[>..] = [],
    last: u8[>..] = [],
}

fn tree_dump_open(d: TreeDump&,dir: const u8[:],checkout: bool,window:bool) -> bool {
    let _ = env("PEN_ACCESS_DIR",d.dir);
    let _ = env("PEN_A11Y_DUMP",d.file);
    if d.file.len == 0 && d.dir.len == 0 && !window { return true; }
    if d.file.len > 0 {
        var empty: u8[>..] = [];
        if !ensure_directory(path_dir(d.file)) || !write_file(d.file,empty) {
            write_stderr(str("cannot write PEN_A11Y_DUMP ",d.file,"\n"));
            return false;
        }
    }
    var name: u8[>..] = [];
    var metadata: u8[>..] = [];
    var reports: u8[>..] = [];
    if game_identity(dir,checkout,name,metadata,reports) {
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root,_ = parse_json(metadata,doc,decoded);
        let title,ok = json::as_string(json::member(root,"title"));
        if ok { d.title.append(title); } else { d.title.append(name); }
    } else { default_game_name(dir,d.title); }
    return true;
}

const TREE_ROLES: const u8[:][UI_ROLE_COUNT] = [
    "Group","Label","Heading","Button","CheckBox","Switch","Slider","SpinButton",
    "List","ListItem","Dialog","Menu","MenuItem","TabList","Tab","TabPanel","Toolbar",
    "Image","Status","ProgressIndicator","RadioGroup","RadioButton","TextInput","Log",
];

const TREE_ACTIONS: const u8[:][UI_ACTION_COUNT] = [
    "focus","blur","activate","increment","decrement","set_value","expand","collapse",
];

fn dump_points(out: u8[>..]&,prefix: const u8[:],values: const f32[:]) {
    if values.len == 0 { return; }
    var text: u8[>..] = [];
    for cp in values {
        let c,ok = whole_nonneg(cp);
        if !ok || c == 0 || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff) { push_utf8_cp(text,0xfffd); }
        else { push_utf8_cp(text,c as u32); }
    }
    out.append(prefix);
    json::format_string(out,text);
}

fn dump_toggle(out: u8[>..]&,key: const u8[:],value: f32,tri: bool) {
    if value == UI_STATE_NONE as f32 { return; }
    out.append(key);
    if value == UI_STATE_FALSE as f32 { out.append("false"); }
    else if tri && value == UI_STATE_MIXED as f32 { out.append("mixed"); }
    else { out.append("true"); }
}

fn dump_node(out: u8[>..]&,ui: const f32[:],n: InterfaceNode,promoted: bool) {
    let v = ui[n.start-UI_NODE_FLOATS..n.start];
    let a = n.start+n.name;
    let b = a+(v[LANE_UI_NODE_DESCRIPTION_LENGTH] as i64);
    let end = n.start+(v[LANE_UI_NODE_TEXT_LENGTH] as i64);
    if promoted { out.append(if n.role == UI_ROLE_LIST { "ListBox" } else { "ListBoxOption" }); }
    else if n.role == UI_ROLE_GROUP && b == n.start && !n.interactive { out.append("GenericContainer"); }
    else { out.append(TREE_ROLES[n.role]); }
    format(out," #",n.id);
    if n.role == UI_ROLE_TEXT {
        dump_points(out," value=",if n.name == 0 { ui[b..end] } else { ui[n.start..a] });
    } else {
        dump_points(out," ",ui[n.start..a]);
        dump_points(out," value=",ui[b..end]);
    }
    dump_points(out," description=",ui[a..b]);
    dump_toggle(out," toggled=",v[LANE_UI_NODE_CHECKED],true);
    dump_toggle(out," expanded=",v[LANE_UI_NODE_EXPANDED],false);
    dump_toggle(out," selected=",v[LANE_UI_NODE_SELECTED],false);
    if v[LANE_UI_NODE_DISABLED] != 0.0 { out.append(" disabled"); }
    if n.modal { out.append(" modal"); }
    if v[LANE_UI_NODE_LIVE] == UI_LIVE_POLITE as f32 { out.append(" live=polite"); }
    if v[LANE_UI_NODE_LIVE] == UI_LIVE_ASSERTIVE as f32 { out.append(" live=assertive"); }
    var actions = v[LANE_UI_NODE_ACTIONS] as i64;
    if n.focusable { actions |= 1<<UI_ACTION_FOCUS; }
    if n.role == UI_ROLE_SLIDER || n.role == UI_ROLE_SPINBUTTON || n.role == UI_ROLE_PROGRESSBAR ||
       (actions & ((1<<UI_ACTION_INCREMENT)|(1<<UI_ACTION_DECREMENT)|(1<<UI_ACTION_SET_VALUE))) != 0 {
        let value = v[LANE_UI_NODE_VALUE];
        let low = v[LANE_UI_NODE_MINIMUM];
        let high = v[LANE_UI_NODE_MAXIMUM];
        let step = v[LANE_UI_NODE_STEP];
        if is_finite_f32(value) { format(out," number=",lane_decimal(value)); }
        if is_finite_f32(low) || is_finite_f32(high) {
            out.append(" range=");
            if is_finite_f32(low) { out.append(lane_decimal(low)); }
            out.append("..");
            if is_finite_f32(high) { out.append(lane_decimal(high)); }
        }
        if is_finite_f32(step) && step > 0.0 { format(out," step=",lane_decimal(step)); }
    }
    if n.w > 0.0 && n.h > 0.0 && is_finite_f32(n.x) && is_finite_f32(n.y) && is_finite_f32(n.w) && is_finite_f32(n.h) {
        format(out," at=",lane_decimal(n.x),",",lane_decimal(n.y)," size=",lane_decimal(n.w),"x",lane_decimal(n.h));
    }
    var first = true;
    for i in UI_ACTION_COUNT {
        if (actions & (1<<i)) == 0 { continue; }
        out.append(if first { " actions=" } else { "," });
        out.append(TREE_ACTIONS[i]);
        first = false;
    }
}

fn dump_focus(nodes: const InterfaceNode[:],info: const Exposure[:]) -> i64 {
    for n,i in nodes {
        if n.included && n.focused && !info[i].blocked && !info[i].disabled { return i; }
    }
    return -1;
}

fn tree_dump(d: TreeDump&,svcs: const HostServices&,packet: const f32[:],layout: const PacketLayout&,
             tools: const f32[:],overlay: const PacketLayout&,running: bool,frame: i64) {
    let ui = packet[layout.ui_start..layout.services_start];
    var nodes: InterfaceNode[>..] = [];
    var info: Exposure[>..] = [];
    interface_nodes(ui,false,nodes);
    interface_scope(nodes,ui,info);
    var focus = dump_focus(nodes,info);
    let graft = running && overlay.ui_count > 0;
    if graft {
        var widgets: InterfaceNode[>..] = [];
        var scope: Exposure[>..] = [];
        let controls = tools[overlay.ui_start..overlay.services_start];
        interface_nodes(controls,false,widgets);
        interface_scope(widgets,controls,scope);
        if dump_focus(widgets,scope) >= 0 { focus = -2; }
    }
    var text = str("Window ");
    json::format_string(text,d.title);
    if focus == -1 { text.append(" <- focus"); }
    text.push('\n');
    // Build forward sibling links in reverse order. A deep or interleaved
    // tree still prints in depth-first order without recursive calls.
    var first: i64[>..] = [];
    var next: i64[>..] = [];
    first.resize(nodes.len+1,-1);
    next.resize(nodes.len,-1);
    for j in nodes.len {
        let i = nodes.len-1-j;
        if !nodes[i].included { continue; }
        let parent = nodes[i].parent+1;
        next[i] = first[parent];
        first[parent] = i;
    }
    var at = first[0];
    var depth: i64 = 1;
    while at >= 0 {
        for _ in depth { text.append("  "); }
        dump_node(text,ui,nodes[at],info[at].promoted);
        if at == focus { text.append(" <- focus"); }
        text.push('\n');
        if first[at+1] >= 0 { at = first[at+1]; depth += 1; }
        else {
            while at >= 0 && next[at] < 0 { at = nodes[at].parent; depth -= 1; }
            if at >= 0 { at = next[at]; }
        }
    }
    if packet[HDR_SHOW_CAPTIONS] != 0.0 {
        var captions: u8[>..] = [];
        if active_captions(svcs,captions) > 0 {
            text.append("  Status \"Captions\" value=");
            json::format_string(text,captions);
            text.append(" live=polite\n");
        }
    }
    if graft {
        text.append("  GenericContainer (the dev tools)");
        if focus == -2 { text.append(" <- focus"); }
        text.push('\n');
    }
    if text[..] == d.last[..] { return; }
    if !append_file(d.file,str("frame ",frame,"\n",text,"\n")) {
        write_stderr(str("PEN_A11Y_DUMP: could not append to ",d.file,"\n"));
        d.file.clear();
    }
    d.last.clear();
    d.last.append(text);
}

// Publish a single immutable picture. Atomic replacement prevents the
// accessibility process from observing mixed game and console frames.
fn access_publish(d: TreeDump&,svcs: const HostServices&,packet: const f32[:],layout: const PacketLayout&,
                  tools: const f32[:],overlay: const PacketLayout&,running: bool,w: i64,h: i64) {
    var captions: u8[>..] = [];
    if packet[HDR_SHOW_CAPTIONS] != 0.0 { let _ = active_captions(svcs,captions); }
    let ui = packet[layout.ui_start..layout.services_start];
    let length = if running && overlay.ui_count > 0 { overlay.services_start-overlay.ui_start } else { 0 };
    var bytes: u8[>..] = [];
    binary::write_u32le(bytes,d.generation+1);
    binary::write_u32le(bytes,w as u32);
    binary::write_u32le(bytes,h as u32);
    binary::write_u32le(bytes,d.title.len as u32);
    binary::write_u32le(bytes,captions.len as u32);
    binary::write_u32le(bytes,ui.len as u32);
    binary::write_u32le(bytes,length as u32);
    bytes.append(d.title);
    bytes.append(captions);
    for v in ui { binary::write_f32le(bytes,v); }
    if length > 0 {
        for v in tools[overlay.ui_start..overlay.services_start] { binary::write_f32le(bytes,v); }
    }
    if bytes[4..] == d.snapshot[..] { return; }
    if d.window_active {
        send_word(WINDOW_ACCESS_TREE);
        send_word(bytes.len as u32);
        write_stdout(bytes);
        flush_stdout();
    }
    if d.bus_active && !write_file_atomic(str(d.dir,"/tree"),bytes) {
        write_stderr("pen: cannot publish the accessibility tree\n");
        d.bus_active = false;
        d.dir.clear();
        return;
    }
    d.snapshot.clear();
    d.snapshot.append(bytes[4..]);
    d.generation += 1;
}

// No guest borrows or guest memory addresses cross the device boundary.
fn access_input(d: TreeDump&,events: EventRecord[>..]&,console: EventRecord[>..]&,running: bool,replay: bool) {
    // While the system has no client, skip copying the UI and polling
    // individual actions. Only the native device talks to the session bus.
    let now = clock_ns();
    if now >= d.next_status {
        d.next_status = now + 100000000;
        let active = !file_exists(str(d.dir,"/standby"));
        // The entire disconnect can fit between polls. The device removes
        // the old tree before activation, even if its contents are identical.
        if active && (!d.bus_active || !file_exists(str(d.dir,"/tree"))) { d.snapshot.clear(); }
        d.bus_active = active;
    }
    if !d.bus_active { return; }
    for _ in 128 {
        let path = str(d.dir,"/action-",d.consumed);
        var data: u8[>..] = [];
        if !read_file(path,data) { return; }
        let _ = delete_file(path);
        d.consumed += 1;
        if data.len != 12 { continue; }
        let key = binary::u32le(data,0) as i64;
        let action = binary::u32le(data,4) as i64;
        let value = binary::f32_of_bits(binary::u32le(data,8));
        if key < ACCESS_GAME || key > ACCESS_TOOLS+MAX_UI_ID || action >= UI_ACTION_COUNT || !is_finite_f32(value) { continue; }
        let id = key-(if key >= ACCESS_TOOLS { ACCESS_TOOLS } else { ACCESS_GAME });
        let event = ev_make(EV_UI_ACTION,action as f32,id as f32,value,0.0);
        if key >= ACCESS_TOOLS {
            if running { console.push(event); }
        } else if !replay { events.push(event); }
    }
}

// Keep device notices out of the game, recordings and network packets.
fn access_window_input(d:TreeDump&,events:EventRecord[>..]&,console:EventRecord[>..]&,running:bool,replay:bool) {
    var n:i64 = 0;
    for i in events.len {
        let e = events[i];
        if e.a == WINDOW_ACCESS_ACTION as f32 {
            if e.b == -1.0 {
                d.window_active = true;
                d.snapshot.clear();
                continue;
            }
            let action = ev_make(EV_UI_ACTION,e.b,e.c,e.d,0.0);
            if e.e != 0.0 {
                if running { console.push(action); }
            } else if !replay { events[n] = action; n += 1; }
        } else { events[n] = e; n += 1; }
    }
    if n < events.len { events.resize(n,ev_make(0,0.0,0.0,0.0,0.0)); }
}
