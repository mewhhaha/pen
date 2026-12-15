import engine from "../platform/native";
// Byte transport for the AOT host. The host chooses the
// port and interprets requests. This process has no paths or HTTP routes.
import std;
import os;
import binary;
import window_wire;

import device_entry;
import socket_options;
import socket_link;
import socket_api;
import socket_stream;

// Forward a chunk. A reply of all ones asks for more input. Otherwise
// the reply is a sequence of output chunks ending with an empty chunk.
fn transfer(fd: i32, buffer: u8[>..]&) -> bool {
    socket_timeout(fd,5,true);
    socket_timeout(fd,5,false);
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
                let sent = send(fd,buffer[i],(bytes-i) as u64,NO_SIGPIPE);
                if sent <= 0 { connected = false; break; }
                i += sent;
            }
            left -= bytes;
        }
    }
    return false;
}

fn main() {
    prepare_worker();
    if !start_sockets() { exit(1); }
    serve();
    stop_sockets();
}

fn serve() {
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--link" { link_device(); }
        return;
    }
    var buf: u8[>..] = [];
    if !read_exact(buf,4) { return; }
    let choice = binary::u32le(buf,0);
    if choice == STREAM_LISTEN { stream_device(); return; }
    var listener: i32 = -1;
    for i in 16 {
        let port = if choice == 65536 { (8000+i) as u32 } else { choice };
        let fd,bound = bind_stream("127.0.0.1\0",2,port,true);
        if fd >= 0 { listener = fd; send_word(bound); break; }
        if choice != 65536 { break; }
    }
    if listener < 0 { send_word(0); return; }
    while true {
        // Two pollfd records. Stop on EOF from the owning host.
        var fds: i32[4] = [0,1,listener,1];
        if socket_poll(fds,-1) <= 0 || fds[1] != 1 { break; }
        let fd = accept(listener,0,0);
        if fd < 0 { break; }
        let ok = transfer(fd,buf);
        socket_close(fd);
        if !ok { break; }
    }
    socket_close(listener);
}
