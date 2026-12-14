// Produce PSTR messages from the session's canonical input and explicit
// checkpoints. An observer never receives a live guest view.
import std;
import os;
import binary;
import recording;
import socket_stream;
import window_wire;
import websocket;
import text_util;
import spectate;

struct Viewer {
    watching: bool = false,
    joining: bool = false,
    size: i64 = 0,
    header: u8[16384] = [0;16384],
}

root struct Broadcast {
    pipe: u8[>..] = [],
    viewers: Viewer[>..] = [],
    local: bool = false,
    sent: i64 = 0,
    base: i64 = 0,
    events: u8[>..] = [],
    wire: u8[>..] = [],
}

fn broadcast_open(b: Broadcast&,address: const u8[:]) -> bool {
    if !env("PEN_LINK_PIPE",b.pipe) || b.pipe.len == 0 { return false; }
    var spec: u8[>..] = [];
    if !stream_address(address,spec) { return false; }
    let port = link_call(b.pipe,LINK_SERVE,spec);
    if port == 0 || port > 65535 { return false; }
    var split = address.len;
    while address[split-1] != ':' { split -= 1; }
    b.local = starts_with(spec,"127.") || binary::u32le(spec,52) == 10;
    write_stderr(str("streaming to viewers on ws://",address[..split],port,"\n"));
    return true;
}

fn viewer_origin(data: const u8[:]) -> bool {
    var first: i64 = 0;
    for c,i in data {
        if c != '\n' { continue; }
        let line = trim(data[first..i]);
        first = i+1;
        if line.len < 7 || !str_eq_ci(line[..7],"origin:") { continue; }
        let origin = trim(line[7..]);
        let skip = if starts_with(origin,"http://") { 7 } else if starts_with(origin,"https://") { 8 } else { 0 };
        let host = origin[skip..];
        var end = host.len;
        while end > 0 && host[end-1] >= '0' && host[end-1] <= '9' { end -= 1; }
        if end > 0 && end < host.len && host[end-1] == ':' { end -= 1; }
        else { end = host.len; }
        let name = host[..end];
        if name != "127.0.0.1" && name != "localhost" && name != "[::1]" { return false; }
    }
    return true;
}

fn viewer_receive(v: Viewer&,id: i64,data: const u8[:],local: bool,wire: u8[>..]&) -> bool {
    for c in data {
        if v.size >= v.header.len { return false; }
        v.header[v.size] = c; v.size += 1;
        if !v.watching {
            if v.size < 4 || v.header[v.size-4..v.size] != "\r\n\r\n" { continue; }
            var upgrade: u8[>..] = [];
            if (local && !viewer_origin(v.header[..v.size])) || !ws_upgrade(v.header[..v.size],upgrade) { return false; }
            stream_control(id,upgrade.len as u32,wire);
            wire.append(upgrade);
            stream_control(id,STREAM_OPEN,wire);
            v.watching = true; v.joining = true; v.size = 0;
        } else {
            let n,start = ws_frame(v.header[..v.size],125);
            if n < 0 { return false; }
            if n == 0 { continue; }
            let op = v.header[0]&15;
            if op == 9 || op == 8 {
                stream_control(id,(n-start+2) as u32,wire);
                ws_header(wire,if op == 9 { 10 } else { 8 },n-start);
                wire.append(v.header[start..n]);
            }
            if op != 9 && op != 10 { return false; }
            v.size = 0;
        }
    }
    return true;
}

fn broadcast_events(b: Broadcast&) -> bool {
    var at: i64 = 0;
    while at < b.events.len {
        if at+8 > b.events.len { return false; }
        let id = binary::u32le(b.events,at) as i64;
        let size = binary::u32le(b.events,at+4);
        at += 8;
        if id >= STREAM_CLIENTS { return false; }
        if id >= b.viewers.len { b.viewers.resize(id+1,Viewer {}); }
        if size == STREAM_OPEN || size == 0 { b.viewers[id] = Viewer {}; continue; }
        if size > 8192 || at+size > b.events.len { return false; }
        if !viewer_receive(b.viewers[id],id,b.events[at..at+size],b.local,b.wire) {
            b.viewers[id].watching = false;
            stream_control(id,0,b.wire);
        }
        at += size;
    }
    return true;
}

