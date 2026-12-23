// Validate the argument list before looking for a checkout, compiling a
// plugin, or passing options to a command. "-" means packaged play.
// The launcher expands --name=value for options that take a value.
import std;
import os;

struct CliCommand {
    name: const u8[:],
    operands: const u8[:] = "",
}

const CLI_COMMANDS: CliCommand[37] = [
    CliCommand { name: "tool", operands: "NAME" },
    CliCommand { name: "dev" },
    CliCommand { name: "live", operands: "[STEP...]" },
    CliCommand { name: "scene", operands: "[DIR]" },
    CliCommand { name: "web" },
    CliCommand { name: "run" },
    CliCommand { name: "build" },
    CliCommand { name: "check", operands: "[DIR]" },
    CliCommand { name: "assets" },
    CliCommand { name: "codegen" },
    CliCommand { name: "export" },
    CliCommand { name: "test", operands: "[FILE]" },
    CliCommand { name: "bench", operands: "[DIR]" },
    CliCommand { name: "packets", operands: "DIR" },
    CliCommand { name: "test-guest", operands: "[FILE...]" },
    CliCommand { name: "test-squid", operands: "[FILE...]" },
    CliCommand { name: "gltf", operands: "FILE" },
    CliCommand { name: "import-scene", operands: "FILE" },
    CliCommand { name: "bake-lightmaps", operands: "FILE" },
    CliCommand { name: "diverge", operands: "RECORDING" },
    CliCommand { name: "fuzz", operands: "[DIR]" },
    CliCommand { name: "report", operands: "FILE" },
    CliCommand { name: "new", operands: "DIR" },
    CliCommand { name: "texture", operands: "IMAGE" },
    CliCommand { name: "font", operands: "FONT" },
    CliCommand { name: "patch", operands: "OLD NEW" },
    CliCommand { name: "apply", operands: "PATCH [DIR]" },
    CliCommand { name: "loudness", operands: "FILE [FILE...]" },
    CliCommand { name: "clean" },
    CliCommand { name: "serve" },
    CliCommand { name: "relay" },
    CliCommand { name: "push", operands: "ADDRESS" },
    CliCommand { name: "remote", operands: "ADDRESS [REQUEST...]" },
    CliCommand { name: "check-workers", operands: "DIR" },
    CliCommand { name: "compile" },
    CliCommand { name: "inspect", operands: "FILE" },
    CliCommand { name: "desktop" },
];

struct CliOption {
    name: const u8[:],
    value: const u8[:] = "",
    commands: const u8[:],
}

