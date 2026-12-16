import std;
import os;
import transport;
import program;
import sha256;
import binary;
import player_stamp;
import checkout_host;
import launch;

// The developer CLI owns a private directory for each live instance.
// A copy of the immutable library can be mapped by a spare worker during
// checkpoint replacement, without closing or relinking the active one.
root struct GuestCompiler {
    cc: u8[>..] = [],
    emitter: u8[>..] = [],
    identity: u8[>..] = [],
    offer: bool = false,
    zig: bool = false,
}
var guest_compiler = GuestCompiler {};

fn guest_callback() -> const u8[:] {
    return if PROGRAM_SUFFIX.len > 0 { "pen-aot-callback.dll" } else { "libpen-aot-callback.dylib" };
}

fn guest_available() -> bool {
    if guest_compiler.cc.len != 0 { return true; }
    let file = str(dev_host.dir,"wtime-emit",PROGRAM_SUFFIX);
    if !file_exists(file) || !file_exists(str(dev_host.dir,GUEST)) ||
       !file_exists(str(dev_host.dir,guest_callback())) { return false; }
    var cc: u8[>..] = [];
    let zig = program_path("zig","PEN_ZIG",cc);
    if !zig && !program_path(if PROGRAM_SUFFIX.len == 0 { "cc" } else { "gcc" },"",cc) {
        return false;
    }
    guest_compiler.emitter.append(file);
    guest_compiler.cc.append(cc);
    guest_compiler.zig = zig;
    return true;
}

fn guest_prepare() -> bool {
    if desktop.directory.len != 0 { return true; }
    if !guest_available() || !dev_folder() { return false; }
    let root_dir = str(dev_host.work,"/guests");
    if !make_dir(root_dir) { return false; }
    for i in desktop.guest.len {
        if !make_dir(str(root_dir,"/",i+1)) { return false; }
    }
    desktop.directory.append(root_dir);
    return true;
}

// Match the Linux launcher. Playback and checkout tests offer the compiler
// by default. Offline commands opt in through PEN_WTIME_AOT or --aot.
fn automatic_guest(default_on: bool) -> bool {
    var setting: u8[>..] = [];
    if !host_env("PEN_WTIME_AOT",setting) { return default_on; }
    to_lower(setting);
    return setting.len > 0 && setting[..] != "0" && setting[..] != "false";
}

fn guest_matches(argv: const u8[:][:], command: const u8[:]) {
    let playing = command == "run" || command == "-";
    var offer = automatic_guest(playing) &&
        (playing || command == "bench" || command == "packets" ||
         command == "diverge" || command == "test");
    var force = false;
    for word in argv {
        if word == "--" { break; }
        if word == "--no-wasm-cache" || word == "--dev-session" { offer = false; }
        if word == "--aot" || (command == "build" && word == "--cpu") { force = true; }
    }
    if force && (command == "test-squid" || command == "test-guest") { return; }
    if force || (offer && guest_available()) {
        if !guest_prepare() {
            write_stderr("guest compilation requires --cli --guest-aot and Zig or a native C compiler\n");
            exit(1);
        }
        guest_compiler.offer = !force && playing;
    }
}

fn guest_file(from: const u8[:], to: const u8[:], executable: bool) -> bool {
    var data: u8[>..] = [];
    return read_file(from,data) && write_file_atomic(to,data) && (!executable || set_program_mode(to));
}

// Native code belongs only in the current user's system cache. Skip both
// lookup and publication for a redirected or unavailable cache directory.
fn compiler_cache(bucket: const u8[:], base: u8[>..]&) -> bool {
    var cache: u8[>..] = [];
    if !private_cache_root(base) || !dev_cache_home(cache) ||
       cache[..] != base[..] || !private_cache_folder(base) { return false; }
    for folder in split(bucket,'/') {
        base.push('/');
        base.append(folder);
        if !private_cache_folder(base) { return false; }
    }
    if guest_compiler.identity.len == 0 {
        var bytes: u8[>..] = [];
        if !read_file(guest_compiler.emitter,bytes) { return false; }
        let cc = tool_stat(guest_compiler.cc);
        if cc.kind == 0 { return false; }
        format(bytes,"\n",report_system,"\n",player_version,"\n",guest_compiler.cc,"\n",cc.size," ",cc.modified);
        let id = sha256_bytes(bytes);
        append_sha256_hex(guest_compiler.identity,id);
    }
    return true;
}

fn guest_identity() -> bool {
    var base: u8[>..] = [];
    if !compiler_cache("pen/wasm/guest-v1",base) { return false; }
    dev_host.reply.append(guest_compiler.identity);
    return true;
}

// Schedule complete translation units across a bounded group of processes.
// Start the largest files first to avoid one large link dependency at the end.
struct GuestUnit { order: i64, size: i64 }
fn build_units(dir: const u8[:], args: const u8[:][:], count: i64, units: GuestUnit[>..]&, testing: bool) -> bool {
    var files: u8[>..] = [];
    files.append("code/sh0.c\ncode/rt_exports.c\n");
    for i in count { format(files,"code/part",i,".c\n"); }
    let sources = split(files,'\n');
    for source,i in sources {
        if source.len == 0 { continue; }
        let size = tool_file_size(str(dir,"/",source));
        if size < 0 { return false; }
        if size == 0 { continue; } // A module without shared data has an empty sh0.c.
        var k = units.len;
        units.push(GuestUnit { order: i, size: size });
        while k > 0 && units[k-1].size < size {
            units[k] = units[k-1];
            k -= 1;
        }
        units[k] = GuestUnit { order: i, size: size };
    }
    let capacity = if testing { 1 } else { clamp(available_cpus(),1,4) };
    var workers: Connection[4] = [Connection {};4];
    var running = 0;
    var issued = 0;
    var ok = true;
    while issued < units.len || running > 0 {
        while ok && running < capacity && issued < units.len {
            let item = units[issued];
            var cmd: const u8[:][>..] = [];
            for s in args { cmd.push(s); }
            cmd.push(if item.size > 2000000 { "-O0" } else { "-O1" });
            cmd.push("-w");
            cmd.push("-c");
            cmd.push(sources[item.order]);
            cmd.push("-o");
            let obj = str("code/u",issued,".o");
            cmd.push(obj);
            if !program_spawn(workers[running],guest_compiler.cc,cmd,dir,"",false,true) {
                ok = false;
                break;
            }
            issued += 1;
            running += 1;
        }
        if running == 0 { break; }
        var ready = false;
        for i in running {
            let status = tool_wait(workers[i],0);
            if status < 0 { continue; }
            program_close(workers[i]);
            if status != 0 { ok = false; }
            running -= 1;
            workers[i] = workers[running];
            workers[running] = Connection {};
            ready = true;
            break;
        }
        if !ready { sleep_ms(3); }
    }
    return ok;
}