// The device polls once per frame. Only this call reads its response,
// so GPU and compiled guest replies can share stdin without interleaving.
fn broadcast_poll(b: Broadcast&,stop: bool) -> bool {
    binary::write_u32le(b.wire,if stop { STREAM_STOP } else { STREAM_END });
    if !write_file(b.pipe,b.wire) { return false; }
    b.wire.clear();
    if !read_exact(b.events,4) { return false; }
    let n = binary::u32le(b.events,0);
    if n > 9*1024*1024 || !read_exact(b.events,n as i64) { return false; }
    return broadcast_events(b);
}

fn broadcast_message(b: Broadcast&,id: i64,body: const u8[:]) -> bool {
    if body.len > STREAM_MESSAGE { return false; }
    let head = if body.len < 126 { 2 } else if body.len < 65536 { 4 } else { 10 };
    stream_control(id,(head+body.len) as u32,b.wire);
    ws_header(b.wire,2,body.len);
    b.wire.append(body);
    if b.wire.len >= 65536 {
        if !write_file(b.pipe,b.wire) { return false; }
        b.wire.clear();
    }
    return true;
}

fn stream_moment(rec: const RecordingData&,tl: const Timeline&,base: i64,end: i64,body: u8[>..]&) -> i64 {
    var pos: i64 = 0;
    var index = tl.moments.len-1;
    while index >= 0 && tl.moments[index].frame_idx > end { index -= 1; }
    if index >= 0 { pos = tl.moments[index].frame_idx; }
    body.append("PSTR"); body.push(1); body.push(1);
    binary::write_u64le(body,(base+pos) as u64);
    body.append("PNET"); body.push(1); body.push(3);
    rec_put_u32(body,rec.schema as u32);
    if index >= 0 {
        let m = tl.moments[index];
        rec_put_lanes(body,tl.states_pool[m.state_start..m.state_start+m.state_len]);
        body.append(tl.histories[m.edits.start..m.edits.start+m.edits.len]);
    } else {
        rec_put_lanes(body,rec.start_state);
        if rec.scene_header.len > 0 { body.append(rec.scene_header); }
        else { binary::write_u64le(body,0); }
    }
    return pos;
}

fn stream_frames(rec: const RecordingData&,base: i64,first: i64,end: i64,body: u8[>..]&) {
    body.clear();
    body.append("PSTR"); body.push(1); body.push(2);
    binary::write_u64le(body,(base+first) as u64);
    rec_put_u32(body,(end-first) as u32);
    for frame in rec.frames[first..end] {
        rec_put_lanes(body,rec.inputs_pool[frame.input_start..frame.input_start+frame.input_len]);
        body.push(if frame.restored { 1 } else { 0 });
        rec_put_u32(body,frame.load_count as u32);
        for item in rec.loads[frame.load_start..frame.load_start+frame.load_count] {
            body.push(item.kind as u8);
            rec_put_u32(body,item.schema);
            rec_put_lanes(body,rec.load_states[item.start..item.start+item.len]);
        }
    }
}

fn broadcast_advance(b: Broadcast&,rec: const RecordingData&,tl: const Timeline&,end: i64,finish: bool) -> bool {
    if !broadcast_poll(b,false) { return false; }
    var body: u8[>..] = [];
    for id in b.viewers.len {
        if !b.viewers[id].watching { continue; }
        var first = b.sent;
        if b.viewers[id].joining || end < first {
            b.viewers[id].joining = false;
            body.clear();
            first = stream_moment(rec,tl,b.base,end,body);
            if !broadcast_message(b,id,body) { return false; }
        }
        while first < end {
            let next = min(first+600,end);
            stream_frames(rec,b.base,first,next,body);
            if !broadcast_message(b,id,body) { return false; }
            first = next;
        }
        if finish {
            let ended: u8[6] = ['P','S','T','R',1,3];
            if !broadcast_message(b,id,ended) { return false; }
        }
    }
    b.sent = end;
    return !finish || broadcast_poll(b,true);
}
