// Linux byte transport. Only the device needs these platform calls.
import std;
import os;
import binary;
import socket_stream;
import window_wire;

extern "libc.so.6" {
    fn inet_pton(family: i32, src: const u8&, dst: u8&) -> i32;
    fn socket(domain: i32, kind: i32, protocol: i32) -> i32;
    fn setsockopt(fd: i32, level: i32, option: i32, value: const i64&, size: u32) -> i32;
    fn socket_bind(fd: i32, address: const u8&, len: u32) -> i32 = "bind";
    fn getsockname(fd: i32, address: u8&, len: u32&) -> i32;
    fn listen(fd: i32, backlog: i32) -> i32;
    fn accept(fd: i32, addr: u64, len: u64) -> i32;
    fn recv(fd: i32, data: u8&, size: u64, flags: i32) -> i64;
    fn send(fd: i32, data: const u8&, size: u64, flags: i32) -> i64;
    fn socket_poll(fds: i32&, count: u64, timeout: i32) -> i32 = "poll";
    fn socket_close(fd: i32) -> i32 = "close";
}

fn bind_stream(host: const u8[:],family: i32,port: u32,local: bool) -> i32,u32 {
    let fd = socket(family,1,0); // SOCK_STREAM
    if fd < 0 { return -1,0; }
    var addr: u8[28] = [0;28];
    addr[0] = family as u8;
    addr[2] = (port>>8) as u8;
    addr[3] = (port&255) as u8;
    let offset = if family == 2 { 4 } else { 8 };
    if inet_pton(family,host[0],addr[offset]) != 1 { socket_close(fd); return -1,0; }
    let one: i64 = 1;
    setsockopt(fd,1,2,one,4); // SO_REUSEADDR
    // Browsers can open speculative connections and never use them.
    if local { setsockopt(fd,6,9,one,4); } // TCP_DEFER_ACCEPT
    var len: u32 = if family == 2 { 16 } else { 28 };
    if socket_bind(fd,addr[0],len) != 0 || listen(fd,64) != 0 || getsockname(fd,addr[0],len) != 0 {
        socket_close(fd);
        return -1,0;
    }
    return fd,((addr[2] as u32)<<8)|(addr[3] as u32);
}

struct StreamPeer {
    fd: i32 = -1,
    last: i64 = 0,
    ready: bool = false,
    again: bool = false,
    closing: bool = false,
    start: i64 = 0,
    end: i64 = 0,
}

root struct StreamDevice {
    peers: StreamPeer[>..] = [],
    output: u8[>..] = [],
    buf: u8[>..] = [],
}

// Keep a bounded write queue for each peer. A stalled reader must not
// block writes to other connections.
fn stream_queue(dev: StreamDevice&,id: i64) {
    var p = dev.peers[id];
    let pending = p.end-p.start;
    if pending+dev.buf.len > STREAM_PENDING {
        dev.peers[id].closing = true;
        dev.peers[id].end = p.start;
        return;
    }
    let base = id*STREAM_PENDING;
    if p.end+dev.buf.len > STREAM_PENDING {
        for j in pending { dev.output[base+j] = dev.output[base+p.start+j]; }
        p.end = pending; p.start = 0;
    }
    if dev.output.len < base+p.end+dev.buf.len { dev.output.resize(base+STREAM_PENDING,0); }
    copy_from(dev.output[base+p.end..base+p.end+dev.buf.len],dev.buf);
    p.end += dev.buf.len;
    dev.peers[id] = p;
}

// A read, open, close or reschedule event is followed by all resulting
// writes, possibly to other peers, then a single STREAM_END.
fn stream_exchange(dev: StreamDevice&,slot: i64,n: u32) -> bool {
    send_word(slot as u32); send_word(n);
    if n > 0 && n <= STREAM_PENDING { write_stdout(dev.buf[..n]); flush_stdout(); }
    while true {
        if !read_exact(dev.buf,4) { return false; }
        let id = binary::u32le(dev.buf,0);
        if id == STREAM_END { return true; }
        if id >= dev.peers.len || !read_exact(dev.buf,4) { return false; }
        let size = binary::u32le(dev.buf,0);
        if size == STREAM_OPEN { dev.peers[id].ready = true; }
        else if size == STREAM_AGAIN { dev.peers[id].again = true; }
        else if size == 0 { dev.peers[id].closing = true; }
        else {
            if size > STREAM_PENDING || !read_exact(dev.buf,size as i64) { return false; }
            if dev.peers[id].fd >= 0 && !dev.peers[id].closing { stream_queue(dev,id); }
        }
    }
    return false;
}

