// Pen rewritten in Goose — CLI entry point compiled via goosew and wtime-aot.
import std;
import os;
import protocol;
import text_util;
import guest;
import assets;
import gltf;
import codegen;
import commands;
import bugreport;
import plugins;

const PEN_GOOSE_VERSION: const u8[:] = "pen-goose 0.1.8 (Goose + wtime-aot)";

fn print_usage() {
    print(PEN_GOOSE_VERSION);
    print("Usage: pen [COMMAND] [OPTIONS]");
    print("");
    print("Commands:");
    print("  run [OPTIONS]                 Run a game bundle or checkout headlessly");
    print("  bench [OPTIONS]               Benchmark guest frame time without rendering");
    print("  packets DIR [OPTIONS]         Dump per-frame input/output .f32 packets and hashes");
    print("  report FILE [--out DIR]       Inspect or unpack a .penbug report");
    print("  inspect FILE                  Inspect .wasm, .penrec, GDEVSAVE, or .f32 packet");
    print("  test-guest FILE [FILE...]     Run squid:tests entries inside guest Wasm module(s)");
    print("  test-squid FILE [FILE...]     Alias for test-guest");
    print("  test [SCENARIOS.json]         Run golden-image visual scenario tests (--update)");
    print("  diverge RECORDING [OPTIONS]   Replay recording and check/bisect determinism");
    print("  new DIR [--name NAME]         Scaffold a minimal Pen project");
    print("  check [--project DIR]         Lint pen.json, catalog.json, meshes, materials, shaders");
    print("  gltf FILE [--out DIR]         Import a .gltf or .glb file into Pen mesh/material JSON");
    print("  compile --project DIR         Build game.wasm through the checkout compiler plugin");
    print("  codegen --project DIR         Generate or check bindings with the checkout's Wasm plugin");
    print("  codegen [OPTIONS]             Generate or --check Goose protocol from protocol/schema.json");
    print("");
    print("Common options:");
    print("  --game DIR | --project DIR    Game bundle (game.wasm + assets/) or checkout directory");
    print("  --mod FILE.wasm               Load a Pen Wasm mod (frame + pen:allocate + memory)");
    print("  --headless                    Headless execution (always headless in pen-goose)");
    print("  --size WxH                    Viewport dimensions (default 960x640)");
    print("  --frames N                    Number of frames to run");
    print("  --script STEPS                Inline scripted input steps");
    print("  --script-file FILE            Read scripted input steps from file");
    print("  --data DIR                    Directory for preferences, bindings and reports");
    print("  --shots DIR                   Directory for shot=NAME PNG captures");
    print("  --shot FILE.png               Capture final frame PNG to FILE.png");
    print("  --record-input FILE.penrec    Record inputs to a .penrec file");
    print("  --replay FILE.penrec          Replay inputs from a .penrec file");
    print("  --other FILE.wasm             Compare against another guest Wasm in diverge");
    print("  --schema FILE                 Schema JSON path for codegen (default protocol/schema.json)");
    print("  --out PATH                    Output file/directory for codegen or gltf");
    print("  --check                       Verify generated output freshness in codegen");
    print("  --update                      Update golden PNGs in visual test");
    print("  --version, -V                 Print version");
    print("  --help, -h                    Print this help");
}

fn parse_size_arg(s: const u8[:]) -> i64, i64, bool {
    var sep: i64 = -1;
    for i in s.len {
        if s[i] == 'x' || s[i] == 'X' { sep = i; break; }
    }
    if sep <= 0 || sep + 1 >= s.len { return 0, 0, false; }
    let w, okw = parse_int(s[0..sep]);
    let h, okh = parse_int(s[sep + 1..s.len]);
    if !okw || !okh || w < 1 || h < 1 || w > 8192 || h > 8192 { return 0, 0, false; }
    return w, h, true;
}

