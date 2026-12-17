// Client for the game's numeric DEVTOOLS service. The network framing
// is a count of little-endian lanes, the same as a recording vector.
import std;
import os;
import binary;
import packets;
import protocol;
import recording;
import math_ext;
import script;
import launcher;
import link_io;
import socket_stream;

fn remote_number(out: u8[>..]&,v: f32) {
    if v >= -16777216.0 && v <= 16777216.0 && ((v as! i64) as f32) == v {
        format(out,v as! i64);
    } else { format(out,v); }
}

fn remote_describe(op: i64,reply: const f32[:],out: u8[>..]&) -> bool {
    let v = reply[4..];
    let status,ok = whole_nonneg(reply[1]);
    if !ok || status >= SERVICE_STATUS_COUNT { return false; }
    if status != SERVICE_STATUS_OK {
        out.append(SERVICE_STATUS_NAMES[status]);
        if v.len > 0 { out.append(": "); codepoints_to_utf8(v,out); }
    } else if op == DEVTOOLS_OP_FRAME {
        for i in min(v.len,DEVTOOLS_FRAME_COUNT) {
            if i > 0 { out.push('\n'); }
            out.append(DEVTOOLS_FRAME_NAMES[i]); out.push(' '); remote_number(out,v[i]);
        }
    } else if op == DEVTOOLS_OP_LOG {
        var i: i64 = 0;
        while i+3 <= v.len {
            let count,valid = whole_nonneg(v[i+2]);
            if !valid || count > v.len-i-3 { return false; }
            if i > 0 { out.push('\n'); }
            if v[i+1] > 0.5 { out.append("error: "); }
            codepoints_to_utf8(v[i+3..i+3+count],out);
            i += 3+count;
        }
        if i != v.len { return false; }
    } else if op == DEVTOOLS_OP_GPU || op == DEVTOOLS_OP_PRESETS {
        codepoints_to_utf8(v,out);
    } else {
        out.append("ok "); remote_number(out,reply[2]);
        if v.len > 0 { out.push(':'); }
        for lane in v { out.push(' '); remote_number(out,lane); }
    }
    return true;
}

fn remote_exchange(link: Transfer&,lanes: const f32[:],reply: f32[>..]&) -> bool {
    var bytes: u8[>..] = [];
    rec_put_lanes(bytes,lanes);
    if !transfer_send(link.pipe,bytes) || !transfer_read(link,4,bytes) { return false; }
    let count = binary::u32le(bytes,0) as i64;
    if count < 4 || count > MAX_SERVICE_DATA+4 || !transfer_read(link,count*4,bytes) { return false; }
    reply.clear();
    for i in count { reply.push(binary::f32_of_bits(binary::u32le(bytes,i*4))); }
    return all_f32_finite(reply) && reply[0] == lanes[0] && reply[3] == (count-4) as f32;
}

fn remote_command() -> i64 {
    var address: u8[>..] = [];
    var operation: u8[>..] = [];
    var text: u8[>..] = [];
    var follow = false;
    var request: f32[>..] = [];
    request.resize(8,0.0);
    var n: i64 = 3;
    var i: i64 = 2;
    while i < arg_count() {
        var word: u8[>..] = [];
        arg(i,word); i += 1;
        if word[..] == "--help" || word[..] == "-h" {
            print("pen remote ADDRESS [OPERATION [A [B [C [D]]]]] [--text STRING] [--follow]");
            return 0;
        }
        if word[..] == "--follow" { follow = true; continue; }
        if word[..] == "--text" {
            if i >= arg_count() { write_stderr("expected --text STRING\n"); return 2; }
            arg(i,text); i += 1;
        } else if address.len == 0 { address.append(word); }
        else if operation.len == 0 { operation.append(word); }
        else {
            let number,valid = parse_f64_simple(word);
            if !valid || n >= 7 || !is_finite_f32(number as f32) {
                write_stderr("expected up to four finite numbers\n"); return 2;
            }
            request[n] = number as f32; n += 1;
        }
    }
    if address.len == 0 { write_stderr("pen remote needs an address\n"); return 2; }
    if !contains(address,':') { address.append(":7812"); }
    if operation.len == 0 { operation.append("frame"); }
    var op: i64 = -1;
    for name,index in DEVTOOLS_OP_NAMES { if operation[..] == name { op = index; break; } }
    if op < 0 { write_stderr(str("unknown dev tools operation ",operation,"\n")); return 2; }
    if follow && op != DEVTOOLS_OP_LOG { write_stderr("only the log can be followed\n"); return 2; }
    request[0] = 1.0; request[1] = SERVICE_DEVTOOLS as f32; request[2] = op as f32;
    if !follow { utf8_to_codepoints(text,request); }
    if request.len > MAX_SERVICE_DATA+8 { write_stderr("dev tools text too long\n"); return 2; }
    request[7] = (request.len-8) as f32;
    var link = Transfer {timeout_ns: 10000000000};
    var spec: u8[>..] = [];
    if !env("PEN_LINK_PIPE",link.pipe) || !stream_address(address,spec) ||
       link_call(link.pipe,LINK_CONNECT,spec) != 0 {
        write_stderr(str("cannot connect to dev tools at ",address,"\n")); return 1;
    }
    finish_launch();
    var reply: f32[>..] = [];
    var out: u8[>..] = [];
    while true {
        out.clear();
        if !remote_exchange(link,request,reply) || !remote_describe(op,reply,out) {
            write_stderr("missing or invalid dev tools reply\n"); return 1;
        }
        if !follow || out.len > 0 { out.push('\n'); write_stdout(out); flush_stdout(); }
        if reply[1] != 0.0 { return 1; }
        if !follow { return 0; }
        request[0] += 1.0; request[3] = reply[2];
        sleep_ms(250);
    }
    return 0;
}
