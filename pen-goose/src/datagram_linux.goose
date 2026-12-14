// Linux datagram transport. The host supplies an ordered list of endpoints.
// Only datagrams matching one of the configured endpoints reach the game.
import std;
import os;
import binary;
import socket_api;
import socket_stream;
import window_wire;

extern "libc.so.6" {
    fn sendto(fd: i32,data: const u8&,size: u64,flags: i32,addr: const u8&,len: u32) -> i64;
    fn recvfrom(fd: i32,data: u8&,size: u64,flags: i32,addr: u8&,len: u32&) -> i64;
}

struct DatagramAddress {
    bytes: u8[28] = [0;28],
    len: u32 = 0,
}

fn datagram_open(data: const u8[:],peers: DatagramAddress[>..]&) -> i32 {
    if data.len < 113 || (data.len-1)%56 != 0 || data.len > 1793 { return -1; }
    let count = (data.len-1)/56;
    let me = data[0] as i64;
    if me >= count { return -1; }
    for i in count {
        let start = 1+56*i;
        let family = binary::u32le(data,start+52) as i32;
        if (family != 2 && family != 10) || data[start+47] != 0 { return -1; }
        var peer = DatagramAddress { len: if family == 2 { 16 } else { 28 } };
        if !socket_address(data[start..start+48],family,binary::u32le(data,start+48),peer.bytes) { return -1; }
        peers.push(peer);
    }
    let fd = socket(peers[me].bytes[0] as i32,2,0);
    if fd < 0 { return -1; }
    if socket_bind(fd,peers[me].bytes[0],peers[me].len) != 0 { socket_close(fd); return -1; }
    return fd;
}

fn datagram_device(setup: const u8[:]) {
    var peers: DatagramAddress[>..] = [];
    let fd = datagram_open(setup,peers);
    if fd < 0 { send_word(LINK_FAILED); return; }
    send_word(0);
    var buf: u8[>..] = [];
    var out: u8[>..] = [];
    var packet: u8[>..] = [];
    packet.resize(65536,0);
    while read_exact(buf,8) {
        let n = binary::u32le(buf,4);
        if binary::u32le(buf,0) != LINK_TURN || n == 0 || n > 1048576 || !read_exact(buf,n as i64) { break; }
        var at: i64 = 1;
        while at+3 <= buf.len {
            let id = buf[at] as i64;
            let size = binary::u16le(buf,at+1) as i64;
            at += 3;
            if id >= peers.len || size == 0 || at+size > buf.len { break; }
            sendto(fd,buf[at],size as u64,64,peers[id].bytes[0],peers[id].len);
            at += size;
        }
        if buf[0] != 0 {
            var fds: i32[2] = [fd,1];
            socket_poll(fds[0],1,1);
        }
        out.clear();
        for _ in 256 {
            var source = DatagramAddress { len: 28 };
            let size = recvfrom(fd,packet[0],65536,64,source.bytes[0],source.len);
            if size < 0 { break; }
            if size == 0 || size > 65500 { continue; }
            for peer,id in peers {
                if source.len == peer.len && source.bytes[..source.len] == peer.bytes[..peer.len] {
                    out.push(id as u8);
                    binary::write_u16le(out,size as u16);
                    out.append(packet[..size]);
                    break;
                }
            }
            if out.len >= 900000 { break; }
        }
        send_word(out.len as u32);
        write_stdout(out); flush_stdout();
    }
    socket_close(fd);
}
