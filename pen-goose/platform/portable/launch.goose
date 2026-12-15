import std;
import os;
import transport;

root struct Desktop {
    process: Connection = Connection {},
    connected: bool = false,
    gpu: bool = false,
    words: u8[>..] = [],
    ends: i64[>..] = [],
}
var desktop = Desktop {};
let report_system = embed_file("platform.txt");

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
    if name=="PEN_GPU_PIPE" {
        if desktop.gpu { out.push('1'); return true; }
        return false;
    }
    if name=="PEN_REPORT_SYSTEM" { out.append(report_system); return true; }
    return host_env(name,out);
}

fn start_player() {
    var dir = resource_dir();
    for i in dir.len { if dir[i]==92 { dir[i]='/'; } }
    let argv = host_args();
    let gpu_path=str(dir,DEVICE_GPU);
    let sdl_path=str(dir,DEVICE);
    let installed_gpu=file_exists(gpu_path);
    var headless=false;
    var request=false;
    var software=false;
    var help=false;
    var game=false;
    var window=false;
    for word in argv {
        if word=="--headless" { headless=true; }
        if word=="--window" { window=true; }
        if word=="--gpu" { request=true; }
        if word=="--software" { software=true; }
        if word=="--help" { help=true; }
        if word=="--game" { game=true; }
    }
    if argv.len==0 { exit(1); }
    push_arg(argv[0]);
    if help { push_arg("--help"); return; }
    if !window && !installed_gpu && !file_exists(sdl_path) { headless=true; }
    desktop.gpu=request || (!headless && installed_gpu && !software);
    if !headless { push_arg("--window"); }
    if desktop.gpu { push_arg("--gpu"); }
    if !game {
        push_arg("--game");
        push_arg(str(dir,GAME_PATH));
    }
    for i in 1..argv.len {
        let v=argv[i];
        if v!="--headless" && v!="--window" && v!="--gpu" && v!="--software" { push_arg(v); }
    }
    if !headless || desktop.gpu {
        let device=if desktop.gpu { gpu_path[..] } else { sdl_path[..] };
        if !file_exists(device) || !open_device(desktop.process,device,headless) {
            write_stderr(str("cannot start display device ",device,"\n"));
            exit(1);
        }
        desktop.connected=true;
    }
}

fn stop_player(status: i64) {
    if desktop.connected {
        desktop.connected=false;
        if !close_device(desktop.process) && status==0 { exit(1); }
    }
    exit(status);
}
