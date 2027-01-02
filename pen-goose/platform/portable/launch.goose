import std;
import os;
import transport;
import binary;
import codec;
import delivery;
import cli;
import worker_pool;

// A packaged AOT guest has two independent slots so a checkpoint can
// be tried in a spare process. The host writes one request, then reads
// the whole reply on the same connection before switching devices.
struct GuestWorker {
    process: Connection = Connection {},
    running: bool = false,
    copied: bool = false,
}

// These names only identify in-process request channels. Each channel
// has one outstanding request. Netplay and a broadcast may run together.
const LINKS: const u8[:][2] = ["pen:link","pen:network"];
const LINK_FIRST: i64 = 3;

root struct Desktop {
    process: Connection = Connection {},
    connected: bool = false,
    gpu: bool = false,
    audio: bool = false,
    guest: GuestWorker[3] = [GuestWorker {}; 3],
    network_path: u8[>..] = [],
    links: Connection[2] = [Connection {}; 2],
    linked: bool[2] = [false; 2],
    active: i64 = -1,
    directory: u8[>..] = [],
    words: u8[>..] = [],
    ends: i64[>..] = [],
}
var desktop = Desktop {};
let report_system = embed_file("platform.txt");

fn guest_write(worker:GuestWorker&, dir:const u8[:], data:const u8[:]) -> bool {
    if worker.running { return device_write(worker.process,data); }
    // Both workers already point at the same immutable guest library.
    if data=="copy 0\n" { worker.copied=true; return true; }
    if data.len<8 || data[..6]!="reuse " || data[data.len-1]!='\n' { return false; }
    let flags=data[6..data.len-1];
    let code,ok=parse_int(flags);
    if !ok || code<0 || (code>>8)>4294967 { return false; }
    worker.process=Connection {};
    worker.running=open_device(worker.process,str(dir,"/",GUEST),flags,((code>>8)*1000) as! u32);
    return worker.running;
}

fn guest_read(worker:GuestWorker&, out:u8[>..]&, size:i64) -> bool {
    if worker.copied {
        worker.copied=false;
        if size!=4 { return false; }
        binary::write_u32le(out,0);
        return true;
    }
    if !worker.running { return false; }
    if device_read(worker.process,out,size) { return true; }
    let status=close_device(worker.process);
    worker.running=false;
    // Match the final status word emitted by the Linux launcher.
    if size!=4 { return false; }
    binary::write_u32le(out,if status==0 { 0 } else if status==142 { 0xfffffffc } else { 0xffffffff });
    return true;
}

fn player_write(path:const u8[:], data:const u8[:]) -> bool {
    if pool_path(path) { return wake_worker(path,data); }
    if path=="pen:reports" { return start_delivery(data); }
    if desktop.network_path.len>0 {
        for channel,i in LINKS {
            if path!=channel { continue; }
            if !desktop.linked[i] {
                if !open_device(desktop.links[i],desktop.network_path,"--link") { return false; }
                desktop.linked[i]=true;
            }
            desktop.active=LINK_FIRST+i;
            return device_write(desktop.links[i],data);
        }
    }
    if desktop.directory.len>0 {
        for i in desktop.guest.len {
            if path==str(desktop.directory,"/",i+1,"/requests") {
                desktop.active=i;
                return guest_write(desktop.guest[i],desktop.directory,data);
            }
        }
    }
    return write_file(path,data);
}

fn player_read(buf:u8[>..]&, size:i64) -> bool {
    if delivery.sending { return delivery_reply(buf,size); }
    if desktop.active>=LINK_FIRST { return device_read(desktop.links[desktop.active-LINK_FIRST],buf,size); }
    if desktop.active>=0 { return guest_read(desktop.guest[desktop.active],buf,size); }
    if desktop.connected { return device_read(desktop.process,buf,size); }
    return read_stdin(buf,size);
}

fn push_arg(word: const u8[:]) {
    desktop.words.append(word);
    desktop.ends.push(desktop.words.len);
}

fn player_arg(index:i64, out:u8[>..]&) {
    if index<0 || index>=desktop.ends.len { return; }
    let start=if index==0 { 0 } else { desktop.ends[index-1] };
    out.append(desktop.words[start..desktop.ends[index]]);
}

fn player_env(name:const u8[:], out:u8[>..]&) -> bool {
    if name=="PEN_LINK_PIPE" || name=="PEN_NET_PIPE" {
        if desktop.network_path.len==0 { return false; }
        out.append(LINKS[if name=="PEN_LINK_PIPE" { 0 } else { 1 }]);
        return true;
    }
    if name=="PEN_GUEST_AOT" {
        if desktop.directory.len==0 { return false; }
        out.append(desktop.directory);
        return true;
    }
    if name=="PEN_KERNEL_DIR" { return kernel_directory(out); }
    if name=="PEN_KERNEL_WORKERS" && pool.count>0 { format(out,pool.count); return true; }
    if name=="PEN_REPORTS_PIPE" {
        if delivery.sending { return false; }
        out.append("pen:reports");
        return true;
    }
    if name=="PEN_MOVIE_WORK" { return recording_work(out); }
    if name=="PEN_AUDIO_PIPE" {
        if desktop.audio { out.push('1'); return true; }
        return false;
    }
    if name=="PEN_GPU_PIPE" {
        if desktop.gpu { out.push('1'); return true; }
        return false;
    }
    if name=="PEN_REPORT_SYSTEM" { out.append(report_system); return true; }
    return host_env(name,out);
}