const CLI_OPTIONS: CliOption[131] = [
    CliOption { name: "--help", commands: "*" },
    CliOption { name: "--version", commands: "*" },
    CliOption { name: "--verbose", commands: "run - compile check bench packets test build export test-guest test-squid diverge fuzz" },
    CliOption { name: "--out", value: "FILE", commands: "texture font" },
    CliOption { name: "--timeout", value: "SECONDS", commands: "live" },
    CliOption { name: "--check", commands: "scene" },
    CliOption { name: "--linear", commands: "texture" },
    CliOption { name: "--flat", commands: "texture" },
    CliOption { name: "--em", value: "N", commands: "font" },
    CliOption { name: "--range", value: "N", commands: "font" },
    CliOption { name: "--width", value: "N", commands: "font" },
    CliOption { name: "--weight", value: "N", commands: "font" },
    CliOption { name: "--chars", value: "TEXT", commands: "font" },
    CliOption { name: "--project", value: "DIR", commands: "tool dev live scene web run build check assets codegen export test bench packets test-guest test-squid diverge fuzz compile" },
    CliOption { name: "--no-pipeline", commands: "dev" },
    CliOption { name: "--port", value: "N", commands: "web test" },
    CliOption { name: "--out", value: "DIR", commands: "build" },
    CliOption { name: "--runtime", value: "EXE", commands: "build" },
    CliOption { name: "--no-optimize", commands: "build" },
    CliOption { name: "--target", value: "TRIPLE", commands: "build" },
    CliOption { name: "--cpu", value: "PRESET", commands: "build" },
    CliOption { name: "--bundle-id", value: "ID", commands: "build" },
    CliOption { name: "--web", commands: "build" },
    CliOption { name: "--web-compact", commands: "build" },
    CliOption { name: "--web-features", value: "LIST", commands: "build" },
    CliOption { name: "--worker-deadlines", commands: "build" },
    CliOption { name: "--steam", commands: "build" },
    CliOption { name: "--itch", commands: "build" },
    CliOption { name: "--upload", commands: "build" },
    CliOption { name: "--label", value: "TEXT", commands: "build" },
    CliOption { name: "--zip", value: "FILE", commands: "build" },
    CliOption { name: "--desktop", commands: "build" },
    CliOption { name: "--network", commands: "build" },
    CliOption { name: "--assets-only", commands: "check" },
    CliOption { name: "--check", commands: "codegen" },
    CliOption { name: "--rust", value: "FILE", commands: "codegen" },
    CliOption { name: "--out", value: "FILE", commands: "codegen" },
    CliOption { name: "--schema", value: "FILE", commands: "codegen" },
    CliOption { name: "--check", commands: "assets" },
    CliOption { name: "--only", value: "STEP", commands: "assets" },
    CliOption { name: "--cache", value: "DIR", commands: "assets" },
    CliOption { name: "--watch", commands: "assets compile" },
    CliOption { name: "--devtools", commands: "compile" },
    CliOption { name: "--out", value: "DIR", commands: "export packets" },
    CliOption { name: "--out", value: "FILE", commands: "patch" },
    CliOption { name: "--store", value: "DIR", commands: "build patch" },
    CliOption { name: "--out", value: "DIR", commands: "gltf import-scene" },
    CliOption { name: "--name", value: "NAME", commands: "gltf import-scene" },
    CliOption { name: "--shader", value: "KEY", commands: "gltf import-scene" },
    CliOption { name: "--out", value: "DIR", commands: "bake-lightmaps" },
    CliOption { name: "--size", value: "N", commands: "bake-lightmaps" },
    CliOption { name: "--samples", value: "N", commands: "bake-lightmaps" },
    CliOption { name: "--bounces", value: "N", commands: "bake-lightmaps" },
    CliOption { name: "--scene", value: "FILE", commands: "import-scene" },
    CliOption { name: "--scale", value: "FACTOR", commands: "import-scene" },
    CliOption { name: "--vat", value: "FPS", commands: "gltf" },
    CliOption { name: "--vat-shader", value: "KEY", commands: "gltf" },
    CliOption { name: "--squid", value: "DIR", commands: "new" },
    CliOption { name: "--name", value: "NAME", commands: "new" },
    CliOption { name: "--plugin", value: "NAME", commands: "new" },
    CliOption { name: "--entry", value: "FILE", commands: "new" },
    CliOption { name: "--update", commands: "test test-guest test-squid" },
    CliOption { name: "--golden", value: "DIR", commands: "test test-guest test-squid" },
    CliOption { name: "--out", value: "DIR", commands: "test test-guest test-squid" },
    CliOption { name: "--review", commands: "test" },
    CliOption { name: "--last", commands: "test" },
    CliOption { name: "--only", value: "NAME", commands: "test" },
    CliOption { name: "--session", commands: "test-guest test-squid" },
    CliOption { name: "--filter", value: "TEXT", commands: "test-guest test-squid" },
    CliOption { name: "--jobs", value: "N", commands: "test-guest test-squid" },
    CliOption { name: "--deadline", value: "SECONDS", commands: "test-guest test-squid" },
    CliOption { name: "--runs", value: "N", commands: "bench" },
    CliOption { name: "--json", commands: "bench" },
    CliOption { name: "--compare", value: "FILE", commands: "bench" },
    CliOption { name: "--threshold", value: "PCT", commands: "bench" },
    CliOption { name: "--against", value: "DIR", commands: "diverge" },
    CliOption { name: "--seed", value: "N", commands: "fuzz" },
    CliOption { name: "--runs", value: "N", commands: "fuzz" },
    CliOption { name: "--out", value: "DIR", commands: "fuzz" },
    CliOption { name: "--out", value: "DIR", commands: "report" },
    CliOption { name: "--normalize", commands: "loudness" },
    CliOption { name: "--lufs", value: "N", commands: "loudness" },
    CliOption { name: "--ceiling", value: "N", commands: "loudness" },
    CliOption { name: "--targets", value: "FILE", commands: "loudness" },
    CliOption { name: "--mute", commands: "- dev run" },
    CliOption { name: "--audio-buffer", value: "N", commands: "- dev run" },
    CliOption { name: "--headless", commands: "- dev run" },
    CliOption { name: "--screenshot", value: "PNG", commands: "- dev run" },
    CliOption { name: "--shot", value: "PNG", commands: "- dev run" },
    CliOption { name: "--shots", value: "DIR", commands: "- dev run" },
    CliOption { name: "--record", value: "VIDEO", commands: "- dev run" },
    CliOption { name: "--data", value: "DIR", commands: "- dev run" },
    CliOption { name: "--settle", commands: "- dev run" },
    CliOption { name: "--no-settle", commands: "- dev run" },
    CliOption { name: "--frame-budget", value: "MS", commands: "- dev run" },
    CliOption { name: "--record-input", value: "FILE", commands: "- dev run" },
    CliOption { name: "--history", commands: "- dev run" },
    CliOption { name: "--overlap", commands: "- dev run" },
    CliOption { name: "--trace", value: "FILE", commands: "- dev run" },
    CliOption { name: "--broadcast", value: "ADDRESS", commands: "- dev run" },
    CliOption { name: "--spectate", value: "ADDRESS", commands: "- dev run" },
    CliOption { name: "--net", value: "PLAYER:ADDRESS,...", commands: "- dev run" },
    CliOption { name: "--devtools-listen", value: "ADDRESS", commands: "- dev run" },
    CliOption { name: "--clipboard", commands: "- dev run" },
    CliOption { name: "--size", value: "WxH", commands: "- dev run bench packets" },
    CliOption { name: "--fps", value: "N", commands: "- dev run bench packets" },
    CliOption { name: "--replay", value: "FILE", commands: "- run diverge" },
    CliOption { name: "--no-wasm-cache", commands: "- run" },
    CliOption { name: "--dev-session", value: "DIR", commands: "- run" },
    CliOption { name: "--window", commands: "- run" },
    CliOption { name: "--frames", value: "N", commands: "- dev run bench packets fuzz" },
    CliOption { name: "--script", value: "STEPS", commands: "- dev run bench packets fuzz" },
    CliOption { name: "--script-file", value: "FILE", commands: "- dev run bench packets fuzz" },
    CliOption { name: "--mod", value: "DIR", commands: "- dev run packets" },
    CliOption { name: "--game", value: "DIR", commands: "- build run check test bench packets diverge fuzz" },
    CliOption { name: "--assets", value: "DIR", commands: "- run test bench packets diverge fuzz" },
    CliOption { name: "--scene", value: "FILE", commands: "- run test bench packets diverge fuzz" },
    CliOption { name: "--software", commands: "- dev run test test-guest test-squid" },
    CliOption { name: "--gpu", commands: "- dev web run build check" },
    CliOption { name: "--aot", commands: "- dev run bench packets test test-guest test-squid diverge fuzz build" },
    CliOption { name: "--overlay", commands: "dev run -" },
    CliOption { name: "--overlay-shot", value: "PNG", commands: "dev run -" },
    CliOption { name: "--listen", value: "ADDRESS", commands: "serve relay" },
    CliOption { name: "--dir", value: "DIR", commands: "serve" },
    CliOption { name: "--allow-run", commands: "serve" },
    CliOption { name: "--token", value: "TEXT", commands: "serve push" },
    CliOption { name: "--package", value: "DIR", commands: "push" },
    CliOption { name: "--name", value: "NAME", commands: "push" },
    CliOption { name: "--run", value: "FILE", commands: "push" },
    CliOption { name: "--text", value: "TEXT", commands: "remote" },
    CliOption { name: "--follow", commands: "remote" },
];

