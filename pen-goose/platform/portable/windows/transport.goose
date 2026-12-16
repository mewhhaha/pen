// Parent ends of the two device pipes are never inherited by the child.
import std;
import os;

const DEVICE: const u8[:] = "pen-window.exe";
const DEVICE_GPU: const u8[:] = "pen-window-gpu.exe";
const NETWORK_DEVICE: const u8[:] = "pen-socket.exe";
const GUEST: const u8[:] = "pen-guest.exe";
const GUEST_LIBRARY: const u8[:] = "guest.dll";
const GAME_PATH: const u8[:] = "game";
struct Connection { read: u64 = 0, write: u64 = 0, process: u64 = 0, timeout_ms:u32 = 0 }

extern "kernel32.dll" {
    fn MultiByteToWideChar(cp:u32, flags:u32, p:const u8&, len:i32, out:u16&, n:i32) -> i32;
    fn WideCharToMultiByte(cp:u32, flags:u32, p:const u16&, len:i32, out:u8&, n:i32, replacement:u64, changed:u64) -> i32;
    fn GetFullPathNameW(name:const u16&, n:u32, out:u16&, last:u64) -> u32;
    fn CreatePipe(reader:u64&, writer:u64&, attr:const u64&, size:u32) -> i32;
    fn SetHandleInformation(handle:u64, mask:u32, value:u32) -> i32;
    fn GetStdHandle(id:u32) -> u64;
    fn CreateProcessW(path:const u16&, cmd:u16&, process:u64, thread:u64, inherit:i32,
                      flags:u32, envp:u64, cwd:u64, start:u64&, info:u64&) -> i32;
    fn CreateNamedPipeW(name:const u16&, mode:u32, access:u32, instances:u32, send:u32, receive:u32, wait:u32, attr:u64) -> u64;
    fn CreateFileW(name:const u16&, access:u32, share:u32, attr:const u64&, creation:u32, flags:u32, template:u64) -> u64;
    fn read_pending(fd:u64, p:u8&, n:u32, count:u32&, op:u64&) -> i32 = "ReadFile";
    fn GetLastError() -> u32;
    fn GetOverlappedResult(fd:u64, op:u64&, count:u32&, wait:i32) -> i32;
    fn CancelIoEx(fd:u64, op:u64&) -> i32;
    fn TerminateProcess(process:u64, status:u32) -> i32;
    fn ReadFile(handle:u64, p:u8&, n:u32, count:u32&, async_op:u64) -> i32;
    fn WriteFile(handle:u64, p:const u8&, n:u32, count:u32&, async_op:u64) -> i32;
    fn CloseHandle(handle:u64) -> i32;
    fn WaitForSingleObject(handle:u64, ms:u32) -> u32;
    fn GetExitCodeProcess(handle:u64, status:u32&) -> i32;
}

fn wide(text:const u8[:], out:u16[>..]&) -> bool {
    if text.len == 0 || text.len >= 32767 { return false; }
    for ch in text { if ch == 0 { return false; } }
    out.resize(text.len+1,0);
    let used = MultiByteToWideChar(65001,8,text[0],text.len as! i32,out[0],text.len as! i32);
    if used <= 0 { return false; }
    out.resize(used+1,0);
    return true;
}

fn canonical(path:const u8[:], out:u8[>..]&) -> bool {
    var p:u16[>..] = [];
    if !wide(path,p) { return false; }
    var buf:u16[>..] = [];
    buf.resize(32768,0);
    let n=GetFullPathNameW(p[0],32768,buf[0],0);
    if n==0 || n>=32768 { return false; }
    out.resize((n as i64)*3,0);
    let size=WideCharToMultiByte(65001,0,buf[0],n as! i32,out[0],out.len as! i32,0,0);
    if size<=0 { return false; }
    out.resize(size,0);
    for i in out.len { if out[i]==92 { out[i]='/'; } }
    return true;
}

fn close_handle(value:u64) { if value!=0 { let _=CloseHandle(value); } }