fn cli_main() -> i64 {
    let argc = arg_count();
    if argc <= 1 {
        print_usage();
        return 0;
    }

    var cmd: u8[>..] = [];
    var opts = RunOpts {};
    var pos_args: StrSpan[>..] = [];
    var pos_pool: u8[>..] = [];
    var schema_path: u8[>..] = [];
    var out_path: u8[>..] = [];
    var name_arg: u8[>..] = [];
    var check_flag = false;
    var update_flag = false;
    var size_set = false;

    var cur: u8[>..] = [];
    var next_arg: u8[>..] = [];
    var i: i64 = 1;

    // First non-flag token may be a known subcommand.
    arg(1, cur);
    if str_eq(cur, "--help") || str_eq(cur, "-h") || str_eq(cur, "help") {
        print_usage();
        return 0;
    }
    if str_eq(cur, "--version") || str_eq(cur, "-V") {
        print(PEN_GOOSE_VERSION);
        return 0;
    }
    if str_eq(cur, "compile") || str_eq(cur, "run") || str_eq(cur, "bench") || str_eq(cur, "packets") ||
       str_eq(cur, "report") || str_eq(cur, "inspect") || str_eq(cur, "test-guest") || str_eq(cur, "test-squid") ||
       str_eq(cur, "test") || str_eq(cur, "diverge") || str_eq(cur, "new") ||
       str_eq(cur, "check") || str_eq(cur, "gltf") || str_eq(cur, "codegen") {
        cmd.append(cur);
        i = 2;
    } else {
        cmd.append("run");
    }

    while i < argc {
        cur.clear();
        arg(i, cur);
        if str_eq(cur, "--help") || str_eq(cur, "-h") {
            print_usage();
            return 0;
        }
        if str_eq(cur, "--version") || str_eq(cur, "-V") {
            print(PEN_GOOSE_VERSION);
            return 0;
        }
        if str_eq(cur, "--headless") {
            opts.headless = true;
            i += 1;
            continue;
        }
        if str_eq(cur, "--verbose") || str_eq(cur, "-v") {
            opts.verbose = true;
            i += 1;
            continue;
        }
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
            if i + 1 >= argc { write_stderr("error: missing value for --game/--project\n"); return 2; }
            opts.game_dir.clear();
            arg(i + 1, opts.game_dir);
            i += 2;
            continue;
        }
        if str_eq(cur, "--data") {
            if i + 1 >= argc { write_stderr("error: missing value for --data\n"); return 2; }
            opts.data_dir.clear();
            arg(i + 1, opts.data_dir);
            i += 2;
            continue;
        }
        if str_eq(cur, "--mod") {
            if i + 1 >= argc { write_stderr("error: missing value for --mod\n"); return 2; }
            opts.mod_path.clear();
            arg(i + 1, opts.mod_path);
            i += 2;
            continue;
        }
        if str_eq(cur, "--size") {
            if i + 1 >= argc { write_stderr("error: missing value for --size\n"); return 2; }
            next_arg.clear();
            arg(i + 1, next_arg);
            let w, h, ok = parse_size_arg(next_arg);
            if !ok { write_stderr("error: invalid --size WxH\n"); return 2; }
            opts.width = w;
            opts.height = h;
            size_set = true;
            i += 2;
            continue;
        }
        if str_eq(cur, "--frames") {
            if i + 1 >= argc { write_stderr("error: missing value for --frames\n"); return 2; }
            next_arg.clear();
            arg(i + 1, next_arg);
            let n, ok = parse_int(next_arg);
            if !ok || n < 0 { write_stderr("error: invalid --frames N\n"); return 2; }
            opts.frames = n;
            i += 2;
            continue;
        }
        if str_eq(cur, "--script") {
            if i + 1 >= argc { write_stderr("error: missing value for --script\n"); return 2; }
            if opts.script_text.len > 0 { opts.script_text.push(' '); }
            arg(i + 1, opts.script_text);
            i += 2;
            continue;
        }
        if str_eq(cur, "--script-file") {
            if i + 1 >= argc { write_stderr("error: missing value for --script-file\n"); return 2; }
            opts.script_file.clear();
            arg(i + 1, opts.script_file);
            i += 2;
            continue;
        }
        if str_eq(cur, "--shots") {
            if i + 1 >= argc { write_stderr("error: missing value for --shots\n"); return 2; }
            opts.shots_dir.clear();
            arg(i + 1, opts.shots_dir);
            i += 2;
            continue;
        }
        if str_eq(cur, "--shot") {
            if i + 1 >= argc { write_stderr("error: missing value for --shot\n"); return 2; }
            opts.shot_file.clear();
            arg(i + 1, opts.shot_file);
            i += 2;
            continue;
        }
        if str_eq(cur, "--record-input") {
            if i + 1 >= argc { write_stderr("error: missing value for --record-input\n"); return 2; }
            opts.record_file.clear();
            arg(i + 1, opts.record_file);
            i += 2;
            continue;
        }
        if str_eq(cur, "--replay") {
            if i + 1 >= argc { write_stderr("error: missing value for --replay\n"); return 2; }
            opts.replay_file.clear();
            arg(i + 1, opts.replay_file);
            i += 2;
            continue;
        }
        if str_eq(cur, "--other") {
            if i + 1 >= argc { write_stderr("error: missing value for --other\n"); return 2; }
            opts.other_wasm.clear();
            arg(i + 1, opts.other_wasm);
            i += 2;
            continue;
        }
        if str_eq(cur, "--schema") {
            if i + 1 >= argc { write_stderr("error: missing value for --schema\n"); return 2; }
            schema_path.clear();
            arg(i + 1, schema_path);
            i += 2;
            continue;
        }
        if str_eq(cur, "--out") || str_eq(cur, "-o") {
            if i + 1 >= argc { write_stderr("error: missing value for --out\n"); return 2; }
            out_path.clear();
            arg(i + 1, out_path);
            i += 2;
            continue;
        }
        if str_eq(cur, "--name") {
            if i + 1 >= argc { write_stderr("error: missing value for --name\n"); return 2; }
            name_arg.clear();
            arg(i + 1, name_arg);
            i += 2;
            continue;
        }
        if cur.len > 1 && cur[0] == '-' {
            write_stderr("error: unknown option ");
            write_stderr(cur);
            write_stderr("\n");
            return 2;
        }
        // Positional argument
        let st = pos_pool.len;
        pos_pool.append(cur);
        pos_args.push(StrSpan { start: st, len: cur.len });
        i += 1;
    }

    if str_eq(cmd, "run") {
        if opts.game_dir.len == 0 && pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.game_dir.append(pos_pool[p0.start..p0.start + p0.len]);
        }
        return cmd_run(opts);
    }
    if str_eq(cmd, "bench") {
        if !size_set { opts.width = 1280; opts.height = 720; }
        return cmd_bench(opts);
    }
    if str_eq(cmd, "packets") {
        if !size_set { opts.width = 1280; opts.height = 720; }
        if pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.packets_dir.append(pos_pool[p0.start..p0.start + p0.len]);
        } else if out_path.len > 0 {
            opts.packets_dir.append(out_path);
        }
        return cmd_packets(opts);
    }
    if str_eq(cmd, "report") {
        if pos_args.len != 1 { write_stderr("error: report requires FILE\n"); return 2; }
        let sp = pos_args[0];
        return cmd_report(pos_pool[sp.start..sp.start+sp.len], out_path);
    }
    if str_eq(cmd, "inspect") {
        if pos_args.len == 0 { write_stderr("error: inspect requires FILE\n"); return 2; }
        let p0 = pos_args[0];
        return cmd_inspect(pos_pool[p0.start..p0.start + p0.len]);
    }
    if str_eq(cmd, "test-guest") || str_eq(cmd, "test-squid") {
        if pos_args.len == 0 { write_stderr("error: test-guest requires FILE.wasm\n"); return 2; }
        var total_pass: i64 = 0;
        var total_fail: i64 = 0;
        for sp in pos_args {
            let fpath = pos_pool[sp.start..sp.start + sp.len];
            var wbytes: u8[>..] = [];
            if !read_file(fpath, wbytes) {
                write_stderr("error: cannot read "); write_stderr(fpath); write_stderr("\n");
                return 1;
            }
            let p, f, ok = run_guest_tests(wbytes);
            if !ok { return 1; }
            total_pass += p;
            total_fail += f;
        }
        print("guest tests: ", total_pass, " passed, ", total_fail, " failed");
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
        return cmd_test_visual(opts, spath, update_flag);
    }
    if str_eq(cmd, "diverge") {
        if opts.replay_file.len == 0 && pos_args.len > 0 {
            let p0 = pos_args[0];
            opts.replay_file.append(pos_pool[p0.start..p0.start + p0.len]);
        }
        return cmd_diverge(opts);
    }
    if str_eq(cmd, "new") {
        if pos_args.len == 0 { write_stderr("error: new requires DIR\n"); return 2; }
        let p0 = pos_args[0];
        return cmd_new(pos_pool[p0.start..p0.start + p0.len], name_arg);
    }
    if str_eq(cmd, "check") {
        let dir = if opts.game_dir.len > 0 { opts.game_dir[..] }
                  else if pos_args.len > 0 { pos_pool[pos_args[0].start..pos_args[0].start + pos_args[0].len] }
                  else { "." };
        let w, e = lint_project(dir);
        print("check ", dir, ": ", e, " error(s), ", w, " warning(s)");
        return if e == 0 { 0 } else { 1 };
    }
    if str_eq(cmd, "gltf") {
        if pos_args.len == 0 { write_stderr("error: gltf requires FILE\n"); return 2; }
        let p0 = pos_args[0];
        let fpath = pos_pool[p0.start..p0.start + p0.len];
        let odir = if out_path.len > 0 { out_path[..] } else { path_dir(fpath) };
        var err: u8[>..] = [];
        if !import_gltf_file(fpath, odir, err) {
            write_stderr("error: "); write_stderr(err); write_stderr("\n");
            return 1;
        }
        return 0;
    }
    if str_eq(cmd, "compile") {
        if opts.game_dir.len == 0 { write_stderr("error: compile requires --project DIR\n"); return 2; }
        return if run_plugin(opts.game_dir,"",out_path,false,true) { 0 } else { 1 };
    }
    if str_eq(cmd, "codegen") {
        let sp = if schema_path.len > 0 { schema_path[..] } else { "protocol/schema.json" };
        if opts.game_dir.len > 0 {
            if out_path.len > 0 { write_stderr("error: plugin codegen writes relative to --project\n"); return 2; }
            return if run_plugin(opts.game_dir,sp,"",check_flag,false) { 0 } else { 1 };
        }
        return run_codegen(sp, out_path, check_flag);
    }

    write_stderr("error: unknown command\n");
    return 2;
}

fn main() {
    exit(cli_main());
}
