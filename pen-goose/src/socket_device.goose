// Linux loopback byte transport for the AOT host. The host chooses the
// port and interprets requests. This process has no paths or HTTP routes.
import std;
import os;
import binary;
import window_wire;

extern "libc.so.6" {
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

fn bind_local(port: u32) -> i32,u32 {
    let fd = socket(2,1,0); // AF_INET, SOCK_STREAM
    if fd < 0 { return -1,0; }
    var addr: u8[16] = [0;16];
    addr[0] = 2;
    addr[2] = (port>>8) as u8;
    addr[3] = (port&255) as u8;
    addr[4] = 127;
    addr[7] = 1;
    let one: i64 = 1;
    setsockopt(fd,1,2,one,4); // SO_REUSEADDR
    // Browsers can open speculative connections and never use them.
    setsockopt(fd,6,9,one,4); // TCP_DEFER_ACCEPT
    var len: u32 = 16;
    if socket_bind(fd,addr[0],16) != 0 || listen(fd,64) != 0 || getsockname(fd,addr[0],len) != 0 {
        socket_close(fd);
        return -1,0;
    }
    return fd,((addr[2] as u32)<<8)|(addr[3] as u32);
}

// Forward a chunk. A reply of all ones asks for more input. Otherwise
// the reply is a sequence of output chunks ending with an empty chunk.
fn transfer(fd: i32, buffer: u8[>..]&) -> bool {
    var timeout: i64[2] = [5,0];
    setsockopt(fd,1,20,timeout[0],16);
    setsockopt(fd,1,21,timeout[0],16);
    var writing = false;
    var connected = true;
    while true {
        if !writing {
            buffer.resize(65536,0);
            let n = recv(fd,buffer[0],65536,0);
            if n <= 0 { send_word(0); return true; }
            send_word(n as u32);
            write_stdout(buffer[..n]);
            flush_stdout();
        }
        if !read_exact(buffer,4) { return false; }
        let count = binary::u32le(buffer,0);
        if count == 0xffffffff && !writing { continue; }
        if count == 0 { return true; }
        writing = true;
        var left = count as i64;
        while left > 0 {
            let bytes = min(left,65536);
            if !read_exact(buffer,bytes) { return false; }
            var i: i64 = 0;
            while connected && i < bytes {
                let sent = send(fd,buffer[i],(bytes-i) as u64,16384); // MSG_NOSIGNAL
                if sent <= 0 { connected = false; break; }
                i += sent;
            }
            left -= bytes;
        }
    }
    return false;
}

fn main() {
    var buf: u8[>..] = [];
    if !read_exact(buf,4) { return; }
    let choice = binary::u32le(buf,0);
    var listener: i32 = -1;
    for i in 16 {
        let port = if choice == 65536 { (8000+i) as u32 } else { choice };
        let fd,bound = bind_local(port);
        if fd >= 0 { listener = fd; send_word(bound); break; }
        if choice != 65536 { break; }
    }
    if listener < 0 { send_word(0); return; }
    while true {
        // Two pollfd records. Stop on EOF from the owning host.
        var fds: i32[4] = [0,1,listener,1];
        if socket_poll(fds[0],2,-1) <= 0 || fds[1] != 1 { break; }
        let fd = accept(listener,0,0);
        if fd < 0 { break; }
        let ok = transfer(fd,buf);
        socket_close(fd);
        if !ok { break; }
    }
    socket_close(listener);
}
