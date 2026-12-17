// Read or write an exact byte count across partial socket device responses.
import std;
import os;
import window_wire;
import socket_stream;

root struct Transfer {
    pipe: u8[>..] = [],
    inbound: u8[>..] = [],
    cursor: i64 = 0,
    timeout_ns: i64 = 120000000000,
}

fn transfer_read(t: Transfer&,size: i64,out: u8[>..]&) -> bool {
    out.clear();
    var last = clock_ns();
    while out.len < size {
        if t.cursor == t.inbound.len {
            let n = link_call(t.pipe,LINK_RECV,"");
            if n > 65536 { return false; }
            if n == 0 {
                if clock_ns()-last >= t.timeout_ns { return false; }
                continue;
            }
            if !read_exact(t.inbound,n as i64) { return false; }
            last = clock_ns();
            t.cursor = 0;
        }
        let count = min(t.inbound.len-t.cursor,size-out.len);
        out.append(t.inbound[t.cursor..t.cursor+count]);
        t.cursor += count;
    }
    return true;
}

fn transfer_send(pipe: const u8[:],data: const u8[:]) -> bool {
    var at: i64 = 0;
    while at < data.len {
        let end = min(at+65536,data.len);
        if link_call(pipe,LINK_SEND,data[at..end]) != 0 { return false; }
        at = end;
    }
    return true;
}