// All candidates are ASCII. Count a non-ASCII input character as a single
// substitution, regardless of how many bytes it occupies.
fn cli_distance(word: const u8[:], candidate: const u8[:]) -> i64 {
    if word.len+2 < candidate.len || word.len > 4*(candidate.len+2) { return 3; }
    var row: i64[>..] = [];
    for j in 0..candidate.len+1 { row.push(j); }
    for ch in word {
        if (ch & 0xc0) == 0x80 { continue; }
        var diagonal = row[0];
        row[0] += 1;
        for other,j in candidate {
            let replaced = diagonal + (if ch == other { 0 } else { 1 });
            diagonal = row[j+1];
            row[j+1] = min(replaced,1+min(diagonal,row[j]));
        }
    }
    return row[candidate.len];
}

struct CliHint {
    best: i64 = 3,
    name: u8[>..] = [],
}

fn cli_consider(hint: CliHint&, word: const u8[:], candidate: const u8[:]) {
    let n = cli_distance(word,candidate);
    if n < hint.best || (n == hint.best && compare(candidate,hint.name) < 0) {
        hint.best = n;
        hint.name.clear();
        hint.name.append(candidate);
    }
}

fn cli_help_hint(hint: const CliHint&) {
    if hint.name.len > 0 { write_stderr(str(" (did you mean ",hint.name,"?)")); }
    write_stderr(" (pen --help)\n");
}

fn cli_path(s: const u8[:]) -> bool {
    return starts_with(s,".") || position(s,'/') >= 0 || is_dir(s) || file_exists(s);
}

fn cli_allows(scope: const u8[:], command: const u8[:]) -> bool {
    if scope == "*" { return true; }
    for name in words(scope) {
        if name == command { return true; }
    }
    return false;
}

fn cli_invocation(command: const u8[:]) -> u8[>..] {
    var words = str("pen");
    if command != "-" { format(words," ",command); }
    return words;
}