fn stream_poll(listener: i32,dev: StreamDevice&) {
    var fds: i32[>..] = [0,1,listener,1];
    dev.peers.resize(STREAM_CLIENTS,StreamPeer {});
    fds.resize(4+2*STREAM_CLIENTS,0);
    var count: i64 = 0;
    while true {
        var delay: i32 = 250;
        for i in count {
            let p = dev.peers[i];
            fds[4+i*2] = p.fd;
            fds[5+i*2] = 0;
            if p.fd < 0 { continue; }
            if !p.closing && !p.again { fds[5+i*2] = 1; }
            if p.start < p.end { fds[5+i*2] |= 4; }
            if p.again || (p.closing && p.start == p.end) { delay = 0; }
        }
        fds[3] = 1;
        if socket_poll(fds[0],(count+2) as u64,delay) < 0 || fds[1] != 1 { return; }
        let now = clock_ns();
        for i in count {
            let p = dev.peers[i];
            if p.fd < 0 { continue; }
            let events = fds[5+i*2]>>16;
            let timeout: i64 = if p.ready { 60000000000 } else { 5000000000 };
            var drop = now-p.last >= timeout || (events&56) != 0;
            if !drop && (events&4) != 0 && p.start < p.end {
                let sent = send(p.fd,dev.output[i*STREAM_PENDING+p.start],(p.end-p.start) as u64,16448);
                if sent <= 0 { drop = true; }
                else {
                    dev.peers[i].start += sent;
                    if dev.peers[i].start == p.end { dev.peers[i].start = 0; dev.peers[i].end = 0; }
                }
            }
            if !drop && !p.closing {
                if p.again {
                    dev.peers[i].again = false;
                    if !stream_exchange(dev,i,STREAM_AGAIN) { return; }
                } else if (events&1) != 0 {
                    dev.buf.resize(8192,0);
                    let n = recv(p.fd,dev.buf[0],8192,64);
                    if n <= 0 { drop = true; }
                    else {
                        if p.ready { dev.peers[i].last = now; }
                        if !stream_exchange(dev,i,n as u32) { return; }
                    }
                }
            }
            if drop || (dev.peers[i].closing && dev.peers[i].start == dev.peers[i].end) {
                socket_close(p.fd);
                dev.peers[i] = StreamPeer {};
                if !stream_exchange(dev,i,0) { return; }
            }
        }
        while count > 0 && dev.peers[count-1].fd < 0 { count -= 1; }
        if (fds[3]>>16)&1 != 0 {
            let fd = accept(listener,0,0);
            if fd < 0 { continue; }
            var i: i64 = 0;
            while i < count && dev.peers[i].fd >= 0 { i += 1; }
            if i == STREAM_CLIENTS { socket_close(fd); continue; }
            let one: i64 = 1;
            setsockopt(fd,6,1,one,4); // TCP_NODELAY
            dev.peers[i] = StreamPeer { fd: fd, last: now };
            count = max(count,i+1);
            if !stream_exchange(dev,i,STREAM_OPEN) { return; }
        }
    }
}

fn stream_device() {
    var dev = StreamDevice {};
    if !read_exact(dev.buf,56) { return; }
    let family = binary::u32le(dev.buf,52);
    if dev.buf[47] != 0 || (family != 2 && family != 10) { return; }
    let fd,port = bind_stream(dev.buf[..48],family as i32,binary::u32le(dev.buf,48),false);
    send_word(port);
    if fd < 0 { return; }
    stream_poll(fd,dev);
    socket_close(fd);
}
