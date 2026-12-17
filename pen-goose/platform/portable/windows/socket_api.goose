// Winsock 2 byte transport. Keep SOCKETs at their native pointer width.
// The shared stream loop uses small descriptor indexes and POSIX poll bits.
import std;
import socket_options;
import socket_stream;

extern "ws2_32.dll" {
    fn WSAStartup(version:u16, info:u64&) -> i32;
    fn WSACleanup() -> i32;
    fn inet_pton(family:i32, src:const u8&, dst:u8&) -> i32;
    fn ws_socket(domain:i32, kind:i32, protocol:i32) -> u64 = "socket";
    fn closesocket(fd:u64) -> i32;
    fn ioctlsocket(fd:u64, cmd:u32, state:u32&) -> i32;
    fn ws_option(fd:u64, level:i32, option:i32, value:const i32&, size:i32) -> i32 = "setsockopt";
    fn ws_get(fd:u64, level:i32, option:i32, value:i32&, size:i32&) -> i32 = "getsockopt";
    fn ws_bind(fd:u64, addr:const u8&, len:i32) -> i32 = "bind";
    fn ws_name(fd:u64, addr:u8&, len:u32&) -> i32 = "getsockname";
    fn ws_connect(fd:u64, addr:const u8&, len:i32) -> i32 = "connect";
    fn ws_listen(fd:u64, backlog:i32) -> i32 = "listen";
    fn ws_accept(fd:u64, addr:u64, len:u64) -> u64 = "accept";
    fn ws_recv(fd:u64, dst:u8&, size:i32, flags:i32) -> i32 = "recv";
    fn ws_send(fd:u64, src:const u8&, size:i32, flags:i32) -> i32 = "send";
    fn ws_sendto(fd:u64, src:const u8&, size:i32, flags:i32, addr:const u8&, len:i32) -> i32 = "sendto";
    fn ws_recvfrom(fd:u64, dst:u8&, size:i32, flags:i32, addr:u8&, len:u32&) -> i32 = "recvfrom";
    fn WSAPoll(fds:u64&, count:u32, timeout:i32) -> i32;
}
extern "kernel32.dll" {
    fn input_handle(id:u32) -> u64 = "GetStdHandle";
    fn PeekNamedPipe(pipe:u64, buf:u64, size:u32, n:u64, available:u32&, remaining:u64) -> i32;
}

// Leave descriptor zero for the parent pipe, plus room for a listener
// and one pending accept beyond the maximum number of active peers.
const SOCK_COUNT: i64 = STREAM_CLIENTS+3;
const INVALID_SOCKET: u64 = 0xffffffffffffffff;
var handles: u64[SOCK_COUNT] = [INVALID_SOCKET; SOCK_COUNT];
var nonblocking: bool[SOCK_COUNT] = [false; SOCK_COUNT];

fn start_sockets() -> bool {
    var info:u64[64]=[0;64];
    return WSAStartup(0x0202,info[0])==0;
}
fn stop_sockets() { let _=WSACleanup(); }

fn reserve_socket(handle:u64) -> i32 {
    if handle==INVALID_SOCKET { return -1; }
    for i in 1..SOCK_COUNT {
        if handles[i]==INVALID_SOCKET {
            handles[i]=handle;
            nonblocking[i]=false;
            return i as i32;
        }
    }
    let _=closesocket(handle);
    return -1;
}

fn socket(domain:i32, kind:i32, protocol:i32) -> i32 {
    return reserve_socket(ws_socket(domain,kind,protocol));
}

fn socket_close(fd:i32) -> i32 {
    if fd<=0 { return -1; }
    let old=handles[fd];
    handles[fd]=INVALID_SOCKET;
    return closesocket(old);
}

fn socket_connect(fd:i32, addr:const u8&, len:u32) -> i32 {
    // SO_SNDTIMEO does not bound connect on Windows. The desktop
    // protocol gives an outbound connection three seconds.
    if !set_mode(fd,NONBLOCK) { return -1; }
    if ws_connect(handles[fd],addr,len as i32)!=0 {
        var wait:u64[2]=[handles[fd],0x10];
        if WSAPoll(wait[0],1,3000)<=0 || ((wait[1]>>16)&0x17)!=0x10 { return -1; }
        var error_code:i32=0;
        var size:i32=4;
        if ws_get(handles[fd],0xffff,0x1007,error_code,size)!=0 || error_code!=0 { return -1; }
    }
    return if set_mode(fd,0) { 0 } else { -1 };
}
fn socket_bind(fd:i32, addr:const u8&, len:u32) -> i32 {
    return ws_bind(handles[fd],addr,len as i32);
}
fn getsockname(fd:i32, addr:u8&, len:u32&) -> i32 { return ws_name(handles[fd],addr,len); }
fn listen(fd:i32, backlog:i32) -> i32 { return ws_listen(handles[fd],backlog); }
fn accept(fd:i32, addr:u64, len:u64) -> i32 {
    return reserve_socket(ws_accept(handles[fd],addr,len));
}

