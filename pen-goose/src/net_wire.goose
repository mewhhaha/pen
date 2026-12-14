// PNET v1. A hello agrees on the game, starting state and viewport.
// Input batches repeat the unacknowledged suffix, in frame order.
import std;
import os;
import binary;
import math_ext;
import net_inputs;
import net_link;
import recording;
import sha256;

fn net_hash(bytes: const u8[:]) -> u64 {
    var hash = fnv1a_init();
    for b in bytes { hash = (hash^(b as u64))*0x100000001b3; }
    return hash;
}

fn net_setup(net: NetSession&,link: const NetLink&,game: const u8[:],record: const RecordingData&,width: i64,height: i64) {
    net.me = link.me;
    net.peers.resize(link.count,NetPeer {});
    net.spans.resize(link.count*NET_HISTORY,NetSpan {});
    net.width = width; net.height = height;
    net.build = net_hash(game);
    if net.me == 0 { net.session = (random_seed() as! u32)|1; }
    net.moment.append("PNET"); net.moment.push(1); net.moment.push(3);
    rec_put_u32(net.moment,record.schema as u32);
    rec_put_lanes(net.moment,record.start_state);
    net.moment.append(record.scene_header);
    net.start = net_hash(net.moment);
    net.began = clock_ns();
}

fn net_header(net: const NetSession&,kind: u8,packet: u8[>..]&) {
    packet.clear();
    packet.append("PNET"); packet.push(1); packet.push(kind);
    binary::write_u32le(packet,net.session);
}

fn net_hello(net: NetSession&,link: NetLink&) -> bool {
    var packet: u8[>..] = [];
    net_header(net,1,packet);
    packet.push(net.me as u8); packet.push(net.peers.len as u8);
    packet.push(net.delay as u8); packet.push(net.window as u8);
    binary::write_u32le(packet,binary::bits_of_f32(net.fps));
    binary::write_u32le(packet,net.width as u32); binary::write_u32le(packet,net.height as u32);
    binary::write_u64le(packet,net.build); binary::write_u64le(packet,net.start);
    var heard: u32 = 0;
    for peer,id in net.peers { if peer.hello || id == net.me { heard |= 1<<(id as u32); } }
    binary::write_u32le(packet,heard);
    for id in net.peers.len { if id != net.me && !net_send(link,id,packet) { return false; } }
    if net.me != 0 { return true; }
    // Cycle over large starts in bounded batches. Repeating each pass
    // recovers lost UDP chunks without filling the whole receive queue.
    let budget = min(64,900/net.peers.len);
    for id in 1..net.peers.len {
        if !net.peers[id].hello || net.peers[id].start == net.start { continue; }
        var offset = net.peers[id].chunk_offset;
        for _ in budget {
            let n = min(net.moment.len-offset,1024);
            net_header(net,3,packet);
            binary::write_u32le(packet,net.moment.len as u32);
            binary::write_u32le(packet,offset as u32);
            binary::write_u16le(packet,n as u16);
            packet.append(net.moment[offset..offset+n]);
            if !net_send(link,id,packet) { return false; }
            offset += n;
            if offset == net.moment.len { offset = 0; break; }
        }
        net.peers[id].chunk_offset = offset;
    }
    return true;
}

fn net_inputs_for(net: const NetSession&,id: i64,now: i64,packet: u8[>..]&) {
    let peer = net.peers[id];
    let first = peer.ack;
    net_header(net,2,packet);
    packet.push(net.me as u8);
    binary::write_u32le(packet,net.next as u32);
    binary::write_u32le(packet,peer.known as u32);
    binary::write_u32le(packet,max(1,now) as! u32);
    binary::write_u32le(packet,peer.stamp);
    binary::write_u32le(packet,(now-peer.last) as! u32);
    binary::write_u32le(packet,max(0,net.checked) as u32);
    let hash: u64 = if net.checked < 0 { 0 } else { net.checks[(net.checked/NET_INTERVAL)%NET_CHECKS] };
    binary::write_u64le(packet,hash);
    binary::write_u32le(packet,first as u32);
    packet.push(0);
    for frame in first..min(first+64,net.peers[net.me].known) {
        let span = net.spans[net_slot(net.me,frame)];
        if frame > first && 16+packet.len+2+4*span.len > 1200 { break; }
        binary::write_u16le(packet,(span.len/5) as u16);
        packet.append(bytes_of(net.lanes[span.start..span.start+span.len]));
        packet[47] += 1;
    }
}

