// A stream reuses the recording's numeric input, saved states and edit
// history. Each Start replaces the timeline, including on a rewind.
import std;
import os;
import binary;
import packets;
import recording;
import socket_stream;
import websocket;
import text_util;
import window_wire;

const STREAM_MESSAGE: i64 = 32*1024*1024;

root struct Watch {
    pipe: u8[>..] = [],
    wire: u8[>..] = [],
    at: i64 = 0,
    body: u8[>..] = [],
    fragmented: bool = false,
    next: u64 = 0,
    cursor: i64 = 0,
    started: bool = false,
    played: bool = false,
    ended: bool = false,
}

fn watch_read(w: Watch&,deadline: i64) -> bool {
    if w.at > 0 {
        for i in w.wire.len-w.at { w.wire[i] = w.wire[i+w.at]; }
        w.wire.resize(w.wire.len-w.at,0);
        w.at = 0;
    }
    while deadline == 0 || clock_ns() < deadline {
        let n = link_call(w.pipe,LINK_RECV,"");
        if n > 65536 { return false; }
        if n != 0 { return read_until_size(w.wire,w.wire.len+n); }
    }
    return false;
}

fn watch_connect(w: Watch&,address: const u8[:]) -> bool {
    if !env("PEN_LINK_PIPE",w.pipe) || w.pipe.len == 0 { return false; }
    var i: i64 = if starts_with(address,"ws://") { 5 } else { 0 };
    var end = i;
    for c in address { if c <= 32 || c == 127 { return false; } }
    while end < address.len && address[end] != '/' { end += 1; }
    let host = address[i..end];
    let path = if end == address.len { "/" } else { address[end..] };
    var spec: u8[>..] = [];
    if !stream_address(host,spec) { return false; }
    let deadline = clock_ns()+30000000000;
    while link_call(w.pipe,LINK_CONNECT,spec) != 0 {
        if clock_ns() >= deadline { return false; }
        sleep_ms(100);
    }
    var nonce: u8[>..] = [];
    binary::write_u64le(nonce,random_seed());
    binary::write_u64le(nonce,random_seed());
    var key: u8[>..] = [];
    ws_base64(nonce,key);
    let request = str("GET ",path," HTTP/1.1\r\nHost: ",host,"\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
                      "Sec-WebSocket-Key: ",key,"\r\nSec-WebSocket-Version: 13\r\n\r\n");
    if request.len > 16384 || link_call(w.pipe,LINK_SEND,request) != 0 { return false; }
    var expected: u8[>..] = [];
    ws_accept(key,expected);
    var first: i64 = 0;
    var accepted = false;
    i = 0;
    while i < 16384 {
        if i >= w.wire.len && !watch_read(w,deadline) { return false; }
        i += 1;
        if w.wire[i-1] != '\n' { continue; }
        let line = trim(w.wire[first..i]);
        if first == 0 {
            if !starts_with(line,"HTTP/1.1 101 ") && line != "HTTP/1.1 101" { return false; }
        } else if line.len == 0 { w.at = i; return accepted; }
        else {
            for c,j in line {
                if c != ':' { continue; }
                if str_eq_ci(line[..j],"sec-websocket-accept") { accepted = trim(line[j+1..]) == expected[..]; }
                break;
            }
        }
        first = i;
    }
    return false;
}

fn watch_pong(w: const Watch&,body: const u8[:]) -> bool {
    var wire: u8[>..] = [138,128|(body.len as u8)];
    binary::write_u32le(wire,random_seed() as! u32);
    for c,i in body { wire.push(c^wire[2+i%4]); }
    return link_call(w.pipe,LINK_SEND,wire) == 0;
}

fn watch_bytes(w: Watch&,size: i64,deadline: i64) -> bool {
    while w.wire.len-w.at < size {
        if !watch_read(w,deadline) { return false; }
    }
    return true;
}