fn guest_build(dir: const u8[:], request: const u8[:], testing: bool = false) -> bool {
    let desired,cpu,_ = split_once(request,' ');
    let windows = PROGRAM_SUFFIX.len > 0;
    let arm = ends_with(report_system,"aarch64");
    let target = if windows { "windows" } else if arm { "macos-arm64" } else { "macos-x64" };
    if desired != "0" && desired != target {
        write_stderr(str("guest compiler requires a ",target," player\n"));
        return false;
    }
    var empty: const u8[:][>..] = [];
    if checkout_command(dir,guest_compiler.emitter,empty,"",false,true) != 0 { return false; }
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/code/parts"),raw) { return false; }
    let count,ok = parse_int(raw);
    if !ok || count < 1 || count > 1000 { return false; }
    var args: const u8[:][>..] = [];
    if guest_compiler.zig {
        args.push("cc");
        args.push("-target");
        args.push(if windows { "x86_64-windows-gnu" } else if arm { "aarch64-macos.11.0" }
                  else { "x86_64-macos.11.0" });
    } else if !windows {
        args.push("-arch");
        args.push(if arm { "arm64" } else { "x86_64" });
    }
    if cpu.len > 0 {
        if cpu == "native" { args.push(if guest_compiler.zig { "-mcpu=native" } else { "-march=native" }); }
        else if cpu == "generic" || cpu == "x86-64-v2" {
            args.push(if guest_compiler.zig { "-mcpu=x86_64_v2" } else { "-march=x86-64-v2" });
        } else if cpu == "x86-64-v3" {
            args.push(if guest_compiler.zig { "-mcpu=x86_64_v3" } else { "-march=x86-64-v3" });
        } else if cpu == "x86-64-v4" {
            args.push(if guest_compiler.zig { "-mcpu=x86_64_v4" } else { "-march=x86-64-v4" });
        } else { write_stderr("unsupported --cpu for a portable guest\n"); return false; }
    }
    args.push("-g0");
    args.push("-DNDEBUG");
    args.push("-fno-sanitize=all");
    args.push("-fno-strict-aliasing");
    args.push("-ffp-contract=off");
    var units: GuestUnit[>..] = [];
    if !build_units(dir,args,count,units,testing) { return false; }
    args.push("-shared");
    if windows {
        args.push("-s");
        args.push(if guest_compiler.zig { "-Wl,/Brepro" } else { "-Wl,--no-insert-timestamp" });
    } else { args.push("-Wl,-install_name,@rpath/libguest.dylib"); }
    var names: u8[>..] = [];
    for i in units.len { format(names,"code/u",i,".o\n"); }
    for file in split(names,'\n') { if file.len > 0 { args.push(file); } }
    args.push("-o");
    args.push(GUEST_LIBRARY);
    return checkout_command(dir,guest_compiler.cc,args,"",false,true) == 0 &&
           (testing || guest_file(str(dir,"/",GUEST_LIBRARY),str(dir,"/guest.so"),false));
}

fn guest_request(slot: i64, data: const u8[:]) -> bool {
    if dev_host.pos != dev_host.reply.len || data.len < 2 || data[data.len-1] != '\n' { return false; }
    let dir = str(desktop.directory,"/",slot+1);
    dev_host.reply.clear();
    dev_host.pos = 0;
    if data == "identity 0\n" {
        if !guest_identity() { for _ in 64 { dev_host.reply.push(' '); } }
        return true;
    }
    if data == "hash game.wasm\n" || data == "hash guest.so\n" {
        var bytes: u8[>..] = [];
        if read_file(str(dir,"/",data[5..data.len-1]),bytes) {
            let hash = sha256_bytes(bytes);
            append_sha256_hex(dev_host.reply,hash);
        } else { for _ in 64 { dev_host.reply.push(' '); } }
        return true;
    }
    if starts_with(data,"reuse ") {
        let cb = guest_callback();
        desktop.active = slot;
        return guest_file(str(dev_host.dir,GUEST),str(dir,"/",GUEST),true) &&
               guest_file(str(dev_host.dir,cb),str(dir,"/",cb),false) &&
               guest_file(str(dir,"/guest.so"),str(dir,"/",GUEST_LIBRARY),false) &&
               guest_write(desktop.guest[slot],dir,data);
    }
    var ok = false;
    if data == "copy 0\n" && slot < 2 {
        ok = guest_file(str(desktop.directory,"/",2-slot,"/guest.so"),str(dir,"/guest.so"),false);
    } else if starts_with(data,"build ") {
        ok = guest_build(dir,data[6..data.len-1]);
    } else { return false; }
    binary::write_u32le(dev_host.reply,if ok { 0 } else { 1 });
    return true;
}
