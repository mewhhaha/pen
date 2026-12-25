import live_client;
import engine from "../platform/native";
// Pen rewritten in Goose — CLI entry point compiled via goosew and wtime-aot.
import std;
import cli;
import mods;
import version;
import os;
import protocol;
import text_util;
import guest;
import assets;
import asset_lint;
import ink_saved;
import window_wire;
import desktop;
import binary;
import gltf;
import codegen;
import commands;
import gpu;
import gpu_scene;
import asset_data;
import wasm_dec;
import tools_guest;
import worker_package;
import diverge;
import bench;
import bugreport;
import plugins;
import plugin_process;
import new_project;
import launcher;
import relay;
import remote_client;
import package_server;
import options;
import package;
import web_features;
import publish;
import pipeline;
import checkout;
import scenarios;
import visual;
import http;
import asset_cache;
import patch;
import loudness;
import texture_encode;
import font;
import play_checks;
import lightmap;
import package_manifest;
import web_server;

fn print_version() { print("pen-goose ",PEN_VERSION," (Goose + wtime-aot)"); }

fn print_usage() {
    print_version();
    print("Usage: pen [COMMAND] [OPTIONS]");
    print("");
    print("Commands:");
    print("  web [--project DIR] [--port N] [--gpu]  Serve a live browser checkout");
    print("  dev [--project DIR]           Watch the checkout and reload the running game");
    print("    --no-pipeline               Skip asset recipes during development");
    print("    --headless                  Run without a window, paced at 60 ticks per second");
    print("  live [STEP...]                Steer the game that dev is running: pause, step, press keys,");
    print("                                capture a point, region or film. See pen live --help");
    print("  scene [--project DIR] [--check]  Write src/main.scene as readable text, or check it");
    print("  run [OPTIONS]                 Play a bundle or compile and play a checkout");
    print("  desktop GAME [OPTIONS]        Play with SDL2 input, sound and a resizable window");
    print("    --clipboard                 Allow desktop copy and paste, including recorded input");
    print("  bench [OPTIONS]               Benchmark guest frame time without rendering");
    print("    --runs N --json              Best of N runs with a format 1 JSON result");
    print("    --compare FILE               Compare with one or more previous JSON results");
    print("    --threshold PERCENT          Override the per-metric regression thresholds");
    print("  packets DIR [OPTIONS]         Dump per-frame input/output .f32 packets and hashes");
    print("  report FILE [--out DIR]       Inspect or unpack a .penbug report");
    print("  inspect FILE                  Inspect .wasm, .penrec, GDEVSAVE, or .f32 packet");
    print("  test-guest FILE [FILE...]     Run squid:tests entries inside guest Wasm module(s)");
    print("  test-guest --project DIR [FILES...] [--filter TEXT] [--deadline SECONDS] [--jobs N]");
    print("                                Discover, compile and run tests through the plugin");
    print("    --aot                       Compile guest tests with wtime-aot on Linux");
    print("    --session FILES...          Run isolated game scenarios with a guest driver");
    print("    --out DIR --golden DIR      Select session artifacts and reference pictures");
    print("    --update --software         Write goldens or request a software adapter");
    print("  test-squid                    Alias for test-guest");
    print("  test [SCENARIOS.json]         Run golden-image visual scenario tests (--update)");
    print("  fuzz [--seed N] [--runs N]    Check seeded gameplay or --script-file without rendering");
    print("    --frames N --out DIR        Frames per run and directory for reduced gameplay scripts");
    print("  diverge RECORDING [OPTIONS]   Compare each packet and resulting state");
    print("  new DIR [--name NAME]         Scaffold a minimal Pen project");
    print("    --plugin NAME --entry PATH  Select a Wasm compiler and project-relative entry");
    print("    --squid DIR                 Create the Squid starter and generate its bindings");
    print("  check [--project DIR]         Build the game and dev tools and lint the assets");
    print("    --assets-only               Check assets without running a language plugin");
    print("  gltf FILE [--out DIR]         Import glTF or GLB assets. Defaults to src/assets");
    print("    --vat FPS --vat-shader KEY  Bake clips to a vertex animation texture and material");
    print("  import-scene FILE             Import the scene hierarchy and write a re-import preset");
    print("    --name NAME --shader KEY    Set the asset prefix and material shader for either command");
    print("    --scene FILE --scale N      Set the scene path and scale the root nodes");
    print("  tool NAME [-- ARGS...]       Run a checkout tool declared in pen.json");
    print("  patch OLD NEW --out FILE     Create a package patch from folders or stored versions");
    print("  apply PATCH [DIR]            Verify and publish a package update");
    print("    --store DIR                Version store for build or patch (default .pen/store in a checkout)");
    print("  bake-lightmaps FILE [--out DIR]  Bake HDR lightmaps, dominant directions and sun visibility");
    print("    --size N --samples N --bounces N   Override job settings (defaults 256, 64, 2)");
    print("  texture IMAGE [--out FILE]    Write KTX2 variants. Use --linear for data or --flat to skip mips");
    print("  font FONT [--out FILE.ktx2]   Bake a multi-channel distance field atlas and JSON metrics");
    print("    --em N --width N --range N  Glyph size, atlas width and distance range in pixels (48, 512, 4)");
    print("    --weight N --chars TEXT     Set a variable font weight and choose glyphs (default printable ASCII)");
    print("  loudness FILE...              Measure LUFS and true peak. Normalize with --normalize");
    print("    --lufs N --ceiling N --targets FILE  Set target, peak ceiling and overrides");
    print("  clean                         Clear Pen caches in the platform cache directory");
    print("  assets [--project DIR]       Build or check pipeline.json recipes using a shared cache");
    print("    --cache DIR                 Override PEN_ASSET_CACHE or the assets folder in Pen's cache");
    print("  export --project DIR --out DIR  Export Wasm, source assets and scene for verification");
    print("  build --project DIR [--out DIR]  Ship a folder in .pen/package or a .tar archive");
    print("  serve [--listen ADDRESS:PORT] [--dir DIR] [--token TEXT] [--allow-run]");
    print("  push ADDRESS [--package DIR] [--name NAME] [--token TEXT] [--run FILE]");
    print("  remote ADDRESS [OPERATION [A [B [C [D]]]]] [--text STRING] [--follow]");
    print("  relay [--listen ADDRESS:PORT]   TCP and WebSocket room relay (requires --http)");
    print("  build --desktop --game DIR --out TAR  Include the SDL2 device and play launcher");
    print("  check-workers DIR             Verify a package's isolated kernel worker");
    print("    --network                   Include the socket device for netplay and streams");
    print("    --worker-deadlines          Bound kernel batches to 500 ms in a build");
    print("  build --aot --game DIR --out TAR  Precompile the guest for the selected player");
    print("  build --web [--gpu] [--web-compact] [--zip FILE] --game DIR --out SITE  Export a static browser player");
    print("    --web-features LIST         Select a browser player, e.g. web-2d or render-3d,gamepad");
    print("  build --game DIR --out TAR    Package the native Goose player and built game");
    print("    --steam / --itch            Prepare Steam scripts or an itch.io push for a checkout");
    print("    --label TEXT                Steam description and itch.io version");
    print("    --upload                    Run the selected store tools after the build");
    print("    --cpu PRESET                Compile the shipping guest for a wtime-aot CPU target");
    print("    --no-optimize               Ship the original guest without wasm-opt");
    print("    --runtime EXE               Ship a matching Goose player from another build");
    print("    --target TRIPLE             Select a Linux, Windows or macOS player");
    print("    --bundle-id ID              Set the macOS app identifier (default pen.NAME)");
    print("  compile --project DIR         Build game.wasm through the checkout compiler plugin");
    print("    --watch                     Rebuild on changes to plugin-reported paths");
    print("    --devtools                  Build the optional developer tools entry");
    print("  codegen --project DIR         Generate or check bindings with the checkout's Wasm plugin");
    print("  codegen [OPTIONS]             Generate or --check Goose protocol from protocol/schema.json");
    print("");
    print("Common options:");
    print("  --assets DIR                  Use an alternate bundle asset directory");
    print("  --scene FILE                  Read and edit this scene in place for a bundle");
    print("  --game DIR                    Use an existing bundle or checkout build");
    print("  --project DIR                 Build with the checkout plugin before run, build,");
    print("                                packets, bench, test, fuzz or diverge");
    print("  --mod DIR|FILE.wasm           Load a mod manifest or standalone module (repeatable)");
    print("  --net SPEC                    Play with peers over UDP or a TCP relay");
    print("  --devtools-listen ADDRESS     Answer dev tools requests over TCP");
    print("  --broadcast ADDRESS           Stream game input and snapshots to WebSocket viewers");
    print("  --spectate ADDRESS            Watch a live WebSocket stream (requires --http)");
    print("  --settle                      Prepare the opening picture before play (headless default)");
    print("  --no-settle                   Start play before preparing assets");
    print("  --frame-budget MS             Adapt scene resolution to GPU time (requires --gpu)");
    print("  --gpu                         Render or validate shader modules with WebGPU (Linux run/check)");
    print("  --software                    Request a software WebGPU adapter for play");
    print("  --window                      Play in SDL (default on a desktop terminal)");
    print("  --headless                    Run offscreen (default with redirected input or output)");
    print("  --size WxH                    Viewport dimensions (headless default 1920x1280)");
    print("  --aot                         Force an isolated Linux wtime-aot worker for gameplay");
    print("  --no-wasm-cache               Skip automatic compilation and guest cache reuse");
    print("  --frames N                    Number of frames to run");
    print("  --script STEPS                Inline scripted input steps");
    print("  --script-file FILE            Append input steps from FILE after --script (repeatable)");
    print("  --data DIR                    Directory for preferences, bindings and reports");
    print("  --overlay                     Open the checkout's developer console (also PEN_OVERLAY=1)");
    print("  --overlay-shot FILE.png       Capture the last frame with developer tools");
    print("                                Use overlay=/COMMAND[,ARGS] and overlay-shot=NAME in scripts");
    print("  --shots DIR                   Directory for shot=NAME PNG captures");
    print("  --screenshot FILE.png         Capture the final clean frame (also --shot)");
    print("  --record FILE                 Record MP4, MKV or WebM with ffmpeg");
    print("  --overlap                     Compute the next frame while the GPU draws");
    print("  --mute                        Disable desktop sound and omit the recorded audio track");
    print("  --audio-buffer N              Request a desktop audio buffer in samples");
    print("  --history                     Retain 30 seconds of game time for rewind and reports");
    print("  --trace FILE                  Write tick positions and input and packet hashes");
    print("  --record-input FILE.penrec    Record inputs to a .penrec file");
    print("  --replay FILE.penrec          Replay inputs from a .penrec file");
    print("  --against DIR                 Compare with a reference bundle in diverge");
    print("  --rust FILE                   Export or check Rust host bindings for the built-in protocol");
    print("  --schema FILE                 Schema JSON path for codegen (default protocol/schema.json)");
    print("  --out PATH                    Output file/directory for codegen or gltf");
    print("  --check                       Verify generated output freshness in codegen");
    print("  --fps RATE                    Fixed simulation rate and desktop pacing");
    print("  --only TEXT                   Select visual scenarios by name (repeatable)");
    print("  --golden DIR                  Reference PNGs for visual and session tests");
    print("  --review [--port N]           Serve the visual review and accept selected goldens");
    print("  --last                        Reopen the last review without running the game");
    print("  --update                      Write the selected screenshots as golden PNGs");
    print("  --licenses                    Show third-party notices for the packager");
    print("  --version, -V                 Print version");
    print("  --help, -h                    Print this help");
    print("");
    print("Environment");
    print("  PEN_WTIME_AOT=0               Use the interpreter unless --aot is explicit");
    print("  PEN_WTIME_AOT=1               Offer the worker for bench, packets, diverge and test too");
    print("  PEN_SMOKE_FRAMES=N            Stop after N frames");
    print("  PEN_PRESENT_MODE=MODE         auto-vsync, auto-no-vsync, fifo, fifo-relaxed,");
    print("                                immediate or mailbox");
    print("  PEN_SOFTWARE=1                Select a software GPU adapter");
    print("  PEN_HDR=1                     Request HDR on a compatible display");
    print("  PEN_GRAPHICS_TIER=NAME        Initial preset for players without saved preferences");
    print("                                auto, software, handheld, low, medium or high");
    print("  PEN_AUDIO_BUFFER=N            Audio buffer size in frames");
    print("  PEN_RECORD_PCM=FILE           Write the recording mix as 48 kHz stereo f32");
    print("  PEN_LOCALE=TAG                Select the translation language");
    print("  PEN_TEXT_SCALE=N              Set the text scale from 1 to 2");
    print("  PEN_REDUCED_MOTION=1          Request reduced motion");
    print("  PEN_COLOR_FILTER=NAME[:N]     Set filter and optional strength. Choose protanopia,");
    print("                                deuteranopia, tritanopia or achromatopsia.");
    print("                                Prefix with simulate- to preview the condition.");
    print("  PEN_A11Y_DUMP=FILE            Write the accessible interface when it changes");
    print("  PEN_A11Y_AUDIT=FILE           Write an accessibility audit including pixel checks");
    print("  PEN_A11Y_ATSPI=1              Publish the headless interface over AT-SPI on Linux");
    print("");
    print("Diagnostics");
    print("  PEN_STARTUP=1                 Report startup phases through the first complete frame");
    print("  PEN_FRAME_TIMES=1             Log frame and GPU submission phases");
    print("  PEN_GPU_TIMES=1               Log draw counts and supported GPU timestamps");
    print("  PEN_GPU_BACKTRACE=1           Trace GPU validation errors");
    print("  PEN_PROFILE_FRAMES=N          Report median and p95 frame, submission and GPU pass times after N frames");
    print("  PEN_PROFILE_WARMUP=N          Skip N frames before profiling (default 90)");
    print("  PEN_TRACE_SYSTEMS=FILE        Write a Perfetto trace and per-system summary");
    print("  PEN_TRACE_LIMIT=N             Limit trace events without truncating summary counts");
    print("  SQUID_INLINING=0              Include compiled guest stacks even without a source map");
    print("  PEN_SERVICES_LOG=1            Log guest service requests");
    print("  PEN_CRASH_TEST=N              Trigger a test crash at frame N");
    print("  PEN_REPORTS=off               Disable report delivery");
    print("");
    print("Development and packaging");
    print("  PEN_PLUGINS=DIR               Look for installed language plugins here");
    print("  PEN_SQUID=DIR                 Select the Squid checkout for new projects");
    print("  PEN_WEB_HOST=DIR              Use a prebuilt browser host");
    print("  PEN_WEB_COMPACT_HOST=DIR      Use a prebuilt compact browser host");
    print("  PEN_BUILD=TEXT                Set a build label when compiling Pen");
    print("  SOURCE_DATE_EPOCH=SECONDS     Set package modification times for reproducible builds");
    print("  PEN_PUSH_TOKEN=TEXT           Set the shared token for serve and push");
    print("  PEN_STEAM=1                   Enable Steam for a development run");
    print("  PEN_STEAM_APP_ID=ID           Request a Steam relaunch for this app");
    print("  PEN_STEAM_DEBUG=STEPS         Run Steam diagnostic commands");
    print("  PEN_STEAMCMD=EXE              Use this Steam uploader for build --upload");
    print("  PEN_BUTLER=EXE                Use this itch.io uploader for build --upload");
}