fn cli_bad_option(command: const u8[:], flag: const u8[:]) {
    var hint = CliHint {};
    var alternatives: const u8[:][>..] = [];
    for opt in CLI_OPTIONS {
        if opt.name == flag {
            for name in words(opt.commands) { alternatives.push(name); }
        } else if cli_allows(opt.commands,command) {
            cli_consider(hint,flag,opt.name);
        }
    }
    if alternatives.len == 0 {
        write_stderr(str("error: ",cli_invocation(command)," has no option ",flag));
        cli_help_hint(hint);
        return;
    }
    write_stderr(str("error: ",flag," is for "));
    for name,i in alternatives {
        if i > 0 { write_stderr(if i+1 == alternatives.len { " and " } else { ", " }); }
        write_stderr(cli_invocation(name));
    }
    write_stderr(str(", not ",cli_invocation(command),"\n"));
}

// These short names are accepted by the command handlers, too.
fn cli_option_name(flag: const u8[:]) -> const u8[:] {
    if flag == "-h" { return "--help"; }
    if flag == "-V" { return "--version"; }
    if flag == "-o" { return "--out"; }
    if flag == "-v" { return "--verbose"; }
    return flag;
}

fn cli_option(command: const u8[:], flag: const u8[:]) -> i64 {
    for opt,i in CLI_OPTIONS {
        if opt.name == flag && cli_allows(opt.commands,command) { return i; }
    }
    cli_bad_option(command,flag);
    return -1;
}

const CLI_INVALID: i64 = -1;
const CLI_OK: i64 = 0;
const CLI_HELP: i64 = 1;
const CLI_VERSION: i64 = 2;

fn cli_check(argv: u8[:][:], command: const u8[:], usage: const u8[:], start: i64) -> i64 {
    var least: i64 = 0;
    var most: i64 = 0;
    for operand in words(usage) {
        if operand[0] != '[' { least += 1; }
        most += 1;
    }
    if ends_with(usage,"...]") { most = argv.len; }
    var found: i64 = 0;
    var selected = false;
    var i = start;
    while i < argv.len {
        let item = argv[i];
        i += 1;
        // A tool owns the complete tail. Remote requests can carry negative
        // numbers (including the frame offset in "state -1").
        if command == "tool" && item[..] == "--" { break; }
        if item.len == 0 || item[0] != '-' || (item.len > 1 && item[1] >= '0' && item[1] <= '9') {
            if found == 0 && (command == "-" || command == "run") && cli_path(item) {
                most = 1;
            }
            if found >= most {
                var allowed: u8[>..] = [];
                if most == 0 { allowed.append("no operands"); }
                else { format(allowed,if usage.len == 0 { "[DIR]" } else { usage }," and options"); }
                write_stderr(str("error: ",cli_invocation(command)," takes ",allowed,", not ",item,"\n"));
                return CLI_INVALID;
            }
            found += 1;
            continue;
        }
        let key,_,inline_value = split_once(item,'=');
        let flag = cli_option_name(key);
        let index = cli_option(command,flag);
        if index < 0 { return CLI_INVALID; }
        let placeholder = CLI_OPTIONS[index].value;
        if placeholder.len == 0 {
            if inline_value {
                write_stderr(str("error: ",flag," takes no value\n")); return CLI_INVALID;
            }
            if flag == "--help" { return CLI_HELP; }
            if flag == "--version" { return CLI_VERSION; }
        } else {
            if i >= argv.len || starts_with(argv[i],"--") {
                write_stderr(str("error: ",flag," takes a value: ",flag," ",placeholder,"\n")); return CLI_INVALID;
            }
            i += 1;
            if flag == "--game" || flag == "--project" { selected = true; }
            if (command == "packets" && flag == "--out") || (command == "diverge" && flag == "--replay") {
                least = 0;
                most = 0;
            }
        }
    }
    if found < least {
        write_stderr(str("error: ",cli_invocation(command)," needs ",usage,"\n")); return CLI_INVALID;
    }
    if found > most || (selected && found > 0 && (command == "-" || command == "run" ||
        command == "check" || command == "bench" || command == "fuzz")) {
        write_stderr(str("error: ",cli_invocation(command)," received two paths for the same argument\n"));
        return CLI_INVALID;
    }
    return CLI_OK;
}

fn cli_arguments(argv: u8[:][:], start: i64, cmd: u8[>..]&) -> i64 {
    let first = argv[start];
    for spec in CLI_COMMANDS {
        if spec.name == first {
            cmd.append(first);
            return cli_check(argv,first,spec.operands,start+1);
        }
    }
    if starts_with(first,"-") || cli_path(first) { return cli_check(argv,"-","",start); }
    var hint = CliHint {};
    for spec in CLI_COMMANDS { cli_consider(hint,first,spec.name); }
    write_stderr(str("error: unknown command ",first));
    cli_help_hint(hint);
    write_stderr("commands");
    for spec in CLI_COMMANDS { write_stderr(str(" ",spec.name)); }
    write_stderr("\n");
    return CLI_INVALID;
}
