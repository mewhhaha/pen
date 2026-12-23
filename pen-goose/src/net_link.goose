// Netplay endpoints and datagrams. The socket device identifies peers by
// address on UDP. On TCP, the relay assigns the sender in each envelope.
import std;
import os;
import binary;
import socket_stream;
import window_wire;
import text_util;
import json;
import json_parse;

root struct NetLink {
    me: i64 = 0,
    count: i64 = 0,
    relay: bool = false,
    pipe: u8[>..] = [],
    address: u8[>..] = [],
    join: u8[>..] = [],
    tx: u8[>..] = [],
    rx: u8[>..] = [],
    tail: u8[>..] = [],
}

fn net_sep(data: const u8[:],sep: u8) -> i64 {
    for c,i in data { if c == sep { return i; } }
    return data.len;
}

fn net_player(text: const u8[:]) -> i64 {
    let v,ok = parse_int(trim(text));
    if !ok || v < 0 || v > 32 { return -1; }
    return v;
}

fn net_relay_spec(link: NetLink&,spec: const u8[:]) -> bool {
    let slash = net_sep(spec,'/');
    let at = net_sep(spec,'@');
    if slash >= at || at == spec.len { return false; }
    link.me = net_player(spec[..slash]);
    link.count = net_player(spec[slash+1..at]);
    if link.me < 0 || link.count < 2 || link.me >= link.count { return false; }
    let rest = spec[at+1..];
    let path = net_sep(rest,'/');
    if path == rest.len || !stream_address(trim(rest[..path]),link.address) { return false; }
    let label = rest[path+1..];
    let hash = net_sep(label,'#');
    let room = trim(label[..hash]);
    if room.len == 0 || room.len > 255 { return false; }
    var token: u64 = 0;
    if hash < label.len {
        let v,ok = parse_uint(trim(label[hash+1..]));
        if !ok { return false; }
        token = v;
    }
    link.relay = true;
    link.join.append("PENR");
    binary::write_u16le(link.join,(room.len+12) as u16);
    link.join.push(1); link.join.push(link.me as u8); link.join.push(link.count as u8);
    binary::write_u64le(link.join,token);
    link.join.push(room.len as u8);
    link.join.append(room);
    return true;
}

fn net_spec(link: NetLink&,text: const u8[:]) -> bool {
    if starts_with(text,"relay:") { return net_relay_spec(link,text[6..]); }
    let colon = net_sep(text,':');
    if colon == text.len { return false; }
    link.me = net_player(text[..colon]);
    if link.me < 0 || link.me >= 32 { return false; }
    link.address.push(link.me as u8);
    var first = colon+1;
    var peer: u8[>..] = [];
    for i in first..text.len+1 {
        if i < text.len && text[i] != ',' { continue; }
        if link.count >= 32 || !stream_address(trim(text[first..i]),peer) { return false; }
        link.address.append(peer);
        link.count += 1;
        first = i+1;
    }
    return link.count >= 2 && link.me < link.count;
}

fn net_declared(dir: const u8[:],checkout: bool) -> i64 {
    var raw: u8[>..] = [];
    let bundled = !checkout && read_file(str(dir,"/game.json"),raw);
    if !bundled && !read_file(str(dir,"/pen.json"),raw) { return 1; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if !root { return 1; }
    var game .= json::member(root,"game");
    if bundled { game .= root; }
    let n,ok = json::as_i64(json::member(game,"players"));
    return if ok { n } else { 1 };
}

fn net_open(link: NetLink&,spec: const u8[:],dir: const u8[:],checkout: bool) -> bool {
    if !net_spec(link,spec) {
        write_stderr("expected --net PLAYER:ADDRESS,ADDRESS,... or --net relay:PLAYER/PLAYERS@ADDRESS/ROOM[#TOKEN]\n");
        return false;
    }
    let declared = net_declared(dir,checkout);
    if declared != link.count {
        write_stderr(str("game declares ",declared," players, session requires ",link.count,"\n"));
        return false;
    }
    if !env("PEN_NET_PIPE",link.pipe) || link.pipe.len == 0 { return false; }
    if link.relay {
        if link_call(link.pipe,LINK_CONNECT,link.address) != 0 ||
           link_call(link.pipe,LINK_SEND,link.join) != 0 { return false; }
    } else {
        if link_call(link.pipe,LINK_UDP,link.address) != 0 { return false; }
        link.tx.push(0);
    }
    write_stderr(str("net: player ",link.me," of ",link.count,", waiting for the others\n"));
    return true;
}

fn net_send(link: NetLink&,to: i64,bytes: const u8[:]) -> bool {
    if bytes.len > 65497 { return false; }
    if link.relay {
        if link.tx.len+5+bytes.len > 65536 {
            if link_call(link.pipe,LINK_SEND,link.tx) != 0 { return false; }
            link.tx.clear();
        }
        binary::write_u16le(link.tx,(bytes.len+3) as u16);
        link.tx.push(3); link.tx.push(link.me as u8); link.tx.push(to as u8);
    } else {
        if link.tx.len+3+bytes.len > 1048576 { return false; }
        link.tx.push(to as u8);
        binary::write_u16le(link.tx,bytes.len as u16);
    }
    link.tx.append(bytes);
    return true;
}

// Convert both transports to one batch of (sender, size, datagram).
fn net_exchange(link: NetLink&,wait: bool) -> bool {
    if !link.relay {
        link.tx[0] = if wait { 1 } else { 0 };
        let size = link_call(link.pipe,LINK_TURN,link.tx);
        link.tx.resize(1,0);
        return size <= 1048576 && read_exact(link.rx,size as i64);
    }
    if link.tx.len > 0 && link_call(link.pipe,LINK_SEND,link.tx) != 0 { return false; }
    link.tx.clear();
    link.rx.clear();
    let n = link_call(link.pipe,if wait { LINK_RECV } else { LINK_TRY_READ },"");
    if n > 65536 || !read_until_size(link.tail,link.tail.len+n) { return false; }
    var at: i64 = 0;
    while at+2 <= link.tail.len {
        let size = binary::u16le(link.tail,at) as i64;
        if size == 0 || size > 65500 { return false; }
        if at+2+size > link.tail.len { break; }
        at += 2;
        if size >= 3 && link.tail[at] == 3 && link.tail[at+2] == link.me {
            link.rx.push(link.tail[at+1]);
            binary::write_u16le(link.rx,(size-3) as u16);
            link.rx.append(link.tail[at+3..at+size]);
        }
        at += size;
    }
    if at > 0 {
        for i in link.tail.len-at { link.tail[i] = link.tail[at+i]; }
        link.tail.resize(link.tail.len-at,0);
    }
    return true;
}
