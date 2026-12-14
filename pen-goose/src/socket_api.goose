// Linux IPv4 and IPv6 socket calls shared by TCP and UDP devices.
import std;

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
    fn socket_poll(fds: i32&, count: u64, timeout: i32) -> i32 = "poll";
    fn socket_close(fd: i32) -> i32 = "close";
}

fn socket_address(host: const u8[:],family: i32,port: u32,addr: u8[:]) -> bool {
    addr[0] = family as u8;
    addr[2] = (port>>8) as u8;
    addr[3] = (port&255) as u8;
    let offset = if family == 2 { 4 } else { 8 };
    return inet_pton(family,host[0],addr[offset]) == 1;
}
