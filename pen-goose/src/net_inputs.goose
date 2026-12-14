// Per-player timelines are independent. Retain the local frames until
// everyone has acknowledged them, and all frames until they are final.
import std;
import os;
import binary;
import packets;
import math_ext;

const NET_HISTORY: i64 = 512;
const NET_CHECKS: i64 = 64;
const NET_INTERVAL: i64 = 30;

struct NetPeer {
    hello: bool = false,
    joined: bool = false,
    chunk_offset: i64 = 0,
    left: bool = false,
    heard: u32 = 0,
    start: u64 = 0,
    last: i64 = 0,
    known: i64 = 0,
    ack: i64 = 0,
    stamp: u32 = 0,
    check: i64 = -1,
    compared: i64 = -1,
    hash: u64 = 0,
}

struct NetSpan {
    start: i64 = 0,
    len: i64 = 0,
}

root struct NetSession {
    peers: NetPeer[>..] = [],
    spans: NetSpan[>..] = [],
    lanes: f32[>..] = [],
    spare: f32[>..] = [],
    me: i64 = 0,
    session: u32 = 0,
    delay: i64 = 2,
    window: i64 = 8,
    width: i64 = 0,
    height: i64 = 0,
    fps: f32 = 60.0,
    build: u64 = 0,
    moment: u8[>..] = [],
    start: u64 = 0,
    chunks: bool[>..] = [],
    received: i64 = 0,
    adopted: bool = false,
    connected: bool = false,
    began: i64 = 0,
    hello_at: i64 = -100,
    sent_at: i64 = -4,
    sent_frame: i64 = -1,
    next: i64 = 0,
    base: i64 = 0,
    settled: i64 = 0,
    wrong: i64 = -1,
    hashes: u64[512] = [0;512],
    checks: u64[64] = [0;64],
    checked: i64 = -1,
    compared: i64 = 0,
    predicted: i64 = 0,
    rollbacks: i64 = 0,
    rerun: i64 = 0,
    stalls: i64 = 0,
}

fn net_confirmed(net: const NetSession&) -> i64 {
    var end = net.peers[0].known;
    for peer in net.peers { end = min(end,peer.known); }
    return end;
}

fn net_acked(net: const NetSession&) -> i64 {
    var end = net.peers[net.me].known;
    for peer,i in net.peers { if i != net.me && !peer.left { end = min(end,peer.ack); } }
    return end;
}

fn net_slot(id: i64,frame: i64) -> i64 { return id*NET_HISTORY+frame%NET_HISTORY; }

fn net_forget(net: NetSession&) {
    let acked = net_acked(net);
    net.spare.clear();
    for id in net.peers.len {
        let first = if id == net.me { min(acked,net.settled) } else { net.settled };
        for frame in first..net.peers[id].known {
            let at = net_slot(id,frame);
            let span = net.spans[at];
            net.spans[at].start = net.spare.len;
            net.spare.append(net.lanes[span.start..span.start+span.len]);
        }
    }
    net.lanes.clear();
    net.lanes.append(net.spare);
}

fn net_host_event(tag: i64) -> bool {
    return tag == EV_ASSET_CHANGED || tag == EV_PREFERENCE || tag == EV_TUNE ||
           tag == EV_SERVICE_ANSWER || tag == EV_SERVICE_DATA;
}

fn net_input_tag(v: f32) -> i64 {
    if !is_finite_f32(v) || v < 1.0 || v > 16777215.0 { return -1; }
    let tag = v as! i64;
    if (tag as f32) != v || tag == EV_PLAYER { return -1; }
    return tag;
}

fn net_local(net: NetSession&,input: const f32[:]) -> bool {
    let frame = net.peers[net.me].known;
    if input.len < 5 || input[4] != 0.0 || input[1] < 1.0 || input[2] < 1.0 ||
       (input.len-5)%5 != 0 || frame != net.next+net.delay { return false; }
    let x = (net.width as f32)/input[1];
    let y = (net.height as f32)/input[2];
    let start = net.lanes.len;
    for i in (input.len-5)/5 {
        let at = 5+5*i;
        let tag = net_input_tag(input[at]);
        if tag < 0 { return false; }
        if net.me != 0 && net_host_event(tag) { continue; }
        let cursor = net.lanes.len;
        net.lanes.append(input[at..at+5]);
        if tag >= EV_POINTER_DOWN && tag <= EV_WHEEL {
            net.lanes[cursor+2] *= x;
            net.lanes[cursor+3] *= y;
        }
    }
    let len = net.lanes.len-start;
    if len*4+50 > 65497 { write_stderr("net: too many events for a datagram\n"); return false; }
    net.spans[net_slot(net.me,frame)] = NetSpan {start,len};
    net.peers[net.me].known += 1;
    return true;
}

fn net_merge(net: const NetSession&,frame: i64,packet: f32[>..]&) -> bool {
    packet.clear();
    packet.push(1.0/net.fps);
    packet.push(net.width as f32); packet.push(net.height as f32);
    packet.push(0.0); packet.push(0.0);
    for peer,id in net.peers {
        packet.push(EV_PLAYER as f32); packet.push(id as f32);
        packet.push(0.0); packet.push(0.0); packet.push(0.0);
        if frame >= peer.known { continue; }
        let span = net.spans[net_slot(id,frame)];
        packet.append(net.lanes[span.start..span.start+span.len]);
    }
    let count = (packet.len-5)/5;
    packet[3] = count as f32;
    return count <= MAX_EVENTS;
}

fn net_check(net: NetSession&) -> bool {
    for id in net.peers.len {
        let p = net.peers[id];
        if p.check < 0 || p.check >= net.settled || p.check <= p.compared ||
           p.check%NET_INTERVAL != 0 || net.checked-p.check >= NET_INTERVAL*NET_CHECKS { continue; }
        let ours = net.checks[(p.check/NET_INTERVAL)%NET_CHECKS];
        if ours != p.hash {
            write_stderr(str("net: desync with player ",id," at frame ",p.check,"\n"));
            return false;
        }
        net.peers[id].compared = p.check;
        net.compared += 1;
    }
    return true;
}

fn net_settle(net: NetSession&) -> bool {
    if net.wrong >= 0 { return true; }
    let end = min(net.next,net_confirmed(net));
    for f in net.settled..end {
        if f%NET_INTERVAL == 0 {
            net.checked = f;
            net.checks[(f/NET_INTERVAL)%NET_CHECKS] = net.hashes[f%NET_HISTORY];
        }
    }
    net.settled = end;
    return net_check(net);
}