// Ask the same device that will own the Steam session. The probe checks
// the requested ID against local overrides before consulting the SDK.
fn restart_requested(device:const u8[:]) -> bool {
    var app:u8[>..]=[];
    var enabled:u8[>..]=[];
    if !host_env("PEN_STEAM_APP_ID",app) || app.len==0 ||
       (host_env("PEN_STEAM",enabled) && enabled[..]!="1") { return false; }
    var probe=Connection {};
    if !open_device(probe,device,"--steam-restart",15000) { return false; }
    var reply:u8[>..]=[];
    var part:u8[>..]=[];
    while reply.len<10 && device_read(probe,part,10-reply.len) { reply.append(part); }
    return close_device(probe)==0 && trim(reply)=="restarted";
}

// The player's devices sit beside its executable. resource_dir names
// Contents/Resources instead when the executable is in a macOS app.
fn player_folder() -> u8[>..] {
    var dir: u8[>..] = [];
    if !current_program(dir) { write_stderr("cannot locate the player\n"); exit(1); }
    for i in dir.len { if dir[i]==92 { dir[i]='/'; } }
    while dir.len>0 && dir[dir.len-1]!='/' { dir.pop(); }
    return dir;
}

fn start_player() {
    let dir = player_folder();
    let raw = host_args();
    if raw.len==4 && raw[1]=="--kernel-worker" {
        pool.child_root.append(raw[3]);
        for word in raw[..3] { push_arg(word); }
        return;
    }
    if raw.len==4 && raw[1]=="send-reports" {
        delivery.sending=true;
        for word in raw { push_arg(word); }
        return;
    }
    // The launcher needs paths such as --game=DIR and --record=FILE
    // before device selection. Leave invalid flags intact for the player.
    let packets=raw.len>1 && raw[1]=="packets";
    let command=if packets { "packets" } else { "-" };
    var argv: const u8[:][>..]=[];
    for word,i in raw {
        let key,value,has_value=split_once(word,'=');
        var split=false;
        if i!=0 && has_value && starts_with(key,"--") {
            for opt in CLI_OPTIONS {
                if opt.name==key && opt.value.len>0 && cli_allows(opt.commands,command) { split=true; break; }
            }
        }
        if split { argv.push(key); argv.push(value); }
        else { argv.push(word); }
    }
    let gpu_path=str(dir,DEVICE_GPU);
    let sdl_path=str(dir,DEVICE);
    let installed_gpu=file_exists(gpu_path);
    var headless=packets;
    var request=false;
    var software=false;
    var game=false;
    var window=false;
    for word in argv {
        if word=="--headless" { headless=true; }
        if word=="--window" { window=true; }
        if word=="--gpu" { request=true; }
        if word=="--software" { software=true; }
        if word=="--help" || word=="-h" || word=="--version" || word=="-V" {
            push_arg(argv[0]);
            push_arg(word);
            return;
        }
        if word=="--game" { game=true; }
    }
    if argv.len==0 { exit(1); }
    push_arg(argv[0]);
    if packets { push_arg("packets"); }
    for word,i in argv {
        if word=="--record" {
            if i+1>=argv.len { write_stderr("expected --record FILE\n"); exit(2); }
            select_recording(argv[i+1]);
        }
    }
    let sockets=str(dir,NETWORK_DEVICE);
    if file_exists(sockets) { desktop.network_path.append(sockets); }
    if file_exists(str(dir,"module.sha256")) {
        if !file_exists(str(dir,GUEST)) || !file_exists(str(dir,GUEST_LIBRARY)) {
            write_stderr("packaged AOT worker or guest library missing\n");
            exit(1);
        }
        desktop.directory.append(dir[..dir.len-1]);
        push_arg("--aot");
    }
    if !window && !installed_gpu && !file_exists(sdl_path) { headless=true; }
    configure_workers(!headless);
    desktop.gpu=request || (!headless && installed_gpu && !software);
    if !headless { push_arg("--window"); }
    if desktop.gpu { push_arg("--gpu"); }
    if !game {
        push_arg("--game");
        push_arg(str(dir,GAME_PATH));
    }
    for i in 1..argv.len {
        if packets && i==1 { continue; }
        let v=argv[i];
        if v!="--headless" && v!="--window" && v!="--gpu" && v!="--software" { push_arg(v); }
    }
    desktop.audio=headless && !desktop.gpu && recording.dest.len!=0 && file_exists(sdl_path);
    if !headless || desktop.gpu || desktop.audio {
        let device=if desktop.gpu { gpu_path[..] } else { sdl_path[..] };
        if !headless && restart_requested(device) { exit(0); }
        if !file_exists(device) || !open_device(desktop.process,device,if desktop.audio { "--audio" } else if headless { "--headless" } else { "" }) {
            write_stderr(str("cannot start display device ",device,"\n"));
            exit(1);
        }
        desktop.connected=true;
    }
}

fn stop_guests() {
    for i in desktop.guest.len {
        if desktop.guest[i].running {
            let _=close_device(desktop.guest[i].process);
            desktop.guest[i].running=false;
        }
    }
}

fn stop_player(status: i64) {
    stop_guests();
    stop_workers();
    if delivery.background { release_worker(delivery.worker); }
    for i in 2 {
        if desktop.linked[i] { let _=close_device(desktop.links[i]); }
    }
    if desktop.connected {
        desktop.connected=false;
        if close_device(desktop.process)!=0 && status==0 { exit(finish_recording(1)); }
    }
    exit(finish_recording(status));
}