// Anonymous Windows pipes are synchronous. For a deadline-bound worker,
// make the parent's reply end overlapped so a stalled guest can be stopped
// without interrupting the player. The child still sees ordinary stdout.
fn reply_pipe(conn:Connection&, output:u64&, security:const u64&) -> bool {
    if conn.timeout_ms==0 {
        return CreatePipe(conn.read,output,security,65536)!=0 && SetHandleInformation(conn.read,1,0)!=0;
    }
    var name:u16[>..]=[];
    if !wide(str("\\\\.\\pipe\\pen-",random_seed()),name) { return false; }
    conn.read=CreateNamedPipeW(name[0],0x40080001,8,1,65536,65536,0,0);
    if conn.read==0xffffffffffffffff { conn.read=0; return false; }
    output=CreateFileW(name[0],0x40000000,0,security,3,128,0);
    if output==0xffffffffffffffff { output=0; return false; }
    return true;
}

fn open_device(conn:Connection&, path:const u8[:], arg:const u8[:], timeout_ms:u32=0) -> bool {
    let words:const u8[:][1]=[arg];
    return open_command(conn,path,words[..if arg.len==0 { 0 } else { 1 }],timeout_ms);
}

fn command_line(path:const u8[:], words:const u8[:][:], file:u16[>..]&, cmd:u16[>..]&) -> bool {
    // Give each argument its own quoted field using the Windows CRT
    // rules for runs of backslashes before quotes and at the end.
    var line:u8[>..]=[];
    line.push(34); line.append(path); line.push(34);
    for word in words {
        line.push(32); line.push(34);
        var slashes:i64=0;
        for c in word {
            if c==92 { slashes+=1; continue; }
            if c==34 { slashes=2*slashes+1; }
            for _ in slashes { line.push(92); }
            slashes=0;
            line.push(c);
        }
        for _ in 2*slashes { line.push(92); }
        line.push(34);
    }
    return wide(path,file) && wide(line,cmd);
}

fn open_command(conn:Connection&, path:const u8[:], words:const u8[:][:], timeout_ms:u32=0) -> bool {
    conn.timeout_ms=timeout_ms;
    var file:u16[>..] = [];
    var cmd:u16[>..] = [];
    if !command_line(path,words,file,cmd) { return false; }
    let security:u64[3] = [24,0,1];
    var input:u64=0;
    var output:u64=0;
    var startup:u64[13] = [0;13];
    var info:u64[3] = [0;3];
    let pipes=CreatePipe(input,conn.write,security[0],65536)!=0 &&
              SetHandleInformation(conn.write,1,0)!=0 &&
              reply_pipe(conn,output,security[0]);
    startup[0]=104;
    startup[7]=0x10000000000; // STARTF_USESTDHANDLES at byte 60.
    startup[10]=input;
    startup[11]=output;
    startup[12]=GetStdHandle(0xfffffff4);
    let started=pipes && CreateProcessW(file[0],cmd[0],0,0,1,0x08000000,0,0,startup[0],info[0])!=0;
    close_handle(input);
    close_handle(output);
    if !started {
        close_handle(conn.read);
        close_handle(conn.write);
        return false;
    }
    conn.process=info[0];
    close_handle(info[1]);
    return true;
}

fn device_read(conn:Connection, out:u8[>..]&, size:i64) -> bool {
    if size<=0 { return false; }
    out.resize(min(size,65536),0);
    var n:u32=0;
    if conn.timeout_ms==0 {
        if ReadFile(conn.read,out[0],out.len as! u32,n,0)==0 { out.clear(); return false; }
    } else {
        var op:u64[4]=[0;4];
        if read_pending(conn.read,out[0],out.len as! u32,n,op[0])==0 {
            if GetLastError()!=997 { out.clear(); return false; }
            if WaitForSingleObject(conn.read,conn.timeout_ms)!=0 {
                let _=CancelIoEx(conn.read,op[0]);
                let _=GetOverlappedResult(conn.read,op[0],n,1);
                let _=TerminateProcess(conn.process,142);
                out.clear();
                return false;
            }
            if GetOverlappedResult(conn.read,op[0],n,0)==0 { out.clear(); return false; }
        }
    }
    out.resize(n,0);
    return n!=0;
}

fn device_write(conn:Connection, bytes:const u8[:]) -> bool {
    var pos:i64=0;
    while pos<bytes.len {
        var n:u32=0;
        if WriteFile(conn.write,bytes[pos],min(1048576,bytes.len-pos) as! u32,n,0)==0 || n==0 { return false; }
        pos+=n;
    }
    return true;
}

