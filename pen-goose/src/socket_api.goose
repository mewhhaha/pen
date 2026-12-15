// POSIX IPv4 and IPv6 socket calls shared by TCP and UDP devices.
import std;
import socket_options;

extern "libc.so.6" {
    fn socket_connect(fd: i32,address: const u8&,len: u32) -> i32 = "connect";
    fn inet_pton(family: i32, src: const u8&, dst: u8&) -> i32;
    fn socket(domain: i32, kind: i32, protocol: i32) -> i32;
    fn setsockopt(fd: i32, level: i32, option: i32, value: const i64&, size: u32) -> i32;
    fn socket_bind(fd: i32, address: const u8&, len: u32) -> i32 = "bind";
    fn getsockname(fd: i32, address: u8&, len: u32&) -> i32;
    fn listen(fd: i32, backlog: i32) -> i32;
    fn accept(fd: i32, addr: u64, len: u64) -> i32;
    fn recv(fd: i32, data: u8&, size: u64, flags: i32) -> i64;
    fn send(fd: i32, data: const u8&, size: u64, flags: i32) -> i64;
    fn poll_native(fds: i32&, count: u64, timeout: i32) -> i32 = "poll";
    fn sendto(fd: i32,data: const u8&,size: u64,flags: i32,addr: const u8&,len: u32) -> i64;
    fn recvfrom(fd: i32,data: u8&,size: u64,flags: i32,addr: u8&,len: u32&) -> i64;
    fn socket_close(fd: i32) -> i32 = "close";
}

fn start_sockets() -> bool { return true; }
fn stop_sockets() {}

fn socket_poll(fds:i32[:], ms:i32) -> i32 {
    return poll_native(fds[0],(fds.len/2) as u64,ms);
}

fn socket_timeout(fd:i32, seconds:i64, reading:bool) {
    var tv:i64[2]=[seconds,0];
    setsockopt(fd,SOCKET_LEVEL,if reading { RECEIVE_TIMEOUT } else { SEND_TIMEOUT },tv[0],16);
}

fn listener_options(fd:i32, local:bool) {
    let one:i64=1;
    setsockopt(fd,SOCKET_LEVEL,REUSE_ADDRESS,one,4);
    // Browsers may open speculative connections and never use them.
    if local && DEFER_ACCEPT!=0 { setsockopt(fd,6,DEFER_ACCEPT,one,4); }
}

fn socket_nodelay(fd:i32) {
    let one:i64=1;
    setsockopt(fd,6,1,one,4);
}