// Run once per command, even for a suite with many visual scenarios.
fn prepare_game(opts: const RunOpts&, view: Presentation? = null) -> bool {
    let built = !opts.checkout || run_plugin(opts.game_dir,"","",false,true);
    if built && view {
        var offer: u8[>..] = [];
        if env("PEN_GUEST_OFFER",offer) && !open_run_source(opts,view) {
            finish_compilation();
            return false;
        }
    }
    if built && !opts.headless { child_request("window",1,1); }
    finish_compilation();
    return built;
}

// Inspect the same bytes playback will use while the launcher can still
// start a worker. Simple reactors do not need any guest worker processes.
fn open_run_source(opts: const RunOpts&, view: Presentation&) -> bool {
    var err: u8[>..] = [];
    let source = view.source;
    let root_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(root_dir,source.wasm,source.assets,source.scene,view.catalog,err,opts,false) {
        write_stderr(str("error: ",err,"\n")); return false;
    }
    var trace: u8[>..] = [];
    if env("PEN_TRACE_SYSTEMS",trace) { return true; }
    if !decode_with_code(source.wasm,view.code,[],[],WasmCode.Skip) {
        write_stderr(str("error: wasm decode failed: ",view.code.err,"\n")); return false;
    }
    if prefer_compiled_guest(opts.checkout,view.code) {
        child_request("guest",1,1);
        if child_reply() != 0 { write_stderr("could not start guest worker\n"); return false; }
        source.compiled = true;
    }
    return true;
}

