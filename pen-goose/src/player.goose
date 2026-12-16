import engine from "../platform/native";
// Shipping entry point. The package contains only the player and game data.
import std;
import cli;
import version;
import os;
import commands;
import bench;
import worker_package;
import options;
import desktop;
import audio_monitor;
import patch;
import launcher;
import report_transport;
import assets;

fn main() {
    if arg_count() == 4 {
        var op: u8[>..] = [];
        arg(1,op);
        if op[..] == "send-reports" {
            var game: u8[>..] = [];
            var data: u8[>..] = [];
            arg(2,game);
            arg(3,data);
            deliver_reports(game,data);
            return;
        }
    }
    if arg_count() == 3 {
        var command: u8[>..] = [];
        arg(1,command);
        if command[..] == "--kernel-worker" { exit(kernel_worker()); }
        if command[..] == "check-workers" {
            var dir: u8[>..] = [];
            arg(2,dir);
            exit(check_workers(dir));
        }
        if command[..] == "apply" {
            var pipe: u8[>..] = [];
            if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" {
                write_stderr("use ./play apply PATCH\n"); exit(1);
            }
            var file: u8[>..] = [];
            var exe: u8[>..] = [];
            arg(0,exe);
            arg(2,file);
            let applied = apply_patch(file,path_dir(exe));
            finish_launch();
            exit(if applied { 0 } else { 1 });
        }
    }
    let argv = args();
    let packets = argv.len > 1 && argv[1] == "packets";
    let status = if packets { cli_check(argv,"packets","DIR",2) } else { cli_check(argv,"-","",1) };
    if status == CLI_INVALID { exit(1); }
    if status == CLI_VERSION {
        print("pen-goose ",PEN_VERSION," (Goose + wtime-aot)");
        return;
    }
    var opts = RunOpts {startup:startup_begin(),packaged:true,shipping:true};
    opts.game_dir.append("game");
    var i: i64 = if packets { 2 } else { 1 };
    while i < arg_count() {
        var flag: u8[>..] = [];
        arg(i,flag);
        if packets && (flag.len == 0 || flag[0] != '-' || cli_option_name(flag) == "--out") {
            if cli_option_name(flag) == "--out" { i += 1; }
            if opts.packets_dir.len == 0 { arg(i,opts.packets_dir); }
            i += 1;
            continue;
        }
        if flag[..] == "--window" { opts.headless = false; i += 1; continue; }
        if flag[..] == "--overlap" { opts.overlap = true; i += 1; continue; }
        if flag[..] == "--no-wasm-cache" { opts.no_wasm_cache = true; i += 1; continue; }
        if flag[..] == "--aot" { opts.aot = true; i += 1; continue; }
        if flag[..] == "--gpu" || flag[..] == "--software" {
            var device: u8[>..] = [];
            if opts.headless && (!env("PEN_GPU_PIPE",device) || device[..] != "1") {
                write_stderr("use the play launcher with a GPU build\n"); exit(1);
            }
            opts.gpu = true;
            i += 1;
            continue;
        }
        if flag[..] == "--clipboard" && !opts.headless { opts.clipboard = true; i += 1; continue; }
        if flag[..] == "--game" && i+1 < arg_count() {
            opts.game_dir.clear();
            arg(i+1,opts.game_dir);
            i += 2;
            continue;
        }
        if flag[..] == "--headless" && opts.headless { i += 1; continue; }
        if flag[..] == "--verbose" || flag[..] == "-v" { opts.verbose = true; i += 1; continue; }
        if flag[..] == "--help" || flag[..] == "-h" {
            print("Usage: ./pen --allow-files . -- [--frames N] [--size WxH] [--screenshot FILE] [--script STEPS] [--data DIR] [--history] [--gpu --frame-budget MS] [--trace FILE] [--record-input FILE | --replay FILE]");
            print("  packets DIR                   Save the game's input, render packets and snapshot");
            print("  --game DIR                    Read a game bundle from DIR");
            print("  --assets DIR                  Use an alternate asset directory");
            print("  --scene FILE                  Read and edit this scene in place");
            print("  --record FILE [--mute]        Record an MP4, MKV or WebM movie with ffmpeg");
            print("  --settle | --no-settle        Prepare assets before play or start immediately");
            print("  --fps RATE                    Fixed simulation rate and desktop pacing");
            print("  --audio-buffer N              Request an audio buffer in samples");
            print("  --net SPEC  Play over UDP or a TCP relay.");
            print("  --devtools-listen ADDRESS     Answer dev tools requests over TCP");
            print("  --broadcast ADDRESS           Stream game input and snapshots to WebSocket viewers");
            print("  --spectate ADDRESS  Watch a live WebSocket stream with the socket device.");
            print("  --overlap  Compute the next frame while the GPU draws.");
            print("  --aot  Run the compiled guest in a separate worker.");
            print("  --gpu  Use WebGPU in a window or with --headless in GPU builds.");
            print("  --software  Use WebGPU with a software adapter.");
            if !opts.headless { print("  --clipboard  Allow the game to copy and paste text. Recordings include pasted text."); }
            return;
        }
        let consumed = run_option(opts,flag,i);
        if consumed == 0 { write_stderr(str("unknown player option: ",flag,"\n")); }
        if consumed <= 0 { exit(1); }
        i += consumed;
    }
    if !prepare_script(opts) { exit(1); }
    if packets {
        if opts.packets_dir.len == 0 { write_stderr("packets requires DIR\n"); exit(1); }
        if !opts.size_set { opts.width = 1280; opts.height = 720; }
        let timing = BenchOptions {};
        exit(cmd_packets(opts,timing));
    }
    if opts.headless && !opts.size_set { opts.width = 1920; opts.height = 1280; }
    // A standalone offscreen game with no GPU or movie has no device
    // exchanges. Specialize that loop without the desktop mixers or IO.
    // Keeping separate shipping paths also limits goosew's single-caller
    // inlining to fit the pinned AArch64 register allocator at -O1.
    if opts.headless && !opts.gpu && opts.movie_dir.len == 0 {
        var monitor = AudioMonitor {};
        let result = run_game(opts,monitor,null) { kind,events,rgba,catalog,packet,layout,assets,graphics,renderer,store,retained =>
            true
        };
        exit(result);
    }
    exit(cmd_run(opts));
}