fn net_take_hello(net: NetSession&,id: i64,data: const u8[:]) -> bool {
    if data.len != 46 { return true; }
    if data[10] != id || data[11] != net.peers.len || binary::u64le(data,26) != net.build {
        write_stderr(str("net: player ",id," runs another build or session\n")); return false;
    }
    let width = binary::u32le(data,18) as i64; let height = binary::u32le(data,22) as i64;
    let fps = binary::f32_of_bits(binary::u32le(data,14));
    if width < 1 || height < 1 || width > 16777215 || height > 16777215 ||
       data[13] == 0 || !is_finite_f32(fps) || fps <= 0.0 { return false; }
    if id == 0 && !net.connected {
        net.session = binary::u32le(data,6);
        net.delay = data[12] as i64; net.window = data[13] as i64;
        net.width = width; net.height = height; net.fps = fps;
    }
    net.peers[id].hello = true;
    net.peers[id].start = binary::u64le(data,34);
    net.peers[id].heard = binary::u32le(data,42);
    return true;
}

fn net_take_moment(net: NetSession&,data: const u8[:]) {
    if net.connected || !net.peers[0].hello || net.start == net.peers[0].start || data.len < 20 { return; }
    let total = binary::u32le(data,10) as i64;
    let at = binary::u32le(data,14) as i64;
    let n = binary::u16le(data,18) as i64;
    if total > 33554432 || at >= total || at%1024 != 0 ||
       n != min(total-at,1024) || data.len != n+20 { return; }
    if net.moment.len != total || net.chunks.len == 0 {
        net.moment.resize(total,0);
        net.received = 0;
        net.chunks.clear();
        net.chunks.resize((total+1023)/1024,false);
    }
    copy_from(net.moment[at..at+n],data[20..]);
    if !net.chunks[at/1024] { net.chunks[at/1024] = true; net.received += 1; }
    if net.received == net.chunks.len && net_hash(net.moment) == net.peers[0].start {
        net.start = net.peers[0].start;
        net.adopted = true;
    }
}

fn net_take_input(net: NetSession&,id: i64,data: const u8[:]) -> bool {
    if !net.connected || data.len < 48 || data[10] != id || data[47] > 64 { return true; }
    let first = binary::u32le(data,43) as i64;
    let count = data[47] as i64;
    // Validate the entire packet before advancing the contiguous prefix.
    var pos: i64 = 48;
    for _ in count {
        if pos+2 > data.len { return true; }
        let events = binary::u16le(data,pos) as i64; pos += 2;
        if events > 4096 || pos+20*events > data.len { return true; }
        for j in events*5 {
            let value = binary::f32_of_bits(binary::u32le(data,pos)); pos += 4;
            if !is_finite_f32(value) { return true; }
            if j%5 == 0 {
                let tag = net_input_tag(value);
                if tag < 0 || (id != 0 && net_host_event(tag)) {
                    write_stderr(str("net: invalid event from player ",id,"\n")); return false;
                }
            }
        }
    }
    if pos != data.len { return true; }
    pos = 48;
    for frame in first..first+count {
        let len = (binary::u16le(data,pos) as i64)*5; pos += 2;
        if frame == net.peers[id].known && frame < net.settled+NET_HISTORY {
            net.spans[net_slot(id,frame)] = NetSpan {net.lanes.len,len};
            for j in len { net.lanes.push(binary::f32_of_bits(binary::u32le(data,pos+4*j))); }
            net.peers[id].known += 1;
            if frame < net.next && len > 0 && (net.wrong < 0 || frame < net.wrong) { net.wrong = frame; }
        }
        pos += 4*len;
    }
    net.peers[id].joined = true;
    let ack = min(net.peers[net.me].known,binary::u32le(data,15) as i64);
    net.peers[id].ack = max(net.peers[id].ack,ack);
    net.peers[id].stamp = binary::u32le(data,19);
    let checked = binary::u32le(data,31) as i64;
    let hash = binary::u64le(data,35);
    if checked >= net.peers[id].check && (checked > 0 || hash != 0) {
        net.peers[id].check = checked; net.peers[id].hash = hash;
    }
    return true;
}

