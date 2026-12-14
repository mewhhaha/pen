// Linux byte transport. Only the device needs these platform calls.
import std;
import os;
import binary;
import socket_stream;
import window_wire;

import socket_api;
import datagram_linux;

fn bind_stream(host: const u8[:],family: i32,port: u32,local: bool) -> i32,u32 {
    let fd = socket(family,1,0); // SOCK_STREAM
    if fd < 0 { return -1,0; }
    var addr: u8[28] = [0;28];
    if !socket_address(host,family,port,addr) { socket_close(fd); return -1,0; }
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
    paced: bool = false,
    stopping: bool = false,
    events: u8[>..] = [],
    scratch: u8[>..] = [],
    peers: StreamPeer[>..] = [],
    output: u8[>..] = [],
    buf: u8[>..] = [],
}

// Keep a bounded write queue for each peer. A stalled reader must not
// block writes to other connections.
fn stream_queue(dev: StreamDevice&,id: i64) {
    var p = dev.peers[id];
    let pending = p.end-p.start;
    // A broadcast can include a late join snapshot much larger than
    // a relay packet. Keep the aggregate pending viewer data bounded.
    if dev.paced && dev.output.len+pending+dev.buf.len <= 128*1024*1024 {
        if p.end != dev.output.len {
            let at = dev.output.len;
            for k in pending { dev.output.push(dev.output[p.start+k]); }
            p.start = at;
        }
        dev.output.append(dev.buf);
        p.end = dev.output.len;
        dev.peers[id] = p;
        return;
    }
    if dev.paced || pending+dev.buf.len > STREAM_PENDING {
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
    if dev.paced {
        stream_control(slot,n,dev.events);
        if n > 0 && n <= STREAM_PENDING { dev.events.append(dev.buf[..n]); }
        return true;
    }
    send_word(slot as u32); send_word(n);
    if n > 0 && n <= STREAM_PENDING { write_stdout(dev.buf[..n]); flush_stdout(); }
    return stream_updates(dev);
}

fn stream_updates(dev: StreamDevice&) -> bool {
    while true {
        if !read_exact(dev.buf,4) { return false; }
        let id = binary::u32le(dev.buf,0);
        if id == STREAM_END { return true; }
        if dev.paced && id == STREAM_STOP { dev.stopping = true; return true; }
        if id >= dev.peers.len || !read_exact(dev.buf,4) { return false; }
        let size = binary::u32le(dev.buf,0);
        if size == STREAM_OPEN { dev.peers[id].ready = true; }
        else if size == STREAM_AGAIN { dev.peers[id].again = true; }
        else if size == 0 { dev.peers[id].closing = true; }
        else {
            if size > (if dev.paced { 33554448 } else { STREAM_PENDING }) || !read_exact(dev.buf,size as i64) { return false; }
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
        if dev.paced {
            if !stream_updates(dev) { return; }
            dev.events.clear();
            delay = 0;
        }
        for i in count {
            let p = dev.peers[i];
            fds[4+i*2] = p.fd;
            fds[5+i*2] = 0;
            if p.fd < 0 { continue; }
            if !p.closing && !p.again && !dev.stopping { fds[5+i*2] = 1; }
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
            var drop = (events&56) != 0 || ((!dev.paced || !p.ready) && now-p.last >= timeout);
            let base = if dev.paced { 0 } else { i*STREAM_PENDING };
            if !drop && (events&4) != 0 && p.start < p.end {
                let sent = send(p.fd,dev.output[base+p.start],(p.end-p.start) as u64,16448);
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
        if dev.paced {
            // Compact remaining data only after every peer had a turn.
            dev.scratch.clear();
            for i in count {
                let p = dev.peers[i];
                if p.start >= p.end { continue; }
                dev.peers[i].start = dev.scratch.len;
                dev.scratch.append(dev.output[p.start..p.end]);
                dev.peers[i].end = dev.scratch.len;
            }
            dev.output.clear();
            dev.output.append(dev.scratch);
            if dev.stopping {
                let deadline = clock_ns()+1000000000;
                for p in dev.peers[..count] {
                    var sent = p.start;
                    while sent < p.end && clock_ns() < deadline {
                        var wait: i32[2] = [p.fd,4];
                        if socket_poll(wait[0],1,10) <= 0 { continue; }
                        let n = send(p.fd,dev.output[sent],(p.end-sent) as u64,16448);
                        if n <= 0 { break; }
                        sent += n;
                    }
                }
                send_word(0);
                return;
            }
        }
        if (fds[3]>>16)&1 != 0 {
            let fd = accept(listener,0,0);
            var i: i64 = 0;
            while i < count && dev.peers[i].fd >= 0 { i += 1; }
            if i == STREAM_CLIENTS { socket_close(fd); }
            else if fd >= 0 {
                let one: i64 = 1;
                setsockopt(fd,6,1,one,4); // TCP_NODELAY
                dev.peers[i] = StreamPeer { fd: fd, last: now };
                count = max(count,i+1);
                if !stream_exchange(dev,i,STREAM_OPEN) { return; }
            }
        }
        if dev.paced {
            send_word(dev.events.len as u32);
            write_stdout(dev.events);
            flush_stdout();
        }
    }
}

fn stream_device() {
    var dev = StreamDevice {};
    if !read_exact(dev.buf,56) { return; }
    stream_listen(dev);
}

fn stream_listen(dev: StreamDevice&) {
    let family = binary::u32le(dev.buf,52);
    if dev.buf[47] != 0 || (family != 2 && family != 10) { return; }
    let fd,port = bind_stream(dev.buf[..48],family as i32,binary::u32le(dev.buf,48),false);
    send_word(port);
    if fd < 0 { return; }
    stream_poll(fd,dev);
    socket_close(fd);
}

fn link_connect(buf: const u8[:]) -> i32 {
    if buf.len != 56 || buf[47] != 0 { return -1; }
    let family = binary::u32le(buf,52) as i32;
    if family != 2 && family != 10 { return -1; }
    var addr: u8[28] = [0;28];
    if !socket_address(buf[..48],family,binary::u32le(buf,48),addr) { return -1; }
    let fd = socket(family,1,0);
    if fd < 0 { return -1; }
    var timeout: i64[2] = [3,0];
    setsockopt(fd,1,21,timeout[0],16);
    let len: u32 = if family == 2 { 16 } else { 28 };
    if socket_connect(fd,addr[0],len) < 0 { socket_close(fd); return -1; }
    let one: i64 = 1;
    setsockopt(fd,6,1,one,4);
    return fd;
}

fn link_device() {
    var buf: u8[>..] = [];
    var fd: i32 = -1;
    var listener: i32 = -1;
    while read_exact(buf,8) {
        let op = binary::u32le(buf,0);
        let size = binary::u32le(buf,4);
        if size > 65536 || !read_exact(buf,size as i64) { break; }
        if op == LINK_UDP { datagram_device(buf); return; }
        if op == LINK_SERVE && size == 56 {
            var dev = StreamDevice {paced: true};
            dev.buf.append(buf);
            stream_listen(dev);
            return;
        }
        if op == LINK_BIND && size == 56 && listener < 0 {
            let family = binary::u32le(buf,52) as i32;
            if buf[47] != 0 || (family != 2 && family != 10) { send_word(LINK_FAILED); continue; }
            let bound,port = bind_stream(buf[..48],family,binary::u32le(buf,48),false);
            listener = bound;
            send_word(port);
        } else if op == LINK_ACCEPT && listener >= 0 {
            var fds: i32[4] = [0,1,listener,1];
            if socket_poll(fds[0],2,-1) <= 0 || fds[1] != 1 { break; }
            if fd >= 0 { socket_close(fd); }
            fd = accept(listener,0,0);
            if fd >= 0 {
                var timeout: i64[2] = [120,0];
                setsockopt(fd,1,21,timeout[0],16);
            }
            send_word(if fd < 0 { LINK_FAILED } else { 0 });
        } else if op == LINK_CLOSE {
            if fd >= 0 { socket_close(fd); fd = -1; }
            send_word(0);
        } else if op == LINK_CONNECT {
            if fd >= 0 { socket_close(fd); }
            fd = link_connect(buf);
            send_word(if fd < 0 { LINK_FAILED } else { 0 });
        } else if fd >= 0 && op == LINK_SEND {
            var sent: i64 = 0;
            while sent < buf.len {
                let n = send(fd,buf[sent],(buf.len-sent) as u64,16384);
                if n <= 0 { break; }
                sent += n;
            }
            send_word(if sent == buf.len { 0 } else { LINK_FAILED });
        } else if fd >= 0 && (op == LINK_RECV || op == LINK_TRY_READ) {
            var fds: i32[2] = [fd,1];
            let ready = socket_poll(fds[0],1,if op == LINK_TRY_READ { 0 } else { 10 });
            if ready == 0 { send_word(0); continue; }
            buf.resize(65536,0);
            let n = recv(fd,buf[0],65536,64);
            if n <= 0 { send_word(LINK_FAILED); continue; }
            send_word(n as u32);
            write_stdout(buf[..n]);
            flush_stdout();
        } else { send_word(LINK_FAILED); }
    }
    if fd >= 0 { socket_close(fd); }
    if listener >= 0 { socket_close(listener); }
}
