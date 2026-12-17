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
    var vars:const u8[:][>..]=[];
    return open_tool(conn,path,words,vars,"","");
}

extern "libSystem.B.dylib" {
    fn spawn_explicit(pid:i32&, file:const u8&, actions:u64&, attributes:u64&, argv:const u64&, vars:const u64&) -> i32 = "posix_spawn";
}

fn open_tool(conn:Connection&, path:const u8[:], words:const u8[:][:], vars:const u8[:][:],
             cwd:const u8[:], err_path:const u8[:]) -> bool {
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
            ready=posix_spawnattr_setflags(attrs,0x4000)==0;
            if cwd.len==0 {
                ready=ready && posix_spawn_file_actions_addinherit_np(actions,2)==0 &&
                      posix_spawn(conn.pid,file[0],actions,attrs,argv[0],environ)==0;
            } else {
                let folder=str(cwd,"\0");
                let errors=str(err_path,"\0");
                var names:u8[>..]=[];
                for word in vars { names.append(word); names.push(0); }
                var pointers:u64[>..]=[];
                var offset:i64=0;
                for word in vars {
                    pointers.push(host_address(names[offset]));
                    offset+=word.len+1;
                }
                pointers.push(0);
                ready=ready && posix_spawn_file_actions_addchdir_np(actions,folder[0])==0 &&
                      posix_spawn_file_actions_addopen(actions,2,errors[0],0x601,384)==0 &&
                      spawn_explicit(conn.pid,file[0],actions,attrs,argv[0],pointers[0])==0;
            }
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

// Polling the pipe ends let a compiler deliver a short reply without
// closing stdout and bound the whole operation to the plugin deadline.
extern "libSystem.B.dylib" {
    fn posix_spawn_file_actions_addchdir_np(actions:u64&, dir:const u8&) -> i32;
    fn posix_spawn_file_actions_addopen(actions:u64&, fd:i32, path:const u8&, flags:i32, mode:u16) -> i32;
    fn tool_poll(fd:i32&, count:u32, timeout:i32) -> i32 = "poll";
    fn change_mode(path:const u8&, mode:u16) -> i32 = "chmod";
    fn file_info(path:const u8&, attrs:const u32&, data:u32&, n:u64, flags:u64) -> i32 = "getattrlist";
}


fn tool_file_size(path:const u8[:]) -> i64 {
    let name=str(path,"\0");
    // ATTR_FILE_DATALENGTH follows the four-byte returned length.
    let attrs:u32[6]=[5,0,0,0,0x200,0];
    var data:u32[3]=[0;3];
    if file_info(name[0],attrs[0],data[0],12,1)!=0 || data[0]!=12 { return -1; }
    return ((data[2] as i64)<<32) | (data[1] as i64);
}
fn set_program_mode(path:const u8[:]) -> bool {
    let name=str(path,"\0");
    return change_mode(name[0],493)==0;
}

fn tool_ready(fd:i32, event:i32, end:i64) -> bool {
    while true {
        let ms=(end-clock_ns()+999999)/1000000;
        if ms<=0 { return false; }
        // struct pollfd { int fd; short events, revents; }
        var info:i32[2]=[fd,event];
        let count=tool_poll(info[0],1,min(2147483647,ms) as! i32);
        if count>=0 || !interrupted() { return count>0; }
    }
    return false;
}
fn tool_again() -> bool {
    var code:i32=0;
    let _=error_code(code,sys_errno(),4);
    return code==4 || code==35;
}
fn tool_read(conn:Connection, out:u8[>..]&, size:i64, ms:i64) -> bool {
    let end=clock_ns()+min(0xfffffffe,ms)*1000000;
    out.resize(size,0);
    while tool_ready(conn.read,1,end) {
        let n=recv_device(conn.read,out[0],size);
        if n<0 && tool_again() { continue; }
        out.resize(max(n,0),0);
        return true;
    }
    return false;
}
fn tool_write(conn:Connection, bytes:const u8[:], ms:i64) -> bool {
    let end=clock_ns()+min(0xfffffffe,ms)*1000000;
    var pos:i64=0;
    while pos<bytes.len {
        if !tool_ready(conn.write,4,end) { return false; }
        // The parent is the only writer. Keep each write within Darwin PIPE_BUF.
        let n=send_device(conn.write,bytes[pos],min(512,bytes.len-pos));
        if n<0 && tool_again() { continue; }
        if n<=0 { return false; }
        pos+=n;
    }
    return true;
}
fn tool_wait(conn:Connection, ms:i64) -> i64 {
    let end=clock_ns()+min(0xfffffffe,ms)*1000000;
    var status:i32=0;
    while true {
        let done=wait_child(conn.pid,status,1);
        if done==conn.pid {
            if (status&127)!=0 { return (128+(status&127)) as i64; }
            return ((status>>8)&255) as i64;
        }
        if done<0 && !interrupted() { return 1; }
        let remaining=(end-clock_ns()+999999)/1000000;
        if remaining<=0 { return -1; }
        sleep_ms(min(remaining,5));
    }
    return -1;
}
fn tool_close_input(conn:Connection&) { let _=shut(conn.write); conn.write=-1; }
fn tool_kill(conn:Connection) { let _=stop_child(conn.pid,9); }
fn tool_release(conn:Connection) {
    if conn.write>=0 { let _=shut(conn.write); }
    let _=shut(conn.read);
}

struct FileMetadata {
    kind: i64 = 0,
    size: i64 = 0,
    modified: i64 = 0,
    changed: i64 = 0,
    node: i64 = 0,
}

// getattrlist has a fixed format on both Darwin targets. Ask for the
// object type first and never traverse a symbolic link.
extern "libSystem.B.dylib" { fn file_times(name:const u8&, times:const i64&) -> i32 = "lutimes"; }
fn tool_stat(path:const u8[:]) -> FileMetadata {
    let name=str(path,"\0");
    let type_query:u32[6]=[5,8,0,0,0,0];
    var data:u32[16]=[0;16];
    if file_info(name[0],type_query[0],data[0],64,1)!=0 || data[0]!=8 { return FileMetadata {}; }
    if data[1]==2 { return FileMetadata { kind:2 }; }
    if data[1]!=1 { return FileMetadata { kind:3 }; }
    // Length, mtime, ctime, file id and data fork length, packed to 4 bytes.
    let fields:u32[6]=[5,0x02000c00,0,0,0x200,0];
    if file_info(name[0],fields[0],data[0],64,1)!=0 || data[0]!=52 { return FileMetadata {}; }
    var lane:i64[6]=[0;6];
    for i in 6 { lane[i]=((data[2*i+2] as i64)<<32)|(data[2*i+1] as i64); }
    return FileMetadata { kind:1, size:lane[5], modified:lane[0]*1000000000+lane[1],
        changed:lane[2]*1000000000+lane[3], node:lane[4] };
}
fn file_timestamp(path:const u8[:], seconds:i64) -> bool {
    let name=str(path,"\0");
    let times:i64[4]=[seconds,0,seconds,0];
    return file_times(name[0],times[0])==0;
}

// Keep compiler grants separate from commands run in the developer's
// environment. Redirect only the streams owned by this request.
extern "libSystem.B.dylib" {
    fn setenv(key:const u8&, value:const u8&, overwrite:i32) -> i32;
    fn unsetenv(key:const u8&) -> i32;
    fn mode_access(path:const u8&, mode:i32) -> i32 = "access";
}
fn program_variable(key:const u8[:], value:const u8[:], present:bool) -> bool {
    let name=str(key,"\0");
    if !present { return unsetenv(name[0])==0; }
    let text=str(value,"\0");
    return setenv(name[0],text[0],1)==0;
}
fn program_executable(path:const u8[:]) -> bool {
    let name=str(path,"\0");
    return mode_access(name[0],1)==0;
}
fn program_spawn(conn:Connection&, path:const u8[:], words:const u8[:][:],
                 cwd:const u8[:], capture:const u8[:], interactive:bool, log:bool, together:bool=false) -> bool {
    let file=str(path,"\0");
    let folder=str(cwd,"\0");
    let dest=str(capture,"\0");
    let nul="/dev/null\0";
    var bytes:u8[>..]=[];
    for word in words { bytes.append(word); bytes.push(0); }
    var argv:u64[>..]=[];
    argv.push(host_address(file[0]));
    var at:i64=0;
    for word in words {
        argv.push(host_address(bytes[at]));
        at+=word.len+1;
    }
    argv.push(0);
    var environ:u64=0;
    let _=load_env(environ,environ_address(),8);
    var actions:u64=0;
    if posix_spawn_file_actions_init(actions)!=0 { return false; }
    var attrs:u64=0;
    var ready=false;
    if posix_spawnattr_init(attrs)==0 {
        ready=posix_spawnattr_setflags(attrs,0x4000)==0 &&
              posix_spawn_file_actions_addchdir_np(actions,folder[0])==0 &&
              posix_spawn_file_actions_addinherit_np(actions,2)==0;
        if interactive { ready=ready && posix_spawn_file_actions_addinherit_np(actions,0)==0; }
        else { ready=ready && posix_spawn_file_actions_addopen(actions,0,nul[0],0,0)==0; }
        if capture.len!=0 { ready=ready && posix_spawn_file_actions_addopen(actions,1,dest[0],0x601,384)==0; }
        else if log { ready=ready && posix_spawn_file_actions_adddup2(actions,2,1)==0; }
        else { ready=ready && posix_spawn_file_actions_addinherit_np(actions,1)==0; }
        if together { ready=ready && posix_spawn_file_actions_adddup2(actions,1,2)==0; }
        ready=ready && posix_spawn(conn.pid,file[0],actions,attrs,argv[0],environ)==0;
        let _=posix_spawnattr_destroy(attrs);
    }
    let _=posix_spawn_file_actions_destroy(actions);
    return ready;
}
fn program_wait(conn:Connection) -> i64 {
    var status:i32=0;
    var done=wait_child(conn.pid,status,0);
    while done<0 && interrupted() { done=wait_child(conn.pid,status,0); }
    if done!=conn.pid { return 1; }
    if (status&127)!=0 { return (128+(status&127)) as i64; }
    return ((status>>8)&255) as i64;
}

fn program_close(conn:Connection) {}
extern "libSystem.B.dylib" {
    fn getpid() -> i32;
    fn getppid() -> i32;
    fn isatty(fd:i32) -> i32;
}
fn interactive_player() -> bool { return isatty(0)!=0 && isatty(1)!=0; }
fn owner_set() -> bool { return program_variable("PEN_DEV_OWNER",str(getpid()),true); }
fn owner_clear() { let _=program_variable("PEN_DEV_OWNER","",false); }
fn owner_alive() -> bool {
    var name:u8[>..]=[];
    if !host_env("PEN_DEV_OWNER",name) { return true; }
    return str(getppid())[..]==name[..];
}


fn private_cache_root(folder:u8[>..]&) -> bool {
    if !host_env("HOME",folder) || folder.len==0 || folder[0]!='/' { return false; }
    folder.append("/Library/Caches");
    return true;
}
extern "libSystem.B.dylib" { fn cache_uid() -> u32 = "geteuid"; }
fn private_cache_folder(path:const u8[:]) -> bool {
    if !make_dir(path) || tool_stat(path).kind!=2 { return false; }
    let name=str(path,"\0");
    let fields:u32[6]=[5,0x00028000,0,0,0,0];
    var data:u32[3]=[0;3];
    return file_info(name[0],fields[0],data[0],12,1)==0 && data[0]==12 &&
           data[1]==cache_uid() && (data[2]&0x12)==0;
}
