// Framed byte streams between the command and its socket device. No
// guest receives a socket or device handle.
import std;
import os;
import binary;
import window_wire;
import launcher;

const STREAM_LISTEN: u32 = 65537;
const STREAM_OPEN: u32 = 0xffffffff;
const STREAM_AGAIN: u32 = 0xfffffffe;
const STREAM_END: u32 = 0xffffffff;
const STREAM_CLIENTS: i64 = 1024;
const STREAM_PENDING: i64 = 262144;

fn stream_control(id: i64,code: u32,out: u8[>..]&) {
    binary::write_u32le(out,id as u32);
    binary::write_u32le(out,code);
}

fn stream_address(address: const u8[:],buf: u8[>..]&) -> bool {
    var split = address.len;
    while split > 0 && address[split-1] != ':' { split -= 1; }
    if split < 2 || split >= address.len { return false; }
    let port,ok = parse_int(address[split..]);
    if !ok || port < 0 || port > 65535 { return false; }
    for c in address[split..] { if c < '0' || c > '9' { return false; } }
    let host = address[..split-1];
    let ipv6 = host.len >= 4 && host[0] == '[' && host[host.len-1] == ']';
    if host.len > 47 { return false; }
    buf.clear();
    if ipv6 { buf.append(host[1..host.len-1]); }
    else if host == "localhost" { buf.append("127.0.0.1"); }
    else { buf.append(host); }
    buf.resize(48,0);
    binary::write_u32le(buf,port as u32);
    binary::write_u32le(buf,if ipv6 { 10 } else { 2 });
    return true;
}

fn stream_bind(address: const u8[:],message: const u8[:]) -> bool {
    var buf: u8[>..] = [];
    if !stream_address(address,buf) { return false; }
    var end = address.len;
    while end > 0 && address[end-1] != ':' { end -= 1; }
    let host = address[..end-1];
    var marker: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",marker) || marker[..] != "1" { return false; }
    finish_launch();
    send_word(STREAM_LISTEN);
    write_stdout(buf); flush_stdout();
    if !read_exact(buf,4) { return false; }
    let bound = binary::u32le(buf,0);
    if bound == 0 { return false; }
    write_stderr(str(message,host,":",bound,"\n"));
    return true;
}

// The player can already be using stdout for a display device. Requests
// use their own FIFO and the caller waits for each reply on stdin.
const LINK_CONNECT: u32 = 1;
const LINK_SEND: u32 = 2;
const LINK_RECV: u32 = 3;
const LINK_SERVE: u32 = 4;
const LINK_UDP: u32 = 5;
const LINK_TURN: u32 = 6;
const LINK_TRY_READ: u32 = 7;
const LINK_BIND: u32 = 8;
const LINK_ACCEPT: u32 = 9;
const LINK_CLOSE: u32 = 10;
const STREAM_STOP: u32 = 0xfffffffd;
const LINK_FAILED: u32 = 0xffffffff;

fn link_call(pipe: const u8[:],op: u32,bytes: const u8[:]) -> u32 {
    var request: u8[>..] = [];
    stream_control(op as i64,bytes.len as u32,request);
    request.append(bytes);
    if !write_file(pipe,request) || !read_exact(request,4) { return LINK_FAILED; }
    return binary::u32le(request,0);
}

fn stream_tick(pipe: const u8[:],wire: u8[>..]&,events: u8[>..]&,stop: bool) -> bool {
    binary::write_u32le(wire,if stop { STREAM_STOP } else { STREAM_END });
    if !write_file(pipe,wire) { return false; }
    wire.clear();
    if !read_exact(events,4) { return false; }
    let n = binary::u32le(events,0);
    if n > 9*1024*1024 || !read_exact(events,n as i64) { return false; }
    return true;
}