fn close_device(conn:Connection, wait_ms:u32=15000) -> i64 {
    close_handle(conn.write);
    close_handle(conn.read);
    var status:u32=1;
    let ended=WaitForSingleObject(conn.process,wait_ms)==0 && GetExitCodeProcess(conn.process,status)!=0;
    close_handle(conn.process);
    return if ended { status as i64 } else { -1 };
}

// The C process entry supplies argv in the active code page. Read the
// UTF-16 command line directly so paths survive on non-UTF-8 systems.
extern "kernel32.dll" {
    fn GetCommandLineW() -> u64;
    fn LocalFree(handle:u64) -> u64;
    fn GetUserDefaultLocaleName(p:u16&, n:i32) -> i32;
    fn argument_utf8(cp:u32, flags:u32, p:u64, len:i32, out:u8&, n:i32, replacement:u64, changed:u64) -> i32 = "WideCharToMultiByte";
}
extern "shell32.dll" { fn CommandLineToArgvW(cmd:u64, count:i32&) -> u64; }
extern "ucrtbase.dll" { fn copy_arg(dst:u64&, src:u64, n:u64) -> u64 = "memcpy"; }

var command_bytes:u8[>..]=[];

fn host_args() -> u8[:][>..] {
    var count:i32=0;
    let words=CommandLineToArgvW(GetCommandLineW(),count);
    if words==0 { exit(1); }
    var out:u8[:][>..]=[];
    for i in count as i64 {
        var address:u64=0;
        var probe:u8=0;
        let _=copy_arg(address,words+(i as u64)*8,8);
        let n=argument_utf8(65001,0,address,-1,probe,0,0,0);
        if n<=0 { exit(1); }
        let start=command_bytes.len;
        var text:u8[>..]=[];
        text.resize(n as i64,0);
        if argument_utf8(65001,0,address,-1,text[0],n,0,0)!=n { exit(1); }
        command_bytes.append(text[..text.len-1]);
        out.push(command_bytes[start..]);
    }
    let _=LocalFree(words);
    return out;
}

fn host_env(name:const u8[:], out:u8[>..]&) -> bool {
    if name=="LC_ALL" || name=="LC_MESSAGES" || name=="LANG" {
        if name!="LC_ALL" { return false; }
        var locale:u16[85]=[0;85];
        let n=GetUserDefaultLocaleName(locale[0],85);
        if n<=1 || n>85 { return false; }
        for i in (n as i64)-1 { out.push(locale[i] as! u8); }
        return true;
    }
    return env(name,out);
}

const PATH_SEPARATOR:u8 = 59;
const PROGRAM_SUFFIX:const u8[:] = ".exe";

extern "kernel32.dll" { fn CreateDirectoryW(path:const u16&, attr:u64) -> i32; }

fn temporary_folder(parent:const u8[:], prefix:const u8[:], dir:u8[>..]&) -> bool {
    for _ in 8 {
        let path=str(parent,"/",prefix,random_seed());
        var native:u16[>..]=[];
        if !wide(path,native) { return false; }
        if CreateDirectoryW(native[0],0)!=0 { dir.append(path); return true; }
        if GetLastError()!=183 { return false; }
    }
    return false;
}

const DISCARD_FILE:const u8[:] = "NUL";
extern "kernel32.dll" { fn executable_path(module:u64, path:u16&, n:u32) -> u32 = "GetModuleFileNameW"; }

fn current_program(out:u8[>..]&) -> bool {
    var name:u16[>..]=[];
    name.resize(32768,0);
    let n=executable_path(0,name[0],32768);
    if n==0 || n>=32768 { return false; }
    out.resize((n as i64)*3,0);
    let size=WideCharToMultiByte(65001,0,name[0],n as! i32,out[0],out.len as! i32,0,0);
    if size<=0 { out.clear(); return false; }
    out.resize(size,0);
    return true;
}

fn release_worker(conn:Connection) {
    close_handle(conn.write);
    close_handle(conn.read);
    close_handle(conn.process);
}

extern "kernel32.dll" {
    fn GetProcessAffinityMask(process:u64, process_mask:u64&, system_mask:u64&) -> i32;
    fn GetCurrentProcess() -> u64;
}

