// The portable launcher only wakes isolated interpreters. Batch assembly,
// context installation, reply ordering and epoch fences stay in kernels.
import std;
import os;
import transport;

root struct WorkerPool {
    count:i64=0,
    dir:u8[>..]=[],
    executable:u8[>..]=[],
    workers:Connection[16]=[Connection {};16],
    live:bool[16]=[false;16],
    failed:bool=false,
    child_root:u8[>..]=[],
}
var pool=WorkerPool {};

fn configure_workers(interactive:bool) {
    var setting:u8[>..]=[];
    if !host_env("PEN_KERNEL_WORKERS",setting) {
        if !interactive { return; }
        setting.append("auto");
    }
    if setting[..]=="auto" {
        pool.count=min(available_cpus(),8);
    } else {
        let n,ok=parse_int(setting);
        if ok && n>=0 { pool.count=min(n,16); }
    }
}

fn kernel_directory(dst:u8[>..]&) -> bool {
    if pool.count==0 { return false; }
    if pool.dir.len==0 {
        var folder:u8[>..]=[];
        if !current_program(pool.executable) || !temporary_root(folder) ||
           !temporary_folder(folder,".pen-kernels-",pool.dir) { return false; }
    }
    dst.append(pool.dir);
    return true;
}

fn wake_worker(path:const u8[:], message:const u8[:]) -> bool {
    let name=path[pool.dir.len+1..];
    if name=="start" { return !pool.failed; }
    if !starts_with(name,"wake-") || message.len!=8 || pool.failed { return false; }
    let lane,ok=parse_int(name[5..]);
    if !ok || lane<0 || lane>=pool.count { return false; }
    if !pool.live[lane] {
        let args:const u8[:][3]=["--kernel-worker",name[5..],pool.dir];
        if !open_command(pool.workers[lane],pool.executable,args) {
            pool.failed=true;
            return false;
        }
        pool.live[lane]=true;
    }
    if !device_write(pool.workers[lane],message) { pool.failed=true; return false; }
    return true;
}

fn pool_path(path:const u8[:]) -> bool {
    return pool.dir.len>0 && path.len>pool.dir.len && path[pool.dir.len]=='/' &&
           path[..pool.dir.len]==pool.dir[..];
}

// Detect an exited worker even if the host submits no more work. This
// makes all pending batches retire instead of waiting for a lost reply.
fn player_file_exists(path:const u8[:]) -> bool {
    if !pool_path(path) || path[pool.dir.len+1..]!="failed" { return file_exists(path); }
    if !pool.failed {
        for lane in pool.count {
            if pool.live[lane] && !worker_running(pool.workers[lane]) {
                release_worker(pool.workers[lane]);
                pool.live[lane]=false;
                pool.failed=true;
            }
        }
    }
    return pool.failed;
}

fn stop_workers() {
    if pool.dir.len==0 { return; }
    for lane in pool.count {
        if pool.live[lane] { stop_worker(pool.workers[lane]); }
    }
    var names:u8[>..]=[];
    if list_dir(pool.dir,names) {
        for name in split(names,'\n') {
            if name.len>0 { let _=delete_file(str(pool.dir,"/",name)); }
        }
    }
    let _=delete_dir(pool.dir);
}
