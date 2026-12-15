import std;
import os;

const DEVICE: const u8[:] = "pen-window";
const DEVICE_GPU: const u8[:] = "pen-window-gpu";
const NETWORK_DEVICE: const u8[:] = "pen-socket";
const GUEST: const u8[:] = "pen-guest";
const GUEST_LIBRARY: const u8[:] = "libguest.dylib";
const GAME_PATH: const u8[:] = "../Resources/game";
struct Connection { read:i32 = -1, write:i32 = -1, pid:i32 = 0 }

// The child gets only its command and response ends of the pipes.
// Running it as a separate process keeps the Cocoa window on its main thread.
extern "libSystem.B.dylib" {
    fn make_pipe(pair:i32&) -> i32 = "pipe";
    fn shut(fd:i32) -> i32 = "close";
    fn send_device(fd:i32, p:const u8&, n:i64) -> i64 = "write";
    fn recv_device(fd:i32, p:u8&, n:i64) -> i64 = "read";
    fn posix_spawn_file_actions_addinherit_np(actions:u64&, fd:i32) -> i32;
    fn posix_spawnattr_init(attributes:u64&) -> i32;
    fn posix_spawnattr_setflags(attributes:u64&, flags:i16) -> i32;
    fn posix_spawnattr_destroy(attributes:u64&) -> i32;
    fn posix_spawn_file_actions_init(actions:u64&) -> i32;
    fn posix_spawn_file_actions_destroy(actions:u64&) -> i32;
    fn posix_spawn_file_actions_adddup2(actions:u64&, fd:i32, to:i32) -> i32;
    fn posix_spawn(pid:i32&, file:const u8&, actions:u64&, attributes:u64&, argv:const u64&, environ:u64) -> i32;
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

fn open_device(conn:Connection&, path:const u8[:], arg:const u8[:], timeout_ms:u32=0) -> bool {
    let words:const u8[:][1]=[arg];
    return open_command(conn,path,words[..if arg.len==0 { 0 } else { 1 }],timeout_ms);
}

fn open_command(conn:Connection&, path:const u8[:], words:const u8[:][:], timeout_ms:u32=0) -> bool {
    var input:i32[2]=[-1,-1];
    var output:i32[2]=[-1,-1];
    if make_pipe(input[0])!=0 { return false; }
    if make_pipe(output[0])!=0 {
        for fd in input { let _=shut(fd); }
        return false;
    }
    let file=str(path,"\0");
    var bytes:u8[>..]=[];
    for word in words { bytes.append(word); bytes.push(0); }
    var environ:u64=0;
    let _=load_env(environ,environ_address(),8);
    var argv:u64[>..]=[];
    argv.push(host_address(file[0]));
    var at:i64=0;
    for word in words {
        argv.push(host_address(bytes[at]));
        at+=word.len+1;
    }
    argv.push(0);
    var actions:u64=0;
    var ready=posix_spawn_file_actions_init(actions)==0;
    if ready {
        ready=posix_spawn_file_actions_adddup2(actions,input[0],0)==0 &&
              posix_spawn_file_actions_adddup2(actions,output[1],1)==0;
        // POSIX_SPAWN_CLOEXEC_DEFAULT keeps a spare guest from holding
        // open the active guest's pipes. The child inherits stderr.
        var attrs:u64=0;
        ready=ready && posix_spawnattr_init(attrs)==0;
        if ready {
            ready=posix_spawnattr_setflags(attrs,0x4000)==0 &&
                  posix_spawn_file_actions_addinherit_np(actions,2)==0 &&
                  posix_spawn(conn.pid,file[0],actions,attrs,argv[0],environ)==0;
            let _=posix_spawnattr_destroy(attrs);
        }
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

fn close_device(conn:Connection, wait_ms:u32=15000) -> i64 {
    let _=shut(conn.write); let _=shut(conn.read);
    var status:i32=1;
    var id=wait_child(conn.pid,status,0);
    while id<0 && interrupted() { id=wait_child(conn.pid,status,0); }
    if id!=conn.pid { return -1; }
    if (status&127)!=0 { return (128+(status&127)) as i64; }
    return ((status>>8)&255) as i64;
}

fn host_args() -> u8[:][>..] { return args(); }

fn host_env(name:const u8[:], out:u8[>..]&) -> bool { return env(name,out); }

const PATH_SEPARATOR:u8 = 58;
const PROGRAM_SUFFIX:const u8[:] = "";

extern "libSystem.B.dylib" { fn mkdtemp(pattern:u8&) -> u64; }

fn temporary_folder(parent:const u8[:], prefix:const u8[:], dir:u8[>..]&) -> bool {
    var pattern=str(parent,"/",prefix,"XXXXXX\0");
    if mkdtemp(pattern[0])==0 { return false; }
    dir.append(pattern[..pattern.len-1]);
    return true;
}

const DISCARD_FILE:const u8[:] = "/dev/null";
extern "libSystem.B.dylib" { fn executable_path(path:u8&, n:u32&) -> i32 = "_NSGetExecutablePath"; }

fn current_program(out:u8[>..]&) -> bool {
    var name:u8[4096]=[0;4096];
    var n:u32=4096;
    if executable_path(name[0],n)!=0 { return false; }
    for c,i in name { if c==0 { return canonical(name[..i],out); } }
    return false;
}

fn release_worker(conn:Connection) {
    let _=shut(conn.write); let _=shut(conn.read);
    var status:i32=0;
    let _=wait_child(conn.pid,status,1); // WNOHANG at player shutdown
}

extern "libSystem.B.dylib" {
    fn sysctlbyname(name:const u8&, dst:i32&, n:u64&, src:u64, len:u64) -> i32;
    fn stop_child(pid:i32, sig:i32) -> i32 = "kill";
}
fn available_cpus() -> i64 {
    let name="hw.activecpu\0";
    var n:u64=4;
    var active:i32=0;
    if sysctlbyname(name[0],active,n,0,0)==0 && active>0 { return active as i64; }
    return 2;
}

fn temporary_root(folder:u8[>..]&) -> bool {
    if !host_env("TMPDIR",folder) || folder.len==0 { folder.append("/var/tmp"); }
    return true;
}

fn worker_running(conn:Connection) -> bool {
    var status:i32=0;
    var id=wait_child(conn.pid,status,1);
    while id<0 && interrupted() { id=wait_child(conn.pid,status,1); }
    return id==0;
}
fn stop_worker(conn:Connection) {
    let _=stop_child(conn.pid,15);
    let _=close_device(conn);
}
