// Relay state lives in the same Wasm64 host as the other Pen commands.
// The device handles only connection lifetimes and partial socket I/O.
import std;
import os;
import binary;
import socket_stream;
import window_wire;
import relay_broker;
import websocket;
import pending_frames;

const RELAY_PAGE: i64 = 65536;

fn relay_control(id: i64,opcode: u8,body: const u8[:],replies: u8[>..]&) {
    var wire: u8[>..] = [];
    ws_header(wire,opcode,body.len);
    wire.append(body);
    relay_send(id,wire,replies);
}

fn relay_ws(b: RelayBroker&,parts: PendingFrames&,id: i64,flags: u8,body: const u8[:],replies: u8[>..]&) -> bool {
    let opcode = flags&15;
    let final = flags >= 128;
    let normal: u8[2] = [3,232];
    let unsupported: u8[2] = [3,235];
    if opcode == 8 {
        if body.len >= 2 { relay_control(id,8,body[..2],replies); }
        else { relay_control(id,8,normal,replies); }
        return false;
    }
    if opcode == 9 { relay_control(id,10,body,replies); return true; }
    if opcode == 10 { return true; }
    if opcode != 0 && opcode != 2 { relay_control(id,8,unsupported,replies); return false; }
    let pending = parts.slots[id];
    if (pending.page >= 0) != (opcode == 0) || pending.size+body.len > RELAY_LIMIT { return false; }
    if !final { pending_append(parts,id,body); return true; }
    if opcode == 2 { return relay_packet(b,id,body,replies); }
    var whole: u8[>..] = [];
    pending_load(parts,id,whole);
    whole.append(body);
    return relay_packet(b,id,whole,replies);
}

fn relay_detect(b: RelayBroker&,id: i64,data: const u8[:],replies: u8[>..]&) -> i64 {
    if data.len < 4 { return 0; }
    if data[..4] == "PENR" { b.members[id].mode = RELAY_TCP; return 4; }
    if data[..4] != "GET " { return -1; }
    for i in 4..min(data.len,8192)+1 {
        if data[i-4..i] != "\r\n\r\n" { continue; }
        var response: u8[>..] = [];
        if !ws_upgrade(data[..i],response) { return -1; }
        relay_send(id,response,replies);
        b.members[id].mode = RELAY_WS;
        return i;
    }
    if data.len >= 8192 { return -1; }
    return 0;
}

fn relay_read(b: RelayBroker&,parts: PendingFrames&,id: i64,data: u8[:],replies: u8[>..]&) -> i64 {
    var at: i64 = 0;
    if b.members[id].mode == 0 {
        at = relay_detect(b,id,data,replies);
        if at <= 0 { return at; }
        stream_control(id,STREAM_OPEN,replies);
    }
    for _ in 64 {
        if data.len-at < 2 { return at; }
        if b.members[id].mode == RELAY_TCP {
            let n = binary::u16le(data,at) as i64;
            if n == 0 || n > RELAY_LIMIT { return -1; }
            if at+2+n > data.len { return at; }
            if !relay_packet(b,id,data[at+2..at+2+n],replies) { return -1; }
            at += 2+n;
        } else {
            let size,start = ws_frame(data[at..],RELAY_LIMIT);
            if size < 0 {
                let error: u8[2] = [3,234];
                relay_control(id,8,error,replies);
                return -1;
            }
            if size == 0 { return at; }
            if !relay_ws(b,parts,id,data[at],data[at+start..at+size],replies) { return -1; }
            at += size;
        }
        if replies.len >= 65536 { write_stdout(replies); replies.clear(); }
    }
    if at < data.len { stream_control(id,STREAM_AGAIN,replies); }
    return at;
}

fn relay_loop() {
    var b = RelayBroker {};
    b.members.resize(STREAM_CLIENTS,RelayMember {});
    var raw = PendingFrames {};
    var parts = PendingFrames {};
    raw.slots.resize(STREAM_CLIENTS,PendingFrame {});
    parts.slots.resize(STREAM_CLIENTS,PendingFrame {});
    var data: u8[>..] = [];
    var replies: u8[>..] = [];
    while read_exact(data,8) {
        let id = binary::u32le(data,0) as i64;
        let size = binary::u32le(data,4);
        if id >= STREAM_CLIENTS { return; }
        replies.clear();
        if size == STREAM_OPEN || size == 0 {
            relay_leave(b,id);
            b.members[id] = RelayMember {};
            pending_drop(raw,id);
            pending_drop(parts,id);
        } else {
            data.clear();
            pending_load(raw,id,data);
            if size != STREAM_AGAIN && (size > 8192 || !read_until_size(data,data.len+size)) { return; }
            let at = relay_read(b,parts,id,data,replies);
            if at < 0 || data.len-at > RELAY_PAGE {
                relay_leave(b,id);
                relay_send(id,"",replies);
            } else if at < data.len { pending_append(raw,id,data[at..]); }
        }
        write_stdout(replies);
        send_word(STREAM_END);
    }
}

fn relay_command() -> i64 {
    var address: u8[>..] = [];
    var option: u8[>..] = [];
    if arg_count() == 2 { address.append("0.0.0.0:7813"); }
    else {
        arg(2,option);
        if option[..] == "-h" || option[..] == "--help" { print("pen relay [--listen ADDRESS:PORT]"); return 0; }
        if arg_count() != 4 || option[..] != "--listen" {
            write_stderr("usage: pen relay [--listen ADDRESS:PORT]\n"); return 2;
        }
        arg(3,address);
    }
    if !stream_bind(address,"relay: listening for TCP and WebSocket netplay peers on ") {
        write_stderr(str("cannot listen on ",address,"\n")); return 1;
    }
    relay_loop();
    return 0;
}
