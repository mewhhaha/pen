// PENR room membership and routing. A slot identifies one live socket,
// never a player. Only the broker assigns the sender in forwarded data.
import std;
import binary;
import websocket;

const RELAY_LIMIT: i64 = 65500;
const RELAY_TCP: i64 = 1;
const RELAY_WS: i64 = 2;

struct RelayMember {
    room: i64 = -1,
    player: u8 = 0,
    mode: i64 = 0,
}
struct RelayRoom {
    name: u8[255] = [0;255],
    len: i64 = 0,
    occupied: u8 = 0,
    capacity: u8 = 0,
    token: u64 = 0,
    seats: i64[32] = [-1;32],
}
root struct RelayBroker {
    members: RelayMember[>..] = [],
    rooms: RelayRoom[>..] = [],
    ordered: i64[>..] = [],
}

// Messages back to the device are pairs of little endian words (slot,
// size) followed by the exact wire bytes. A zero size closes the socket.
fn relay_send(slot: i64,bytes: const u8[:],replies: u8[>..]&) {
    binary::write_u32le(replies,slot as u32);
    binary::write_u32le(replies,bytes.len as u32);
    replies.append(bytes);
}

fn relay_answer(b: const RelayBroker&,slot: i64,body: const u8[:],replies: u8[>..]&) {
    var wire: u8[>..] = [];
    if b.members[slot].mode == RELAY_WS { ws_header(wire,2,body.len); }
    else { binary::write_u16le(wire,body.len as u16); }
    wire.append(body);
    relay_send(slot,wire,replies);
}

fn relay_leave(b: RelayBroker&,slot: i64) {
    let member = b.members[slot];
    let room = member.room;
    if room < 0 { return; }
    b.members[slot].room = -1;
    b.rooms[room].seats[member.player] = -1;
    b.rooms[room].occupied -= 1;
    if b.rooms[room].occupied != 0 { return; }
    var i: i64 = 0;
    while i < b.ordered.len && b.ordered[i] != room { i += 1; }
    while i+1 < b.ordered.len { b.ordered[i] = b.ordered[i+1]; i += 1; }
    b.ordered.resize(b.ordered.len-1,0);
}

fn relay_utf8(bytes: const u8[:]) -> bool {
    var encoded: u8[>..] = [];
    each_utf8(bytes) { push_utf8(encoded,it); }
    return encoded[..] == bytes;
}

fn relay_earlier(room: const RelayRoom&,name: const u8[:]) -> bool {
    for k in min(room.len,name.len) {
        if room.name[k] != name[k] { return room.name[k] < name[k]; }
    }
    return room.len < name.len;
}

fn relay_join(b: RelayBroker&,slot: i64,packet: const u8[:],replies: u8[>..]&) {
    let player = packet[1]; let capacity = packet[2];
    let token = binary::u64le(packet,3);
    let name = packet[12..];
    if name.len == 0 || capacity < 2 || capacity > 32 || player >= capacity { return; }
    // Validate the move first. Refusal leaves the current seat intact.
    var room: i64 = -1;
    for id in b.ordered {
        if b.rooms[id].name[..b.rooms[id].len] != name { continue; }
        let occupant = b.rooms[id].seats[player];
        if b.rooms[id].token != token || b.rooms[id].capacity != capacity ||
           (occupant >= 0 && occupant != slot) { return; }
        room = id;
        break;
    }
    relay_leave(b,slot);
    if room < 0 || b.rooms[room].occupied == 0 {
        room = 0;
        while room < b.rooms.len && b.rooms[room].occupied != 0 { room += 1; }
        if room == b.rooms.len { b.rooms.push(RelayRoom {}); }
        b.rooms[room].len = name.len;
        copy_from(b.rooms[room].name[..name.len],name);
        b.rooms[room].capacity = capacity;
        b.rooms[room].token = token;
        var index = b.ordered.len;
        b.ordered.push(room);
        while index > 0 && !relay_earlier(b.rooms[b.ordered[index-1]],name) {
            b.ordered[index] = b.ordered[index-1]; index -= 1;
        }
        b.ordered[index] = room;
    }
    b.members[slot].room = room; b.members[slot].player = player;
    b.rooms[room].seats[player] = slot;
    b.rooms[room].occupied += 1;
    let joined: u8[3] = [2,player,capacity];
    relay_answer(b,slot,joined,replies);
}

fn relay_list(b: const RelayBroker&,slot: i64,replies: u8[>..]&) {
    var body: u8[>..] = [8,0,0];
    var count: i64 = 0;
    for id in b.ordered {
        let n = b.rooms[id].len;
        if body.len+3+n > RELAY_LIMIT { break; }
        body.push(b.rooms[id].occupied); body.push(b.rooms[id].capacity); body.push(n as u8);
        body.append(b.rooms[id].name[..n]); count += 1;
    }
    body[1] = (count&255) as u8; body[2] = (count>>8) as u8;
    relay_answer(b,slot,body,replies);
}

fn relay_packet(b: RelayBroker&,slot: i64,packet: const u8[:],replies: u8[>..]&) -> bool {
    if packet.len == 0 || packet.len > RELAY_LIMIT { return false; }
    let tag = packet[0];
    if tag == 1 {
        if packet.len < 12 || packet.len != 12+(packet[11] as i64) || !relay_utf8(packet[12..]) { return false; }
        relay_join(b,slot,packet,replies);
    } else if tag == 3 {
        if packet.len < 3 { return false; }
        let from = b.members[slot];
        let to = packet[2];
        if from.room >= 0 && to < b.rooms[from.room].capacity {
            let dst = b.rooms[from.room].seats[to];
            if dst >= 0 {
                var body: u8[>..] = [3,from.player,to];
                body.append(packet[3..]);
                relay_answer(b,dst,body,replies);
            }
        }
    } else if tag == 4 {
        if packet.len != 5 { return false; }
        var ack: u8[>..] = [5]; ack.append(packet[1..]);
        relay_answer(b,slot,ack,replies);
    } else if tag == 6 {
        if packet.len != 2 { return false; }
        relay_leave(b,slot);
    } else if tag == 7 {
        if packet.len != 1 { return false; }
        relay_list(b,slot,replies);
    } else if tag == 8 {
        if packet.len < 3 { return false; }
        var at: i64 = 3;
        for _ in binary::u16le(packet,1) as i64 {
            if at+3 > packet.len { return false; }
            let n = packet[at+2] as i64; at += 3;
            if at+n > packet.len || !relay_utf8(packet[at..at+n]) { return false; }
            at += n;
        }
        return at == packet.len;
    } else { return (tag == 2 && packet.len == 3) || (tag == 5 && packet.len == 5); }
    return true;
}
