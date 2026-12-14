// RFC 6455 server framing. Network byte order applies to WebSocket
// headers, while the Pen datagrams they carry remain little endian.
import std;
import binary;
import text_util;

const WS_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn ws_rotate(v: u32,n: u32) -> u32 { return (v<<n)|(v>>(32-n)); }

// The opening handshake hashes exactly 24 bytes of base64 and the
// 36-byte WebSocket GUID. Padding makes exactly two SHA-1 blocks.
fn ws_accept(key: const u8[:],out: u8[>..]&) {
    var data = str(key,"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    data.push(128); data.resize(120,0);
    binary::write_u64be(data,480);
    var h: u32[5] = [0x67452301,0xefcdab89,0x98badcfe,0x10325476,0xc3d2e1f0];
    for chunk in 2 {
        var w: u32[80] = [0;80];
        for i in 16 { w[i] = binary::u32be(data,64*chunk+4*i); }
        for i in 16..80 { w[i] = ws_rotate(w[i-3]^w[i-8]^w[i-14]^w[i-16],1); }
        var a = h[0]; var b = h[1]; var c = h[2]; var d = h[3]; var e = h[4];
        for i in 80 {
            let k: u32 = if i < 20 { 0x5a827999 } else if i < 40 { 0x6ed9eba1 }
                         else if i < 60 { 0x8f1bbcdc } else { 0xca62c1d6 };
            var f = b^c^d;
            if i < 20 { f = (b&c)|((~b)&d); }
            else if i >= 40 && i < 60 { f = (b&c)|(b&d)|(c&d); }
            let next = ws_rotate(a,5)+f+e+w[i]+k;
            e = d; d = c; c = ws_rotate(b,30); b = a; a = next;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
    }
    var digest: u8[>..] = [];
    for v in h { binary::write_u32be(digest,v); }
    ws_base64(digest,out);
}

fn ws_base64(data: const u8[:],out: u8[>..]&) {
    var i: i64 = 0;
    while i < data.len {
        var word = (data[i] as i64)<<16;
        if i+1 < data.len { word |= (data[i+1] as i64)<<8; }
        if i+2 < data.len { word |= data[i+2] as i64; }
        for j in 4 {
            if i+j > data.len { out.push('='); }
            else { out.push(WS_ALPHABET[(word>>(18-j*6))&63]); }
        }
        i += 3;
    }
}

fn ws_key(text: const u8[:]) -> bool {
    if text.len != 24 || !ends_with(text,"==") { return false; }
    for c in text[..22] {
        if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/' { continue; }
        return false;
    }
    return true;
}

fn ws_upgrade(header: const u8[:],out: u8[>..]&) -> bool {
    var upgrade = false; var connection = false; var version = false;
    var key: u8[>..] = [];
    var at: i64 = 0;
    for c,i in header {
        if c != '\n' { continue; }
        let line = trim(header[at..i]);
        if at == 0 {
            if !starts_with(line,"GET ") || !ends_with(line," HTTP/1.1") || line.len <= 13 { return false; }
            for b in line[4..line.len-9] { if b <= 32 { return false; } }
        } else {
            for b,j in line {
                if b != ':' { continue; }
                let name = trim(line[..j]); let value = trim(line[j+1..]);
                if str_eq_ci(name,"upgrade") && str_eq_ci(value,"websocket") { upgrade = true; }
                if str_eq_ci(name,"connection") {
                    var first: i64 = 0;
                    for k in value.len+1 {
                        if k == value.len || value[k] == ',' {
                            if str_eq_ci(trim(value[first..k]),"upgrade") { connection = true; }
                            first = k+1;
                        }
                    }
                }
                if str_eq_ci(name,"sec-websocket-version") && value == "13" { version = true; }
                if str_eq_ci(name,"sec-websocket-key") && ws_key(value) { key.clear(); key.append(value); }
                break;
            }
        }
        at = i+1;
    }
    if !upgrade || !connection || !version || key.len == 0 { return false; }
    out.append("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
    ws_accept(key,out);
    out.append("\r\n\r\n");
    return true;
}

fn ws_header(out: u8[>..]&,opcode: u8,n: i64) {
    out.push(128|opcode);
    if n < 126 { out.push(n as u8); }
    else if n < 65536 { out.push(126); binary::write_u16be(out,n as u16); }
    else { out.push(127); binary::write_u64be(out,n as u64); }
}

// A negative length indicates an invalid header, zero needs more input.
// Only complete frames are unmasked, so partial reads can be retried.
fn ws_frame(data: u8[:],limit: i64) -> i64,i64 {
    if data.len < 2 { return 0,0; }
    let control = (data[0]&8) != 0;
    if (data[0]&112) != 0 || data[1] < 128 || (control && data[0] < 128) { return -1,0; }
    var len = (data[1]&127) as i64;
    var start: i64 = 6;
    if len == 127 { return -1,0; } // the relay caps frames below 64 KiB
    if len == 126 {
        if control { return -1,0; }
        if data.len < 4 { return 0,0; }
        len = binary::u16be(data,2) as i64;
        if len < 126 { return -1,0; }
        start = 8;
    }
    if len > limit { return -1,0; }
    if data.len < start+len { return 0,0; }
    for i in len { data[start+i] ^= data[start-4+i%4]; }
    return start+len,start;
}