fn net_take(net: NetSession&,id: i64,data: const u8[:],now: i64) -> bool {
    if id == net.me || id >= net.peers.len || data.len < 10 || data[..4] != "PNET" || data[4] != 1 { return true; }
    let session = binary::u32le(data,6);
    if data[5] == 1 {
        if session != 0 && session != net.session && !(net.session == 0 && id == 0) { return true; }
        if !net_take_hello(net,id,data) { return false; }
    } else {
        if session == 0 || session != net.session { return true; }
        if data[5] == 2 {
            if !net_take_input(net,id,data) { return false; }
        } else if data[5] == 3 && id == 0 { net_take_moment(net,data); }
        else if data[5] == 4 && data.len == 11 && data[10] == id { net.peers[id].left = true; }
        else { return true; }
    }
    net.peers[id].last = now;
    return true;
}

fn net_poll(net: NetSession&,link: NetLink&,wait: bool) -> bool {
    let now = (clock_ns()-net.began)/1000000;
    var joined = true;
    for p,id in net.peers { if id != net.me && !p.joined { joined = false; } }
    if !joined && now >= net.hello_at+100 {
        net.hello_at = now;
        if !net_hello(net,link) { return false; }
    }
    if net.connected && (net.sent_frame != net.next || now-net.sent_at >= 4) {
        net.sent_frame = net.next;
        net.sent_at = now;
        var packet: u8[>..] = [];
        for id in net.peers.len {
            if id == net.me { continue; }
            net_inputs_for(net,id,now,packet);
            if !net_send(link,id,packet) { return false; }
        }
    }
    if !net_exchange(link,wait) { write_stderr("net: lost transport\n"); return false; }
    var at: i64 = 0;
    while at+3 <= link.rx.len {
        let id = link.rx[at] as i64;
        let size = binary::u16le(link.rx,at+1) as i64;
        at += 3;
        if at+size > link.rx.len || !net_take(net,id,link.rx[at..at+size],now) { return false; }
        at += size;
    }
    var agreed = net.session != 0;
    for p,id in net.peers {
        if id == net.me { continue; }
        if !p.left && p.hello && now-p.last > 5000 {
            write_stderr(str("net: player ",id," went quiet\n")); return false;
        }
        if !p.hello || (p.heard&(1<<(net.me as u32))) == 0 || p.start != net.start { agreed = false; }
    }
    if agreed && !net.connected {
        net.connected = true;
        for i in net.peers.len { net.peers[i].known = net.delay; }
    }
    return net_settle(net);
}

fn net_leave(net: NetSession&,link: NetLink&) {
    var packet: u8[>..] = [];
    net_header(net,4,packet); packet.push(net.me as u8);
    for _ in 3 {
        for id in net.peers.len { if id != net.me { let _ = net_send(link,id,packet); } }
        let _ = net_exchange(link,false);
    }
    write_stderr(str("net: ",net.next," frames, ",net.predicted," on predictions, ",net.rollbacks,
        " rollbacks, ",net.rerun," frames replayed, ",net.compared," hashes compared\n"));
}
