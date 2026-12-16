// The browser conformance entry points share the player's guest session,
// saved-state codec, frame validator and service dispatcher. Byte views are
// valid only for the duration of a call into the browser.
import engine from "../platform/web";
import std;
import os;
import binary;
import packets;
import guest;
import wasm_vm;
import wasm_dec;
import protocol;
import services;
import browser_saves;
import sha256;

extern fn check_mode() -> i32 = "pen_check_mode";
extern fn check_length(index: i32) -> i32 = "pen_check_length";
extern fn check_read(index: i32, data: u8[:]) = "pen_check_read";
extern fn check_input(index: i32, data: f32[:]) = "pen_check_input";
extern fn check_write(kind: i32, data: const u8[:]) = "pen_check_write";

fn check_blob(index: i32, data: u8[>..]&) -> bool {
    let count = check_length(index) as i64;
    if count < 0 || count > 268435456 { return false; }
    data.resize(count,0);
    check_read(index,data);
    return true;
}

fn read_lanes(index: i32, n: i64, data: f32[>..]&) -> bool {
    if n < 0 || n%4 != 0 || n > 268435456 { return false; }
    data.resize(n/4,0.0);
    check_input(index,data);
    return true;
}

// The unmodified input packets from pen packets include all the live
// service replies. No rendering, asset loads or new answers occur here.
fn replay_packets(s: PenSession&, code: WasmModule&, vm: WasmVm&) -> bool {
    var game: u8[>..] = [];
    var scene: u8[>..] = [];
    if !check_blob(0,game) || !check_blob(1,scene) { return false; }
    if !session_start(s,code,vm,game) { return false; }
    var input: f32[>..] = [];
    var result: f32[>..] = [];
    if !session_request(s,code,vm,OP_CREATE,input,result) { return false; }
    session_accept(s);
    var err: u8[>..] = [];
    let schema,valid = decode_save_file(scene,input,err);
    if valid && schema == s.schema {
        if !session_request(s,code,vm,OP_LOAD_SCENE,input,result) { return false; }
        session_accept(s);
    }
    var i: i32 = 2;
    loop {
        let n = check_length(i);
        if n == -1 { break; }
        if !read_lanes(i,n,input) || !session_request(s,code,vm,OP_FRAME,input,result) { return false; }
        session_accept(s);
        check_write(1,bytes_of(result));
        i += 1;
    }
    input.clear();
    if !session_request(s,code,vm,OP_SNAPSHOT,input,result) { return false; }
    session_accept(s);
    var snapshot: u8[>..] = [];
    encode_save_file(s.schema,result,snapshot);
    check_write(2,snapshot);
    return true;
}

export fn inspect_packet(schema: u32) -> i32 {
    var raw: u8[>..] = [];
    var cat = Catalog {};
    var err: u8[>..] = [];
    var packet: f32[>..] = [];
    if !check_blob(0,raw) || !decode_catalog(raw,cat,err) || !read_lanes(1,check_length(1),packet) {
        check_write(0,err);
        return 0;
    }
    let layout = validate_render_packet(packet,schema,cat,err);
    if !layout.valid { check_write(0,err); }
    return 1;
}

// Identical fixtures and event encoding to pen-runtime's simulation
// conformance check. Integer identifiers are hashed as u32, values as f32.
export fn inspect_services() -> i32 {
    var host = HostServices {};
    var cat = Catalog {};
    let hills: f32[8] = [0.08,2.5,2.0,0.5,0.0,-8.0,-8.0,1.0];
    let points: f32[15] = [0.03,10.0,2.1,0.45,1.0,0.0,0.0,-3.25,7.5,12345.678,-98765.4,0.5,0.25,-1000.0,1000.0];
    services_answer_one(host,ServiceReqEntry {1,SERVICE_NOISE,NOISE_OP_HEIGHTFIELD,17.0,17.0,2024.0,5.0,0,hills.len},hills,cat);
    services_answer_one(host,ServiceReqEntry {2,SERVICE_NOISE,NOISE_OP_SAMPLE,0.0,0.0,99.0,7.0,0,points.len},points,cat);
    var digest = fnv1a_init();
    var count: i64 = 0;
    for event in host.pending_answers {
        if event.a == EV_SERVICE_ANSWER as f32 {
            count += 1;
            digest = fnv1a_word(digest,0);
            digest = fnv1a_word(digest,event.c as u32);
            digest = fnv1a_word(digest,event.b as u32);
            digest = fnv1a_lane(digest,event.d);
            digest = fnv1a_word(digest,event.e as u32);
        } else if event.a == EV_SERVICE_DATA as f32 {
            digest = fnv1a_word(digest,1);
            digest = fnv1a_word(digest,event.b as u32);
            digest = fnv1a_lane(digest,event.c);
            digest = fnv1a_lane(digest,event.d);
            digest = fnv1a_lane(digest,event.e);
        } else { return 0; }
    }
    var report: u8[>..] = [];
    format(report,"simulation services: ",count," answers in ",host.pending_answers.len," events, digest 0x");
    append_hex_u64(report,digest);
    check_write(0,report);
    return if count == 2 && digest == 0x25b29823ddf7d625 { 1 } else { 0 };
}

fn check_platform() -> bool {
    let state: f32[3] = [1.0,-2.5,3.0];
    var saved: f32[>..] = [];
    if !write_page_save("pen.qualification",5,state) || !read_page_save("pen.qualification",5,saved) ||
        saved[..] != state[..] { return false; }
    var host = HostServices {};
    var cat = Catalog {};
    let grid: f32[6] = [0.0,0.0,1.0,0.0,0.0,0.0];
    services_answer_one(host,ServiceReqEntry {1,SERVICE_PATHFINDING,0,3.0,2.0,0.0,5.0,0,grid.len},grid,cat);
    var empty: f32[>..] = [];
    services_answer_one(host,ServiceReqEntry {2,SERVICE_STEAM,0,0.0,0.0,0.0,0.0,0,0},empty,cat);
    services_answer_one(host,ServiceReqEntry {3,999,0,0.0,0.0,0.0,0.0,0,0},empty,cat);
    let status: i64[3] = [SERVICE_STATUS_UNKNOWN,SERVICE_STATUS_UNAVAILABLE,SERVICE_STATUS_UNKNOWN];
    if host.pending_answers.len != status.len { return false; }
    for i in status.len {
        let e = host.pending_answers[i];
        if e.a != EV_SERVICE_ANSWER as f32 || e.b != status[i] as f32 || e.c != (i+1) as f32 { return false; }
    }
    return inspect_services() == 1;
}

fn main() {
    let mode = check_mode();
    if mode == 1 {
        var s = PenSession {web_slot:1};
        var code = WasmModule {};
        var vm = WasmVm {};
        let ok = replay_packets(s,code,vm);
        if !ok { check_write(0,s.err); }
        if s.alive && !session_stop(s,code,vm) { check_write(0,s.err); return; }
        if ok { check_write(3,""); }
    } else if mode == 2 && check_platform() {
        check_write(3,"");
    }
}
