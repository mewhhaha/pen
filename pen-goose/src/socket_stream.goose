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

fn stream_bind(address: const u8[:],message: const u8[:]) -> bool {
    var split = address.len;
    while split > 0 && address[split-1] != ':' { split -= 1; }
    if split < 2 || split >= address.len { return false; }
    let port,ok = parse_int(address[split..]);
    if !ok || port < 0 || port > 65535 { return false; }
    for c in address[split..] { if c < '0' || c > '9' { return false; } }
    let host = address[..split-1];
    let ipv6 = host.len >= 4 && host[0] == '[' && host[host.len-1] == ']';
    if host.len > 47 { return false; }
    var buf: u8[>..] = [];
    if ipv6 { buf.append(host[1..host.len-1]); }
    else { buf.append(host); }
    buf.resize(48,0);
    binary::write_u32le(buf,port as u32);
    binary::write_u32le(buf,if ipv6 { 10 } else { 2 });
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