fn run_selected(opts: RunOpts&) -> i64 {
    var module = WasmModule {};
    var source = GameSource {};
    var catalog = Catalog {};
    var frame = GpuFrame {};
    var scene = GpuScene {};
    var assets = AssetStore {};
    var view = Presentation {source,module,catalog,frame,scene,assets};
    if !prepare_game(opts,view) { return 1; }
    opts.game_build = compiler.game_build;
    opts.tools_build = compiler.tools_build;
    if opts.headless && !opts.size_set { opts.width = 1920; opts.height = 1280; }
    return present_game(opts,view);
}

fn cli_main() -> i64 {
    let argv = args();
    let argc = argv.len;
    if argc <= 1 {
        print_usage();
        return 0;
    }

    var cmd: u8[>..] = [];
    var opts = RunOpts { startup: startup_begin() };
    var timing = BenchOptions {};
    var play_seed: u64 = 1;
    var play_runs: i64 = 10;
    var pos_args: StrSpan[>..] = [];
    var pos_pool: u8[>..] = [];
    // Keep borrowed command-line strings in the shared argument buffer.
    // Each growable owner would consume a separate Wasm data region for
    // the entire lifetime of the CLI, including while a game runs.
    var schema_path: const u8[:] = "";
    var rust_path: const u8[:] = "";
    var out_path: u8[>..] = [];
    var store: u8[>..] = [];
    var name_arg: const u8[:] = "";
    var plugin_arg: const u8[:] = "";
    var squid_arg: const u8[:] = "";
    var entry_arg: const u8[:] = "";
    var web = false;
    var compact = false;
    var feature_list: const u8[:] = "";
    var has_features = false;
    var optimize = true;
    var cpu: const u8[:] = "";
    var stores = StoreBuild {};
    var runtime: const u8[:] = "";
    var target: const u8[:] = "";
    var bundle_id: const u8[:] = "";
    var archive: const u8[:] = "";
    var desktop = false;
    var deadlines = false;
    var network = false;
    var check_flag = false;
    var assets_only = false;
    var update_flag = false;
    var suite = VisualOptions {};
    var force_headless = false;

    var i: i64 = 1;

    // First non-flag token may be a known subcommand.
    var first: const u8[:] = argv[1];
    if first[..] == "--kernel-worker" { return kernel_worker(); }
    if first[..] == "--mod-worker" { return mod_worker(); }
    if str_eq(first, "--help") || str_eq(first, "-h") || str_eq(first, "help") {
        print_usage();
        return 0;
    }
    if first[..] == "--licenses" {
        write_stdout(embed_file("../LICENSE-meshopt-rs"));
        write_stdout("\nwtime\n");
        write_stdout(embed_file("../LICENSE-wtime"));
        write_stdout("\n");
        write_stdout(embed_file("../LICENSE-RayDenoiser"));
        return 0;
    }
    if str_eq(first, "--version") || str_eq(first, "-V") {
        print_version();
        return 0;
    }
    if first[..] == "--web-host" { return web_host(); }
    if first[..] == "--test-module" { return run_interpreted_module(); }
    // dev and web need the same checks before the launcher starts watchers.
    let preflight = first[..] == "--check-arguments";
    if preflight {
        if argc < 3 { return 1; }
        first = argv[2];
        i = 2;
    }
    // These two explain their own steps and files.
    if (first[..] == "live" || first[..] == "scene") && argc > 2 && (argv[2] == "--help" || argv[2] == "-h") {
        if first[..] == "live" { live_usage(); } else { scene_usage(); }
        return 0;
    }
    let status = cli_arguments(argv,i,cmd);
    if status == CLI_INVALID { return 1; }
    if preflight { return 0; }
    if status == CLI_HELP { print_usage(); return 0; }
    if status == CLI_VERSION { print_version(); return 0; }
    if first[..] == "serve" || first[..] == "push" { return transfer_command(first[..] == "serve"); }
    if first[..] == "remote" { return remote_command(); }
    if first[..] == "live" { return live_command(); }
    if first[..] == "scene" { return scene_command(); }
    if first[..] == "relay" { return relay_command(); }
    if first[..] == "check-workers" {
        if argc != 3 { write_stderr("usage: pen check-workers DIR\n"); return 1; }
        var dir: u8[>..] = [];
        arg(2,dir);
        return check_workers(dir);
    }
    if first[..] == "tool" { return tool_command(); }
    if first[..] == "gltf" || first[..] == "import-scene" { return gl_command(first[..] == "import-scene"); }
    if first[..] == "bake-lightmaps" { finish_compilation(); return bake_command(); }
    if first[..] == "texture" { return texture_command(); }
    if first[..] == "font" { return font_command(); }
    if first[..] == "loudness" { return loudness_command(); }
    if first[..] == "clean" {
        if argc != 2 {
            var option: u8[>..] = [];
            arg(2,option);
            if option[..] == "--help" || option[..] == "-h" { print_usage(); return 0; }
            write_stderr("clean takes no arguments\n"); return 1;
        }
        var pipe: u8[>..] = [];
        if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" { write_stderr("use the pen launcher\n"); return 1; }
        let status = clean_platform_caches();
        finish_compilation();
        return status;
    }
    if first[..] == "assets" { return assets_command(); }
    if cmd.len != 0 {
        i = 2;
    } else {
        cmd.append("run");
        opts.packaged = true;
    }

    while i < argc {
        let cur = argv[i];
        if (cmd[..] == "run" && (cur[..] == "--gpu" || cur[..] == "--software")) ||
           (cmd[..] == "check" && cur[..] == "--gpu") {
            var marker: u8[>..] = [];
            if !env("PEN_GPU_PIPE",marker) || marker[..] != "1" {
                write_stderr("--gpu requires the pen launcher and a GPU device build\n");
                return 1;
            }
            opts.gpu = true;
            i += 1;
            continue;
        }
        if cmd[..] == "run" && cur[..] == "--window" {
            opts.headless = false;
            i += 1;
            continue;
        }
        if cmd[..] == "run" && cur[..] == "--overlap" { opts.overlap = true; i += 1; continue; }
        if cmd[..] == "run" && cur[..] == "--clipboard" { opts.clipboard = true; i += 1; continue; }
        if str_eq(cur, "--headless") {
            force_headless = true;
            i += 1;
            continue;
        }
        if str_eq(cur, "--verbose") || str_eq(cur, "-v") {
            opts.verbose = true;
            i += 1;
            continue;
        }
        if (cmd[..] == "patch" || cmd[..] == "build") && cur[..] == "--store" {
            if i+1 >= argc { write_stderr("missing --store DIR\n"); return 1; }
            store.clear();
            arg(i+1,store);
            i += 2;
            continue;
        }
        if cmd[..] == "build" {
            if cur[..] == "--steam" { stores.steam = true; i += 1; continue; }
            if cur[..] == "--itch" { stores.itch = true; i += 1; continue; }
            if cur[..] == "--upload" { stores.upload = true; i += 1; continue; }
            if cur[..] == "--label" {
                if stores.labelled || i+1 >= argc { write_stderr("build: expected one --label TEXT\n"); return 1; }
                stores.labelled = true;
                arg(i+1,stores.label);
                i += 2;
                continue;
            }
        }
        if cmd[..] == "build" && cur[..] == "--no-optimize" { optimize = false; i += 1; continue; }
        if cmd[..] == "build" && (cur[..] == "--runtime" || cur[..] == "--target" ||
                                cur[..] == "--bundle-id" || cur[..] == "--cpu") {
            if i+1 >= argc { write_stderr(str("missing value for ",cur,"\n")); return 1; }
            let value = argv[i+1];
            if value.len == 0 { write_stderr(str("empty value for ",cur,"\n")); return 1; }
            if cur[..] == "--runtime" { runtime = value; }
            else if cur[..] == "--target" { target = value; }
            else if cur[..] == "--bundle-id" { bundle_id = value; }
            else {
                if cpu.len > 0 { write_stderr("build: expected one --cpu PRESET\n"); return 1; }
                for b in value {
                    if !ascii::is_alnum(b) && b != '-' { write_stderr("build: invalid --cpu PRESET\n"); return 1; }
                }
                opts.aot = true;
                cpu = value;
            }
            i += 2;
            continue;
        }
        if cmd[..] == "build" && cur[..] == "--network" { network = true; i += 1; continue; }
        if cmd[..] == "build" && cur[..] == "--worker-deadlines" { deadlines = true; i += 1; continue; }
        if cmd[..] == "build" && cur[..] == "--gpu" { opts.gpu = true; i += 1; continue; }
        if cmd[..] == "build" && cur[..] == "--desktop" { desktop = true; i += 1; continue; }
        if cmd[..] == "build" && cur[..] == "--zip" {
            if i+1 >= argc || archive.len > 0 { write_stderr("expected one --zip FILE\n"); return 1; }
            archive = argv[i+1];
            if archive.len == 0 { write_stderr("missing --zip FILE\n"); return 1; }
            i += 2;
            continue;
        }
        if cmd[..] == "build" && cur[..] == "--web-features" {
            if i+1 >= argc || has_features { write_stderr("expected one --web-features LIST\n"); return 1; }
            feature_list = argv[i+1];
            has_features = true;
            i += 2;
            continue;
        }
        if cmd[..] == "build" && cur[..] == "--web-compact" { compact = true; i += 1; continue; }
        if cmd[..] == "build" && cur[..] == "--web" { web = true; i += 1; continue; }
        if cmd[..] == "compile" && cur[..] == "--devtools" { compiler.tools_only = true; i += 1; continue; }
        if cmd[..] == "compile" && cur[..] == "--watch" { compiler.watch = true; i += 1; continue; }
        if cmd[..] == "check" && cur[..] == "--assets-only" { assets_only = true; i += 1; continue; }
        if str_eq(cur, "--check") {
            check_flag = true;
            i += 1;
            continue;
        }
        if str_eq(cur, "--update") {
            update_flag = true;
            i += 1;
            continue;
        }
        // Options taking a value
        if str_eq(cur, "--game") || str_eq(cur, "--project") {
            if i + 1 >= argc { write_stderr("error: missing value for --game/--project\n"); return 1; }
            if opts.game_dir.len > 0 { write_stderr("error: select one --game or --project\n"); return 1; }
            opts.checkout = cur[..] == "--project";
            arg(i + 1, opts.game_dir);
            if opts.game_dir.len == 0 { write_stderr("error: empty game directory\n"); return 1; }
            i += 2;
            continue;
        }
        if cmd[..] == "test-guest" || cmd[..] == "test-squid" {
            if cur[..] == "--aot" { tests_request.aot = true; i += 1; continue; }
            if cur[..] == "--session" { tests_request.session = true; i += 1; continue; }
            if cur[..] == "--software" { tests_request.software = true; i += 1; continue; }
            if cur[..] == "--golden" {
                if i+1 >= argc { write_stderr("missing --golden directory\n"); return 1; }
                tests_request.golden.clear();
                arg(i+1,tests_request.golden);
                i += 2;
                continue;
            }
        }
        if cmd[..] == "run" && cur[..] == "--no-wasm-cache" {
            opts.no_wasm_cache = true;
            i += 1;
            continue;
        }
        if cur[..] == "--aot" && (cmd[..] == "run" || cmd[..] == "bench" || cmd[..] == "packets" ||
                                  cmd[..] == "test" || cmd[..] == "diverge" || cmd[..] == "fuzz" || cmd[..] == "build") {
            opts.aot = true;
            i += 1;
            continue;
        }
        if cmd[..] == "test" {
            let used = visual_option(suite,cur,i);
            if used < 0 { return 1; }
            if used > 0 { i += used; continue; }
        }
        if cmd[..] == "fuzz" && (cur[..] == "--seed" || cur[..] == "--runs") {
            let value = argv[i+1];
            let n,ok = parse_uint(value);
            if !ok || (cur[..] == "--runs" && n > 0x7fffffffffffffff) {
                write_stderr(str("error: invalid ",cur,"\n")); return 1;
            }
            if cur[..] == "--seed" { play_seed = n; } else { play_runs = n as i64; }
            i += 2; continue;
        }
        if cmd[..] == "bench" {
            let used = bench_option(timing,cur,i);
            if used < 0 { return 1; }
            if used > 0 { i += used; continue; }
        }
        let consumed = run_option(opts,cur,i);
        if consumed < 0 { return 1; }
        if consumed > 0 { i += consumed; continue; }
        if (cmd[..] == "test-guest" || cmd[..] == "test-squid") &&
           (cur[..] == "--filter" || cur[..] == "--deadline" || cur[..] == "--jobs") {
            if i+1 >= argc { write_stderr("error: missing test option value\n"); return 1; }
            let value = argv[i+1];
            if cur[..] == "--filter" { tests_request.filter.clear(); tests_request.filter.append(value); }
            else if cur[..] == "--jobs" {
                let jobs, ok = parse_int(value);
                if !ok || jobs < 1 { write_stderr("--jobs needs a positive number of workers\n"); return 1; }
                tests_request.jobs = jobs;
            } else {
                let seconds, ok = parse_int(value);
                if !ok || seconds < 1 || seconds > 86400 { write_stderr("invalid test deadline\n"); return 1; }
                tests_request.timeout = seconds;
            }
            i += 2;
            continue;
        }
        if cmd[..] == "diverge" && cur[..] == "--against" {
            if i + 1 >= argc { write_stderr("error: missing value for --against\n"); return 1; }
            opts.against.clear();
            arg(i + 1, opts.against);
            i += 2;
            continue;
        }
        if cmd[..] == "codegen" && cur[..] == "--rust" {
            rust_path = argv[i+1];
            if rust_path.len == 0 { write_stderr("error: --rust needs a file\n"); return 1; }
            i += 2;
            continue;
        }
        if str_eq(cur, "--schema") {
            if i + 1 >= argc { write_stderr("error: missing value for --schema\n"); return 1; }
            schema_path = argv[i+1];
            i += 2;
            continue;
        }
        if str_eq(cur, "--out") || str_eq(cur, "-o") {
            if i + 1 >= argc { write_stderr("error: missing value for --out\n"); return 1; }
            out_path.clear();
            arg(i + 1, out_path);
            i += 2;
            continue;
        }
        if cmd[..] == "new" && cur[..] == "--squid" {
            if i+1 >= argc { write_stderr("error: --squid needs a checkout directory\n"); return 1; }
            squid_arg = argv[i+1];
            if squid_arg.len == 0 { write_stderr("error: --squid needs a checkout directory\n"); return 1; }
            i += 2;
            continue;
        }
        if cmd[..] == "new" && (cur[..] == "--plugin" || cur[..] == "--entry") {
            if i+1 >= argc { write_stderr("error: missing plugin or entry value\n"); return 1; }
            if cur[..] == "--plugin" { plugin_arg = argv[i+1]; }
            else { entry_arg = argv[i+1]; }
            i += 2;
            continue;
        }
        if str_eq(cur, "--name") {
            if i + 1 >= argc { write_stderr("error: missing value for --name\n"); return 1; }
            name_arg = argv[i+1];
            i += 2;
            continue;
        }
        if cur.len > 1 && cur[0] == '-' {
            write_stderr("error: unknown option ");
            write_stderr(cur);
            write_stderr("\n");
            return 1;
        }
        // Positional argument
        let st = pos_pool.len;
        pos_pool.append(cur);
        pos_args.push(StrSpan { start: st, len: cur.len });
        i += 1;
    }

    if cmd[..] == "patch" {
        if pos_args.len != 2 || out_path.len == 0 { write_stderr("patch needs OLD NEW --out FILE\n"); return 1; }
        if store.len == 0 {
            var root: u8[>..] = [];
            if find_checkout("",root) { path_join(root,".pen/store",store); }
        }
        let first = entry_text(pos_pool,pos_args[0]);
        let second = entry_text(pos_pool,pos_args[1]);
        return if make_patch(first,second,store,out_path) { 0 } else { 1 };
    }
    if cmd[..] == "apply" {
        if pos_args.len < 1 || pos_args.len > 2 { write_stderr("apply needs PATCH [DIR]\n"); return 1; }
        var dir: u8[>..] = [];
        if pos_args.len == 2 { dir.append(entry_text(pos_pool,pos_args[1])); }
        else {
            var exe: u8[>..] = [];
            arg(0,exe);
            dir.append(path_dir(exe));
        }
        var marker: u8[>..] = [];
        if !env("PEN_LAUNCH_PIPE",marker) || marker[..] != "1" { write_stderr("use the pen launcher\n"); return 1; }
        let applied = apply_patch(entry_text(pos_pool,pos_args[0]),dir);
        finish_compilation();
        return if applied { 0 } else { 1 };
    }

    // A named game or positional bundle is already built. An implicit
    // checkout uses the nearest manifest, including in a subdirectory.
    if !prepare_script(opts) { return 1; }
    let project_tests = cmd[..] == "test-guest" || cmd[..] == "test-squid";
    let resolve = opts.checkout || (opts.game_dir.len == 0 && (
        cmd[..] == "build" || cmd[..] == "export" || cmd[..] == "compile" ||
        cmd[..] == "packets" || cmd[..] == "test" || cmd[..] == "diverge" ||
        (cmd[..] == "codegen" && schema_path.len == 0 && out_path.len == 0) ||
        ((cmd[..] == "run" || cmd[..] == "bench" || cmd[..] == "fuzz" || cmd[..] == "check") && pos_args.len == 0) ||
        (project_tests && (tests_request.session || pos_args.len == 0 || !ends_with(pos_pool,".wasm")))));
    if resolve {
        var root: u8[>..] = [];
        if find_checkout(opts.game_dir,root) {
            opts.game_dir.clear();
            opts.game_dir.append(root);
            opts.checkout = true;
        } else if opts.checkout || cmd[..] == "compile" || cmd[..] == "export" || cmd[..] == "build" {
            write_stderr("error: cannot find pen.json, pass --project DIR or --game DIR\n");
            return 1;
        }
    }

    if opts.asset_path.len > 0 || opts.scene_file.len > 0 {
        if opts.checkout || opts.dev_dir.len > 0 ||
           (cmd[..] != "run" && cmd[..] != "test" && cmd[..] != "bench" &&
            cmd[..] != "packets" && cmd[..] != "diverge" && cmd[..] != "fuzz") {
            write_stderr("--assets and --scene are for playback of a prebuilt bundle\n"); return 1;
        }
    }
    if str_eq(cmd, "run") {
        if opts.game_dir.len == 0 && pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.game_dir.append(pos_pool[p0.start..p0.start + p0.len]);
        }
        if !opts.headless {
            if force_headless { write_stderr("choose either --window or --headless\n"); return 1; }
            var marker: u8[>..] = [];
            if !env("PEN_WINDOW_PIPE",marker) || marker[..] != "1" {
                write_stderr("--window needs the pen launcher and a --desktop build\n"); return 1;
            }
        } else if opts.clipboard {
            write_stderr("--clipboard requires windowed play\n"); return 1;
        }
        compiler.check_devtools = !opts.headless || opts.overlay || opts.overlay_file.len > 0 ||
            opts.file_steps.len > 0 || tool_script(opts.script_text) || tool_environment();
        return run_selected(opts);
    }
    if cmd[..] == "fuzz" {
        if pos_args.len > 0 {
            if pos_args.len > 1 || opts.game_dir.len > 0 { write_stderr("error: select one game\n"); return 1; }
            opts.game_dir.append(pos_pool);
        }
        if !prepare_game(opts) { return 1; }
        return cmd_play_checks(opts,out_path,play_seed,play_runs);
    }
    if str_eq(cmd, "bench") {
        if !opts.size_set { opts.width = 1280; opts.height = 720; }
        if timing.has_threshold && timing.bases.len == 0 {
            write_stderr("error: --threshold is for --compare\n"); return 1;
        }
        if pos_args.len > 0 {
            if pos_args.len > 1 || opts.game_dir.len > 0 { write_stderr("error: select one game\n"); return 1; }
            opts.game_dir.append(pos_pool);
        }
        if opts.frames < 0 { opts.frames = 600; }
        if opts.frames <= BENCH_WARMUP {
            write_stderr(str("error: a bench needs more frames than its ",BENCH_WARMUP," warm-up frames (--frames)\n"));
            return 1;
        }
        if !prepare_game(opts) { return 1; }
        return cmd_packets(opts,timing);
    }
    if str_eq(cmd, "packets") {
        if !opts.size_set { opts.width = 1280; opts.height = 720; }
        if pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.packets_dir.append(pos_pool[p0.start..p0.start + p0.len]);
        } else if out_path.len > 0 {
            opts.packets_dir.append(out_path);
        }
        if opts.packets_dir.len == 0 { write_stderr("error: packets requires DIR\n"); return 1; }
        if !prepare_game(opts) { return 1; }
        return cmd_packets(opts,timing);
    }
    if str_eq(cmd, "report") {
        if pos_args.len != 1 { write_stderr("error: report requires FILE\n"); return 1; }
        let sp = pos_args[0];
        return cmd_report(pos_pool[sp.start..sp.start+sp.len], out_path);
    }
    if str_eq(cmd, "inspect") {
        if pos_args.len == 0 { write_stderr("error: inspect requires FILE\n"); return 1; }
        let p0 = pos_args[0];
        return cmd_inspect(pos_pool[p0.start..p0.start + p0.len]);
    }
    if project_tests {
        if !tests_request.session && (update_flag || tests_request.software || out_path.len > 0 || tests_request.golden.len > 0) {
            write_stderr("--out, --golden, --update and --software need --session\n");
            return 1;
        }
        if opts.game_dir.len > 0 {
            tests_request.enabled = true;
            tests_request.names.append(pos_pool);
            for span in pos_args { tests_request.paths.push(span); }
            if !prepare_test_suite() { return 1; }
            if tests_request.session { return session_tests(opts.game_dir,out_path,update_flag); }
            return if run_plugin(opts.game_dir,"","",false,true) { 0 } else { 1 };
        }
        if tests_request.session { write_stderr("--session needs a checkout\n"); return 1; }
        if !prepare_test_suite() { return 1; }
        finish_compilation();
        if pos_args.len == 0 { write_stderr("error: test-guest requires FILE.wasm\n"); return 1; }
        plan_test_modules(pos_args.len);
        var total_pass: i64 = 0;
        var total_fail: i64 = 0;
        for sp in pos_args {
            let fpath = pos_pool[sp.start..sp.start + sp.len];
            var wbytes: u8[>..] = [];
            if !read_file(fpath, wbytes) {
                write_stderr("error: cannot read "); write_stderr(fpath); write_stderr("\n");
                return 1;
            }
            let p, f, ok = run_module_tests(wbytes,"test_",tests_request.filter,false,tests_request.timeout);
            if !ok { return 1; }
            total_pass += p;
            total_fail += f;
        }
        if test_plan_dir.len == 0 { print("guest tests: ", total_pass, " passed, ", total_fail, " failed"); }
        return if total_fail == 0 { 0 } else { 1 };
    }
    if str_eq(cmd, "test") {
        var spath: u8[>..] = [];
        if pos_args.len > 0 {
            let p0 = pos_args[0];
            spath.append(pos_pool[p0.start..p0.start + p0.len]);
        } else {
            let base = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
            path_join(base, "tests/visual/scenarios.json", spath);
        }
        if (suite.last || suite.port != FREE_PORT) && !suite.review {
            write_stderr("--last and --port require --review\n"); return 1;
        }
        if suite.last { finish_compilation(); }
        else if !prepare_game(opts) { return 1; }
        return cmd_test_visual(suite,opts,spath,out_path,update_flag);
    }
    if str_eq(cmd, "diverge") {
        if opts.replay_file.len == 0 && pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.replay_file.append(pos_pool[p0.start..p0.start + p0.len]);
        }
        if opts.replay_file.len == 0 { write_stderr("error: diverge requires RECORDING path\n"); return 1; }
        if !prepare_game(opts) { return 1; }
        return cmd_diverge(opts);
    }
    if str_eq(cmd, "new") {
        if pos_args.len == 0 { write_stderr("error: new requires DIR\n"); return 1; }
        let p0 = pos_args[0];
        let target = pos_pool[p0.start..p0.start+p0.len];
        if squid_arg.len > 0 || (plugin_arg[..] == "squid" && entry_arg.len == 0) {
            if (plugin_arg.len > 0 && plugin_arg[..] != "squid") || entry_arg.len > 0 {
                write_stderr("error: --squid cannot select a different plugin or entry\n");
                return 1;
            }
            return squid_starter(target,squid_arg,name_arg);
        }
        return cmd_new(target,name_arg,plugin_arg,entry_arg);
    }
    if str_eq(cmd, "check") {
        let dir = if opts.game_dir.len > 0 { opts.game_dir[..] }
                  else if pos_args.len > 0 { pos_pool[pos_args[0].start..pos_args[0].start + pos_args[0].len] }
                  else { "." };
        if opts.checkout && !assets_only {
            if checkout_compiler(dir) {
                compiler.check_devtools = true;
                if !run_plugin(dir,"","",false,true) { return 1; }
            }
            var adapter = StateAdapter {};
            if !read_adapter(adapter,str(dir,"/src/assets"),true) { return 1; }
        }
        finish_compilation();
        var marker: u8[>..] = [];
        let device = env("PEN_GPU_PIPE",marker) && marker[..] == "1";
        let w, e = lint_project(dir,opts.gpu,device);
        if device {
            send_word(0);
            var ack: u8[>..] = [];
            if !read_exact(ack,4) || binary::u32le(ack,0) != 0 { return 1; }
        }
        print("check ", dir, ": ", e, " error(s), ", w, " warning(s)");
        return if e == 0 { 0 } else { 1 };
    }
    if cmd[..] == "build" || cmd[..] == "export" {
        let loose = cmd[..] == "export";
        if out_path.len == 0 {
            if loose { write_stderr("error: export requires --out DIR\n"); return 1; }
            let root = if file_exists(opts.game_dir) { path_dir(opts.game_dir) } else { opts.game_dir[..] };
            path_join(root,if web { ".pen/web-export" } else { ".pen/package" },out_path);
        }
        if opts.gpu && !desktop && !web { write_stderr("error: --gpu packaging requires --desktop or --web\n"); return 1; }
        if loose && (desktop || web) { write_stderr("error: export writes a loose game bundle, use build for a player\n"); return 1; }
        if (web || loose) && opts.aot { write_stderr("error: --aot requires a native build\n"); return 1; }
        if archive.len > 0 && !web { write_stderr("--zip goes with --web\n"); return 1; }
        if compact && !web { write_stderr("--web-compact goes with --web\n"); return 1; }
        if has_features && !web { write_stderr("--web-features goes with --web\n"); return 1; }
        var plan = WebPlan { compact:compact, gpu:opts.gpu };
        if web && !web_plan(plan,opts.game_dir,opts.checkout,has_features,feature_list) { return 1; }
        if web && bundle_id.len > 0 { write_stderr("--bundle-id requires a macOS build\n"); return 1; }
        if web && (runtime.len > 0 || target.len > 0) {
            write_stderr("--runtime and --target require a native build\n"); return 1;
        }
        if (web || loose) && network { write_stderr("--network requires a native build\n"); return 1; }
        if web && desktop { write_stderr("error: select one packaging target\n"); return 1; }
        if !store_plan(stores,opts.game_dir,out_path,opts.checkout,web) { return 1; }
        compiler.check_devtools = web && opts.checkout;
        let compiled = !opts.checkout || run_plugin(opts.game_dir,"","",false,true);
        if compiled && web {
            plan.tools = if opts.checkout { compiler.tools_build.elapsed_ns >= 0 }
                         else { file_exists(str(opts.game_dir,"/devtools.wasm")) };
            if compact && plan.tools {
                write_stderr("--web-compact cannot include a dev tools program\n");
                return 1;
            }
        }
        var package_out = Package {
            web: web, browser: plan, loose: loose, desktop: desktop, gpu: plan.gpu, aot: opts.aot,
            deadlines: deadlines, network: network, optimize: optimize && !loose,
        };
        package_out.runtime.append(runtime);
        package_out.target.append(target);
        package_out.bundle_id.append(bundle_id);
        package_out.cpu.append(cpu);
        let built = compiled && package_game(package_out,opts.game_dir,out_path,archive,opts.checkout,store);
        let published = built && publish_stores(stores,out_path);
        finish_compilation();
        if !published { return 1; }
        print(if loose { "exported " } else { "built " },out_path);
        return 0;
    }
    if str_eq(cmd, "compile") {
        if opts.game_dir.len == 0 { write_stderr("error: compile requires --project DIR\n"); return 1; }
        return if run_plugin(opts.game_dir,"",out_path,false,true) { 0 } else { 1 };
    }
    if str_eq(cmd, "codegen") {
        if rust_path.len > 0 && (schema_path.len > 0 || out_path.len > 0) {
            write_stderr("error: --rust exports the built-in protocol, omit --schema and --out\n");
            return 1;
        }
        if opts.game_dir.len == 0 { finish_compilation(); }
        if opts.game_dir.len > 0 {
            if out_path.len > 0 { write_stderr("error: plugin codegen writes relative to --project\n"); return 1; }
            if !run_plugin(opts.game_dir,schema_path,"",check_flag,false) { return 1; }
        } else if rust_path.len == 0 {
            let sp = if schema_path.len > 0 { schema_path[..] } else { "protocol/schema.json" };
            return run_codegen(sp,out_path,check_flag);
        }
        if rust_path.len > 0 && !rust_protocol(rust_path,check_flag) { return 1; }
        return 0;
    }

    write_stderr("error: unknown command\n");
    return 1;
}

fn main() {
    exit(cli_main());
}