fn available_cpus() -> i64 {
    var active:u64=0;
    var all:u64=0;
    if GetProcessAffinityMask(GetCurrentProcess(),active,all)!=0 && active!=0 {
        return popcount(active) as i64;
    }
    return 2;
}
fn temporary_root(folder:u8[>..]&) -> bool {
    return host_env("TEMP",folder) && folder.len!=0;
}
fn worker_running(conn:Connection) -> bool { return WaitForSingleObject(conn.process,0)==258; }
fn stop_worker(conn:Connection) {
    let _=TerminateProcess(conn.process,0);
    let _=close_device(conn);
}

// Compiler processes have separate input and output deadlines, a private
// stderr file and an explicit working directory and environment.
extern "kernel32.dll" {
    fn spawn_explicit(path:const u16&, cmd:u16&, process:u64, thread:u64, inherit:i32,
                      flags:u32, envp:const u16&, cwd:const u16&, start:u64&, info:u64&) -> i32 = "CreateProcessW";
    fn write_pending(fd:u64, bytes:const u8&, n:u32, count:u32&, op:u64&) -> i32 = "WriteFile";
    fn GetFileAttributesExW(path:const u16&, level:u32, info:u32&) -> i32;
    fn SetFileTime(fd:u64, created:u64, accessed:u64, modified:const u64&) -> i32;
}

fn tool_file_size(path:const u8[:]) -> i64 {
    var p:u16[>..]=[];
    var info:u32[9]=[0;9];
    if !wide(path,p) || GetFileAttributesExW(p[0],0,info[0])==0 { return -1; }
    return ((info[7] as i64)<<32) | (info[8] as i64);
}
fn set_program_mode(path:const u8[:]) -> bool { return file_exists(path); }

fn tool_env_block(vars:const u8[:][:], environment:u16[>..]&) -> bool {
    for s in vars {
        var entry:u16[>..]=[];
        if !wide(s,entry) { return false; }
        environment.append(entry);
    }
    environment.push(0);
    if vars.len==0 { environment.push(0); }
    return true;
}

fn tool_input(conn:Connection&, input:u64&, security:const u64&) -> bool {
    var name:u16[>..]=[];
    if !wide(str("\\\\.\\pipe\\pen-",random_seed()),name) { return false; }
    conn.write=CreateNamedPipeW(name[0],0x40080002,8,1,65536,65536,0,0);
    if conn.write==0xffffffffffffffff { conn.write=0; return false; }
    input=CreateFileW(name[0],0x80000000,0,security,3,128,0);
    if input==0xffffffffffffffff { input=0; return false; }
    return true;
}

fn open_tool(conn:Connection&, path:const u8[:], words:const u8[:][:], vars:const u8[:][:],
             cwd:const u8[:], err_path:const u8[:]) -> bool {
    var file:u16[>..]=[];
    var cmd:u16[>..]=[];
    var dir:u16[>..]=[];
    var environment:u16[>..]=[];
    var err:u16[>..]=[];
    if !command_line(path,words,file,cmd) || !wide(cwd,dir) || !wide(err_path,err) || !tool_env_block(vars,environment) {
        return false;
    }
    let security:u64[3]=[24,0,1];
    let errors=CreateFileW(err[0],0x40000000,7,security[0],2,128,0);
    if errors==0xffffffffffffffff { return false; }
    conn.timeout_ms=1;
    var input:u64=0;
    var output:u64=0;
    let pipes=tool_input(conn,input,security[0]) && reply_pipe(conn,output,security[0]);
    var startup:u64[13]=[0;13];
    var info:u64[3]=[0;3];
    startup[0]=104;
    startup[7]=0x10000000000;
    startup[10]=input;
    startup[11]=output;
    startup[12]=errors;
    // CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT
    let ok=pipes && spawn_explicit(file[0],cmd[0],0,0,1,0x08000400,environment[0],dir[0],startup[0],info[0])!=0;
    close_handle(input);
    close_handle(output);
    close_handle(errors);
    if !ok {
        close_handle(conn.read);
        close_handle(conn.write);
        return false;
    }
    conn.process=info[0];
    close_handle(info[1]);
    return true;
}

