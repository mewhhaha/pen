import std;
import os;

const DEVICE: const u8[:] = "pen-window";
const DEVICE_GPU: const u8[:] = "pen-window-gpu";
const GAME_PATH: const u8[:] = "../Resources/game";
struct Connection { read:i32 = -1, write:i32 = -1, pid:i32 = 0 }

// The child gets only its command and response ends of the pipes.
// Running it as a separate process keeps the Cocoa window on its main thread.
extern "libSystem.B.dylib" {
    fn make_pipe(pair:i32&) -> i32 = "pipe";
    fn shut(fd:i32) -> i32 = "close";
    fn send_device(fd:i32, p:const u8&, n:i64) -> i64 = "write";
    fn recv_device(fd:i32, p:u8&, n:i64) -> i64 = "read";
    fn posix_spawn_file_actions_init(actions:u64&) -> i32;
    fn posix_spawn_file_actions_destroy(actions:u64&) -> i32;
    fn posix_spawn_file_actions_adddup2(actions:u64&, fd:i32, to:i32) -> i32;
    fn posix_spawn_file_actions_addclose(actions:u64&, fd:i32) -> i32;
    fn posix_spawn(pid:i32&, file:const u8&, actions:u64&, attributes:u64, argv:const u64&, environ:u64) -> i32;
    fn wait_child(pid:i32, status:i32&, opts:i32) -> i32 = "waitpid";
    fn environ_address() -> u64 = "_NSGetEnviron";
    fn load_env(dst:u64&, addr:u64, n:u64) -> u64 = "memcpy";
    fn signals(num:i32, handler:u64) -> u64 = "signal";
    fn sys_errno() -> u64 = "__error";
    fn error_code(dst:i32&, addr:u64, n:u64) -> u64 = "memcpy";
}

extern fn host_address(p:const u8&) -> u64;
extern fn resolve_absolute(path:const u8[:], out:u8[:]) -> i64 = "gs_os_realpath";

fn canonical(path:const u8[:], out:u8[>..]&) -> bool {
    out.resize(4096,0);
    let n=resolve_absolute(path,out[..]);
    if n<=0 { out.clear(); return false; }
    out.resize(n,0);
    return true;
}

fn interrupted() -> bool {
    var code:i32=0;
    let _=error_code(code,sys_errno(),4);
    return code==4;
}

fn open_device(conn:Connection&, path:const u8[:], headless:bool) -> bool {
    var input:i32[2]=[-1,-1];
    var output:i32[2]=[-1,-1];
    if make_pipe(input[0])!=0 { return false; }
    if make_pipe(output[0])!=0 {
        for fd in input { let _=shut(fd); }
        return false;
    }
    let file=str(path,"\0");
    let flag="--headless\0";
    var environ:u64=0;
    let _=load_env(environ,environ_address(),8);
    let argv:u64[3]=[host_address(file[0]), if headless { host_address(flag[0]) } else { 0 },0];
    var actions:u64=0;
    var ready=posix_spawn_file_actions_init(actions)==0;
    if ready {
        ready=posix_spawn_file_actions_adddup2(actions,input[0],0)==0 &&
              posix_spawn_file_actions_adddup2(actions,output[1],1)==0;
        for fd in input { if fd>1 && posix_spawn_file_actions_addclose(actions,fd)!=0 { ready=false; } }
        for fd in output { if fd>1 && posix_spawn_file_actions_addclose(actions,fd)!=0 { ready=false; } }
        if ready { ready=posix_spawn(conn.pid,file[0],actions,0,argv[0],environ)==0; }
        let _=posix_spawn_file_actions_destroy(actions);
    }
    let _=shut(input[0]); let _=shut(output[1]);
    if !ready { let _=shut(input[1]); let _=shut(output[0]); return false; }
    let _=signals(13,1); // Treat a closed pipe as a failed write.
    conn.read=output[0]; conn.write=input[1];
    return true;
}

fn device_read(conn:Connection, out:u8[>..]&, size:i64) -> bool {
    if size<=0 { return false; }
    out.resize(min(size,65536),0);
    var n=recv_device(conn.read,out[0],out.len);
    while n<0 && interrupted() { n=recv_device(conn.read,out[0],out.len); }
    if n<=0 { out.clear(); return false; }
    out.resize(n,0);
    return true;
}

fn device_write(conn:Connection, bytes:const u8[:]) -> bool {
    var pos:i64=0;
    while pos<bytes.len {
        let n=send_device(conn.write,bytes[pos],bytes.len-pos);
        if n<0 && interrupted() { continue; }
        if n<=0 { return false; }
        pos+=n;
    }
    return true;
}

fn close_device(conn:Connection) -> bool {
    let _=shut(conn.write); let _=shut(conn.read);
    var status:i32=1;
    var id=wait_child(conn.pid,status,0);
    while id<0 && interrupted() { id=wait_child(conn.pid,status,0); }
    return id==conn.pid && status==0;
}

fn host_args() -> u8[:][>..] { return args(); }

fn host_env(name:const u8[:], out:u8[>..]&) -> bool { return env(name,out); }