fn socket_timeout(fd:i32, seconds:i64, reading:bool) {
    let ms=(seconds*1000) as i32;
    let _=ws_option(handles[fd],0xffff,if reading { 0x1006 } else { 0x1005 },ms,4);
}

fn listener_options(fd:i32, local:bool) {
    // SO_REUSEADDR on Windows would also allow sharing a live listener.
    let one:i32=1;
    let _=ws_option(handles[fd],0xffff,-5,one,4); // SO_EXCLUSIVEADDRUSE
}
fn socket_nodelay(fd:i32) {
    let one:i32=1;
    let _=ws_option(handles[fd],6,1,one,4);
}

fn set_mode(fd:i32, flags:i32) -> bool {
    let want=(flags&NONBLOCK)!=0;
    if nonblocking[fd]==want { return true; }
    var mode:u32=if want { 1 } else { 0 };
    if ioctlsocket(handles[fd],0x8004667e,mode)!=0 { return false; }
    nonblocking[fd]=want;
    return true;
}

fn send(fd:i32, src:const u8&, size:u64, flags:i32) -> i64 {
    if !set_mode(fd,flags) { return -1; }
    return ws_send(handles[fd],src,size as i32,0) as i64;
}
fn recv(fd:i32, dst:u8&, size:u64, flags:i32) -> i64 {
    if !set_mode(fd,flags) { return -1; }
    return ws_recv(handles[fd],dst,size as i32,0) as i64;
}
fn sendto(fd:i32, src:const u8&, size:u64, flags:i32, addr:const u8&, len:u32) -> i64 {
    if !set_mode(fd,flags) { return -1; }
    return ws_sendto(handles[fd],src,size as i32,0,addr,len as i32) as i64;
}
fn recvfrom(fd:i32, dst:u8&, size:u64, flags:i32, addr:u8&, len:u32&) -> i64 {
    if !set_mode(fd,flags) { return -1; }
    return ws_recvfrom(handles[fd],dst,size as i32,0,addr,len) as i64;
}

fn socket_poll(fds:i32[:], ms:i32) -> i32 {
    // WSAPOLLFD is a SOCKET followed by two 16-bit masks and padding.
    // Ignore empty slots and monitor the parent pipe independently.
    var batch:u64[2*SOCK_COUNT]=[0;2*SOCK_COUNT];
    var offsets:i64[SOCK_COUNT]=[0;SOCK_COUNT];
    var count:i64=0;
    for i in fds.len/2 {
        let fd=fds[2*i];
        let at=2*i+1;
        let interest=fds[at]&65535;
        fds[at]=interest;
        if fd<=0 || interest==0 { continue; }
        offsets[count]=at;
        batch[2*count]=handles[fd];
        if (interest&1)!=0 { batch[2*count+1]=0x100; } // POLLRDNORM
        if (interest&4)!=0 { batch[2*count+1]|=0x10; } // POLLWRNORM
        count+=1;
    }
    if count==0 { return 0; }
    var ready:i32=0;
    loop {
        if ms!=0 && fds[0]==0 {
            var n:u32=0;
            if PeekNamedPipe(input_handle(0xfffffff6),0,0,0,n,0)==0 || n!=0 {
                fds[1]|=1<<16;
                return 1;
            }
        }
        ready=WSAPoll(batch[0],count as u32,if ms<0 { 250 } else { ms });
        if ready!=0 || ms>=0 { break; }
    }
    if ready<=0 { return ready; }
    for i in count {
        let events=(batch[2*i+1]>>16)&65535;
        let at=offsets[i];
        if (events&0x100)!=0 { fds[at]|=1<<16; }
        if (events&0x10)!=0 { fds[at]|=4<<16; }
        if (events&7)!=0 { fds[at]|=8<<16; }
    }
    return ready;
}