fn tool_complete(handle:u64, op:u64[:], n:u32&, ms:i64) -> bool {
    if GetLastError()!=997 { n=0; return true; }
    if WaitForSingleObject(handle,min(0xfffffffe,ms) as! u32)!=0 {
        let _=CancelIoEx(handle,op[0]);
        let _=GetOverlappedResult(handle,op[0],n,1);
        return false;
    }
    if GetOverlappedResult(handle,op[0],n,0)==0 { n=0; }
    return true;
}

fn tool_read(conn:Connection, out:u8[>..]&, size:i64, ms:i64) -> bool {
    out.resize(size,0);
    var n:u32=0;
    var op:u64[4]=[0;4];
    if read_pending(conn.read,out[0],size as! u32,n,op[0])==0 && !tool_complete(conn.read,op[..],n,ms) { return false; }
    out.resize(n,0);
    return true;
}
fn tool_write(conn:Connection, bytes:const u8[:], ms:i64) -> bool {
    let end=clock_ns()+min(0xfffffffe,ms)*1000000;
    var pos:i64=0;
    while pos<bytes.len {
        var n:u32=0;
        var op:u64[4]=[0;4];
        let time=(end-clock_ns()+999999)/1000000;
        if time<=0 { return false; }
        if write_pending(conn.write,bytes[pos],min(1048576,bytes.len-pos) as! u32,n,op[0])==0 &&
           !tool_complete(conn.write,op[..],n,time) { return false; }
        if n==0 { return false; }
        pos+=n;
    }
    return true;
}
fn tool_wait(conn:Connection, ms:i64) -> i64 {
    var status:u32=0;
    if WaitForSingleObject(conn.process,min(0xfffffffe,ms) as! u32)!=0 { return -1; }
    if GetExitCodeProcess(conn.process,status)==0 || status>=999999999 { return 1; }
    return status as i64;
}
fn tool_close_input(conn:Connection&) { close_handle(conn.write); conn.write=0; }
fn tool_kill(conn:Connection) { let _=TerminateProcess(conn.process,142); }
fn tool_release(conn:Connection) { release_worker(conn); }

struct FileMetadata {
    kind: i64 = 0,
    size: i64 = 0,
    modified: i64 = 0,
    changed: i64 = 0,
    node: i64 = 0,
}

fn file_clock(low:u32, high:u32) -> i64 {
    let ticks=((high as i64)<<32) | (low as i64);
    return (ticks-116444736000000000)*100;
}
fn tool_stat(path:const u8[:]) -> FileMetadata {
    var p:u16[>..]=[];
    var data:u32[9]=[0;9];
    if !wide(path,p) || GetFileAttributesExW(p[0],0,data[0])==0 { return FileMetadata {}; }
    if (data[0] & 1024)!=0 { return FileMetadata { kind:3 }; } // reparse point
    if (data[0] & 16)!=0 { return FileMetadata { kind:2 }; }
    return FileMetadata { kind:1, size:((data[7] as i64)<<32) | (data[8] as i64),
        modified:file_clock(data[5],data[6]), changed:file_clock(data[1],data[2]) };
}
fn file_timestamp(path:const u8[:], seconds:i64) -> bool {
    if seconds<0 || seconds>0x7fffffffffffffff/10000000-11644473600 { return false; }
    var p:u16[>..]=[];
    if !wide(path,p) { return false; }
    let security:u64[3]=[24,0,0];
    let handle=CreateFileW(p[0],256,7,security[0],3,0x02200000,0);
    if handle==0xffffffffffffffff { return false; }
    let value=((seconds+11644473600)*10000000) as u64;
    let ok=SetFileTime(handle,0,0,value)!=0;
    close_handle(handle);
    return ok;
}