fn watch_message(w: Watch&) -> bool {
    let deadline = if w.started { 0 } else { clock_ns()+30000000000 };
    w.body.clear();
    while true {
        if !watch_bytes(w,2,deadline) { return false; }
        let flags = w.wire[w.at];
        let op = flags&15;
        let final = flags >= 128;
        var n = w.wire[w.at+1] as i64;
        w.at += 2;
        if (flags&112) != 0 || n >= 128 || ((op&8) != 0 && (!final || n > 125)) { return false; }
        if n == 126 {
            if !watch_bytes(w,2,deadline) { return false; }
            n = binary::u16be(w.wire,w.at) as i64; w.at += 2;
            if n < 126 { return false; }
        } else if n == 127 {
            if !watch_bytes(w,8,deadline) { return false; }
            let size = binary::u64be(w.wire,w.at); w.at += 8;
            if size < 65536 || size > (STREAM_MESSAGE as u64) { return false; }
            n = size as i64;
        }
        if !watch_bytes(w,n,deadline) { return false; }
        let body = w.wire[w.at..w.at+n];
        if op == 9 {
            if !watch_pong(w,body) { return false; }
        } else if op == 10 {
            // Unsolicited pong.
        } else {
            if op != (if w.fragmented { 0 } else { 2 }) || w.body.len+n > STREAM_MESSAGE { return false; }
            w.body.append(body);
            w.fragmented = !final;
            if final { w.at += n; return true; }
        }
        w.at += n;
    }
    return false;
}

fn watch_start(data: const u8[:],rec: RecordingData&,schema: i64) -> bool {
    if data.len < 10 || data[..4] != "PNET" || data[4] != 1 || data[5] != 3 ||
       binary::u32le(data,6) != schema { return false; }
    rec_truncate(rec,0);
    rec.schema = schema;
    rec.start_state.clear();
    var pos: i64 = 10;
    let _,ok = rec_read_lanes(data,pos,MAX_STATE_FLOATS,rec.start_state);
    if !ok || data.len-pos < 8 { return false; }
    rec.scene_header.clear();
    rec.scene_header.append(data[pos..]);
    return true; // read_edits validates the complete suffix before restore
}

fn watch_frames(data: const u8[:],rec: RecordingData&) -> bool {
    if data.len < 4 { return false; }
    let count = binary::u32le(data,0) as i64;
    if count > 600 { return false; }
    var pos: i64 = 4;
    for _ in count {
        let input = rec.inputs_pool.len;
        let n,ok = rec_read_lanes(data,pos,FRAME_HEADER_FLOATS+EVENT_FLOATS*MAX_EVENTS,rec.inputs_pool);
        if !ok || n < FRAME_HEADER_FLOATS || data.len-pos < 5 { return false; }
        let flags = data[pos]; pos += 1;
        if flags > 1 { return false; }
        let loads = binary::u32le(data,pos) as i64; pos += 4;
        let first = rec.loads.len;
        for _ in loads {
            if data.len-pos < 5 { return false; }
            let kind = data[pos];
            let schema = binary::u32le(data,pos+1);
            pos += 5;
            if kind > 1 || schema == 0 || schema > MAX_STATE_FLOATS { return false; }
            let start = rec.load_states.len;
            let size,valid = rec_read_lanes(data,pos,MAX_STATE_FLOATS,rec.load_states);
            if !valid { return false; }
            rec.loads.push(RecLoad { kind: kind as u32, schema: schema, start: start, len: size });
        }
        rec.frames.push(RecFrameSpan {input,n,flags==1,first,loads});
    }
    return pos == data.len;
}

fn watch_apply(w: Watch&,body: const u8[:],rec: RecordingData&,schema: i64) -> bool {
    if body.len < 6 || body[..4] != "PSTR" || body[4] != 1 { return false; }
    let kind = body[5];
    if kind == 3 && w.started && body.len == 6 { w.ended = true; return true; }
    if body.len < 14 { return false; }
    let position = binary::u64le(body,6);
    if kind == 1 {
        if !watch_start(body[14..],rec,schema) { return false; }
        w.started = true; w.played = false; w.cursor = 0; w.next = position;
        return true;
    }
    if kind != 2 || !w.started || position != w.next { return false; }
    let before = rec.frames.len;
    if !watch_frames(body[14..],rec) { return false; }
    w.next += (rec.frames.len-before) as u64;
    return true;
}

fn watch_receive(w: Watch&,rec: RecordingData&,schema: i64) -> bool {
    if !watch_message(w) { return false; }
    return watch_apply(w,w.body,rec,schema);
}