// Commands selected by the user inherit the CLI environment. Compiler
// plugin grants go through open_tool with a separate environment block.
extern "kernel32.dll" {
    fn create_local(path:const u16&, cmd:u16&, process:u64, thread:u64, inherit:i32,
                    flags:u32, envp:u64, cwd:const u16&, start:u64&, info:u64&) -> i32 = "CreateProcessW";
    fn change_variable(name:const u16&, value:const u16&) -> i32 = "SetEnvironmentVariableW";
    fn clear_variable(name:const u16&, value:u64) -> i32 = "SetEnvironmentVariableW";
}
fn program_variable(key:const u8[:], value:const u8[:], present:bool) -> bool {
    var name:u16[>..]=[];
    if !wide(key,name) { return false; }
    if !present { return clear_variable(name[0],0)!=0; }
    var strval:u16[>..]=[];
    if value.len==0 { strval.push(0); }
    else if !wide(value,strval) { return false; }
    return change_variable(name[0],strval[0])!=0;
}
fn program_executable(path:const u8[:]) -> bool {
    return ends_with(path,".exe") || ends_with(path,".EXE");
}
fn program_spawn(conn:Connection&, path:const u8[:], words:const u8[:][:],
                 cwd:const u8[:], capture:const u8[:], interactive:bool, log:bool, together:bool=false) -> bool {
    var file:u16[>..]=[];
    var cmd:u16[>..]=[];
    var dir:u16[>..]=[];
    var dest:u16[>..]=[];
    var nul:u16[>..]=[];
    if !command_line(path,words,file,cmd) || !wide(cwd,dir) || !wide("NUL",nul) ||
       (capture.len!=0 && !wide(capture,dest)) { return false; }
    let security:u64[3]=[24,0,1];
    let input=if interactive { GetStdHandle(0xfffffff6) }
              else { CreateFileW(nul[0],0x80000000,3,security[0],3,128,0) };
    if input==0xffffffffffffffff { return false; }
    let output=if capture.len!=0 { CreateFileW(dest[0],0x40000000,7,security[0],2,128,0) }
               else if log { GetStdHandle(0xfffffff4) } else { GetStdHandle(0xfffffff5) };
    var startup:u64[13]=[0;13];
    var info:u64[3]=[0;3];
    startup[0]=104;
    startup[7]=0x10000000000;
    startup[10]=input;
    startup[11]=output;
    startup[12]=if together { output } else { GetStdHandle(0xfffffff4) };
    let ok=output!=0xffffffffffffffff && create_local(file[0],cmd[0],0,0,1,0,0,dir[0],startup[0],info[0])!=0;
    if !interactive { close_handle(input); }
    if capture.len!=0 && output!=0xffffffffffffffff { close_handle(output); }
    if !ok { return false; }
    conn.process=info[0];
    close_handle(info[1]);
    return true;
}
fn program_wait(conn:Connection) -> i64 {
    let code=tool_wait(conn,0xfffffffe);
    close_handle(conn.process);
    return if code<0 { 1 } else { code };
}

fn program_close(conn:Connection) { close_handle(conn.process); }
extern "kernel32.dll" {
    fn GetConsoleMode(handle:u64, mode:u32&) -> i32;
    fn CreateEventW(attr:u64, manual:i32, initial:i32, name:const u16&) -> u64;
    fn OpenEventW(access:u32, inherit:i32, name:const u16&) -> u64;
}
fn interactive_player() -> bool {
    var flags:u32=0;
    return GetConsoleMode(GetStdHandle(0xfffffff6),flags)!=0 && GetConsoleMode(GetStdHandle(0xfffffff5),flags)!=0;
}
// A non-inherited named event exists exactly while the owning CLI runs.
// Watchers also exit if a hard stop skipped the normal stop marker.
var watch_event:u64=0;
fn owner_set() -> bool {
    let name=str("Local\\PenDev",random_seed());
    var wide_name:u16[>..]=[];
    if !wide(name,wide_name) { return false; }
    watch_event=CreateEventW(0,1,0,wide_name[0]);
    return watch_event!=0 && program_variable("PEN_DEV_OWNER",name,true);
}
fn owner_clear() { let _=program_variable("PEN_DEV_OWNER","",false); }
fn owner_alive() -> bool {
    var name:u8[>..]=[];
    if !host_env("PEN_DEV_OWNER",name) { return true; }
    var wide_name:u16[>..]=[];
    if !wide(name,wide_name) { return false; }
    let event=OpenEventW(0x100000,0,wide_name[0]);
    if event==0 { return false; }
    close_handle(event);
    return true;
}


fn private_cache_root(folder:u8[>..]&) -> bool {
    if !host_env("LOCALAPPDATA",folder) || folder.len<3 || folder[1]!=':' { return false; }
    for i in folder.len { if folder[i]==92 { folder[i]='/'; } }
    return folder[2]=='/';
}
fn private_cache_folder(path:const u8[:]) -> bool {
    return make_dir(path) && tool_stat(path).kind==2;
}
