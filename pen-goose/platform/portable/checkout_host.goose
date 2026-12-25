import std;
import os;
import transport;
import program;
import sha256;
import launch;

root struct Development {
    command: u8[>..] = [],
    tests: u8[>..] = [],
    request: u8[>..] = [],
    reply: u8[>..] = [],
    pos: i64 = 0,
    dir: u8[>..] = [],
    work: u8[>..] = [],
    pending: bool = false,
    window: bool = false,
    show: bool = false,
}

var dev_host = Development {};
const LAUNCH_TIMEOUT: i64 = 999999999;

fn dev_folder() -> bool {
    if dev_host.work.len > 0 { return true; }
    var parent: u8[>..] = [];
    if !temporary_root(parent) || !temporary_folder(parent,"pen-work-",dev_host.work) { return false; }
    for i in dev_host.work.len { if dev_host.work[i] == 92 { dev_host.work[i] = '/'; } }
    return true;
}

// Preserve the launcher's binary framing. Only a flush ends a request,
// including reads and writes with embedded NUL bytes in the payload.
fn launch_status(code: i64) {
    let n = str(clamp(code,0,LAUNCH_TIMEOUT));
    for _ in 9-n.len { dev_host.reply.push('0'); }
    dev_host.reply.append(n);
}
fn launch_payload(bytes: const u8[:]) {
    if bytes.len >= LAUNCH_TIMEOUT { launch_status(LAUNCH_TIMEOUT); return; }
    launch_status(bytes.len);
    dev_host.reply.append(bytes);
}
fn launch_read(out: u8[>..]&, size: i64) -> bool {
    if dev_host.pos == dev_host.reply.len { return player_read(out,size); }
    let take = min(size,dev_host.reply.len-dev_host.pos);
    out.append(dev_host.reply[dev_host.pos..dev_host.pos+take]);
    dev_host.pos += take;
    return take > 0;
}
struct RequestCursor { pos: i64 = 0, ok: bool = true }
fn field_bytes(data: const u8[:], c: RequestCursor&) -> const u8[:] {
    let start = c.pos;
    while c.pos < data.len && data[c.pos] != 0 { c.pos += 1; }
    if c.pos == data.len { c.ok = false; return ""; }
    c.pos += 1;
    return data[start..c.pos-1];
}
fn field_int(data: const u8[:], c: RequestCursor&) -> i64 {
    let n,valid = parse_int(field_bytes(data,c));
    if !valid || n < 0 { c.ok = false; return 0; }
    return n;
}

fn dev_cache_home(out: u8[>..]&) -> bool {
    if host_env("XDG_CACHE_HOME",out) && out.len > 0 {
        if PROGRAM_SUFFIX.len > 0 {
            for i in out.len { if out[i] == 92 { out[i] = '/'; } }
        }
        return true;
    }
    return private_cache_root(out);
}

struct Tool {
    io: Connection = Connection {},
    active: bool = false,
    input_open: bool = false,
    status: i64 = -1,
}

root struct Projects {
    tools: Tool[>..] = [],
}
var projects = Projects {};

fn tool_collect(child: Tool&, ms: i64) -> i64 {
    if child.status < 0 { child.status = tool_wait(child.io,ms); }
    return if child.status < 0 { LAUNCH_TIMEOUT } else { child.status };
}
fn tool_stop(child: Tool&) {
    if child.status < 0 && tool_collect(child,0) == LAUNCH_TIMEOUT {
        tool_kill(child.io);
        let _ = tool_collect(child,5000);
    }
}
fn tool_drop(child: Tool&) {
    if !child.active { return; }
    tool_stop(child);
    tool_release(child.io);
    child.active = false;
}

fn tool_spawn(data: const u8[:], c: RequestCursor&, id: i64, packed: bool) -> bool {
    if id > 65536 || !dev_folder() { return false; }
    let digest = if packed { field_bytes(data,c) } else { "" };
    let cwd = field_bytes(data,c);
    let count = field_int(data,c);
    let envc = field_int(data,c);
    if !c.ok || count > 4097 || envc >= count { return false; }
    var words: const u8[:][>..] = [];
    for _ in count { words.push(field_bytes(data,c)); }
    if !c.ok || c.pos != data.len { return false; }
    let exe = words[envc];
    if packed && (digest.len != 64 || contains(digest,'/') || contains(digest,92 as u8) ||
                 exe != str(dev_host.work,"/program-",digest) || !set_program_mode(exe)) {
        return false;
    }
    let err = str(dev_host.work,"/",id,".err");
    while projects.tools.len < id { projects.tools.push(Tool {}); }
    if projects.tools[id-1].active { return false; }
    var io = Connection {};
    if !open_tool(io,exe,words[envc+1..],words[..envc],cwd,err) {
        launch_status(1);
        return true;
    }
    projects.tools[id-1] = Tool { io:io, active:true, input_open:true };
    launch_status(0);
    return true;
}

fn tool_handle(data: const u8[:], c: RequestCursor&, op: const u8[:], id: i64, ms: i64) -> bool {
    if op == "spawn" || op == "spawn-packed" { return tool_spawn(data,c,id,op == "spawn-packed"); }
    if id < 1 || id > projects.tools.len || !projects.tools[id-1].active { return false; }
    var child .= projects.tools[id-1];
    if op == "close" {
        if child.input_open { tool_close_input(child.io); child.input_open = false; }
    } else if op == "kill" { tool_stop(child); }
    else if op == "drop" { tool_drop(child); }
    else if op == "wait" { launch_status(tool_collect(child,ms)); }
    else if op == "tail" {
        var tail: u8[>..] = [];
        let path = str(dev_host.work,"/",id,".err");
        let bytes = tool_file_size(path);
        if bytes > 0 { let _ = read_file(path,max(0,bytes-65536),65536,tail); }
        launch_payload(tail);
    } else if op == "read" {
        let n = field_int(data,c);
        if !c.ok || n > 1048576 { return false; }
        var result: u8[>..] = [];
        if n > 0 && !tool_read(child.io,result,n,ms) { launch_status(LAUNCH_TIMEOUT); }
        else { launch_payload(result); }
    } else if op == "write" {
        let n = field_int(data,c);
        if !c.ok || n != data.len-c.pos { return false; }
        if !child.input_open { launch_status(2); }
        else { launch_status(if tool_write(child.io,data[c.pos..],ms) { 0 } else { 1 }); }
    } else { return false; }
    return true;
}

fn tools_finish() {
    for i in projects.tools.len { tool_drop(projects.tools[i]); }
}

// The watch and recipe protocols use the same fields as the Linux launcher.
// Keep comparisons independent of display locale and skip generated trees.
struct DirEntry { start:i64, len:i64 }
fn dev_walk(path: const u8[:], op: const u8[:], skip: const u8[:], epoch: i64,
            out: u8[>..]&) -> bool {
    let watch = op == "metadata" || op == "snapshot";
    var names = str(path);
    var nodes: DirEntry[>..] = [DirEntry {0,path.len}];
    var folders: DirEntry[>..] = [];
    var i: i64 = 0;
    while i < nodes.len {
        let span = nodes[i];
        let current = str(names[span.start..span.start+span.len]);
        i += 1;
        if current.len > 32767 { return false; }
        let file = tool_stat(current);
        if file.kind == 2 {
            var list: u8[>..] = [];
            if !list_dir(current,list) { if watch { continue; } return false; }
            folders.push(span);
            for word in split(list,'\n') {
                if word.len == 0 || word == "." || word == ".." { continue; }
                if contains(word,'/') || (PATH_SEPARATOR == 59 && contains(word,92 as u8)) { return false; }
                if watch && (word == ".git" || word == ".pen") { continue; }
                let start = names.len;
                names.append(current);
                if current[current.len-1] != '/' { names.push('/'); }
                names.append(word);
                nodes.push(DirEntry {start,names.len-start});
            }
        } else if op == "remove" {
            if file.kind != 0 && !delete_file(current) && !delete_dir(current) { return false; }
        } else if file.kind == 1 {
            if op == "package-list" {
                var off = path.len;
                if off < current.len && current[off] == '/' { off += 1; }
                if off == current.len { return false; }
                format(out,current[off..],"\0",file.size,"\0",if program_executable(current) { "755" } else { "644" },"\0");
            }
            if op == "sizes" { format(out,file.size,"\n"); }
            if watch && skip != current[..] {
                let time = str(1000000000+abs(file.modified%1000000000));
                format(out,file.size," ",file.modified/1000000000,".",time[1..]," ",file.changed," ",file.node," ",current);
                out.push(0);
            }
            if op == "timestamp" && !file_timestamp(current,epoch) { return false; }
        } else if file.kind == 0 && !watch { return false; }
    }
    if op == "timestamp" || op == "remove" {
        var index = folders.len;
        while index > 0 {
            index -= 1;
            let span = folders[index];
            let dir = names[span.start..span.start+span.len];
            if op == "remove" { if !delete_dir(dir) { return false; } }
            else if !file_timestamp(dir,epoch) { return false; }
        }
    }
    return true;
}
fn dev_stat(op: const u8[:], data: const u8[:], c: RequestCursor&) -> bool {
    var bytes: u8[>..] = [];
    let skip = if op == "snapshot" { field_bytes(data,c) } else { "" };
    let count = if op == "sizes" { 1 } else { field_int(data,c) };
    if !c.ok || count > data.len { return false; }
    for _ in count {
        let path = field_bytes(data,c);
        if !c.ok || path.len == 0 { return false; }
        if !dev_walk(path,op,skip,0,bytes) || bytes.len >= LAUNCH_TIMEOUT {
            if op == "snapshot" { return false; }
            launch_status(LAUNCH_TIMEOUT); return true;
        }
    }
    if op == "snapshot" { let digest = sha256_bytes(bytes); append_sha256_hex(dev_host.reply,digest); }
    else { launch_payload(bytes); }
    return c.pos == data.len;
}
fn dev_apply(op: const u8[:], data: const u8[:], c: RequestCursor&) -> bool {
    let path = field_bytes(data,c);
    var ok = false;
    if op == "timestamp" {
        let epoch = field_int(data,c);
        var scratch: u8[>..] = [];
        if c.ok && find(path,"/.pen-build-") >= 0 {
            ok = dev_walk(path,op,"",epoch,scratch);
        }
    } else if op == "touch" {
        if find(path,"/records/steps/") >= 0 && ends_with(path,".json") && tool_stat(path).kind == 1 {
            ok = file_timestamp(path,time_ns()/1000000000);
        }
    } else if op == "executable" {
        ok = find(path,"/.pen-build-") >= 0 && tool_stat(path).kind == 1 && set_program_mode(path);
    } else if op == "installed" {
        var tool: u8[>..] = [];
        ok = find_tool(path,tool);
    }
    launch_status(if ok { 0 } else { 1 });
    return c.ok && c.pos == data.len;
}

// The checkout CLI owns these fixed commands. A compiler plugin can only
// start processes from the grants checked in the plugin host.
fn program_path(name: const u8[:], key: const u8[:], path: u8[>..]&) -> bool {
    var custom: u8[>..] = [];
    if key.len != 0 && host_env(key,custom) && custom.len != 0 {
        if file_exists(custom) { return canonical(custom,path); }
        return find_tool(custom,path);
    }
    return find_tool(name,path);
}
fn checkout_command(cwd: const u8[:], program: const u8[:], words: const u8[:][:],
                    output: const u8[:], cargo: bool, log: bool) -> i64 {
    var conn = Connection {};
    if !cargo {
        if !program_spawn(conn,program,words,cwd,output,false,log) { return 1; }
    } else {
        var exe: u8[>..] = [];
        var project: u8[>..] = [];
        var old: u8[>..] = [];
        if !current_program(exe) { return 1; }
        let has_project = host_env("PEN_PROJECT",project);
        let has_old = host_env("PEN_EXECUTABLE",old);
        let started = program_variable("PEN_PROJECT",cwd,true) && program_variable("PEN_EXECUTABLE",exe,true) &&
                      program_spawn(conn,program,words,cwd,output,true,false);
        let _ = program_variable("PEN_PROJECT",project,has_project);
        let _ = program_variable("PEN_EXECUTABLE",old,has_old);
        if !started { return 1; }
    }
    return program_wait(conn);
}
fn checkout_run(data: const u8[:], c: RequestCursor&, op: const u8[:], id: i64) -> bool {
    let capture = op == "wasm-version" || op == "show";
    let failed = if capture { LAUNCH_TIMEOUT } else { 1 };
    if !dev_folder() { launch_status(failed); return true; }
    var program: u8[>..] = [];
    var cwd = str(".");
    var words: const u8[:][>..] = [];
    let input = str(dev_host.work,"/input.wasm");
    let output = str(dev_host.work,"/output.wasm");
    let source = str(dev_host.work,"/input.map");
    let dest = str(dev_host.work,"/output.map");
    if op == "wasm-version" || op == "wasm-opt" {
        if dev_host.command[..] != "build" || c.pos != data.len { return false; }
        if !find_tool("wasm-opt",program) {
            launch_status(if capture { 0 } else { 1 });
            return true;
        }
        if capture { words.push("--version"); }
        else {
            words.push("-O3"); words.push("--all-features"); words.push("--disable-gc"); words.push("--debuginfo");
            words.push(input[..]); words.push("-o"); words.push(output[..]);
            if id == 2 {
                words.push("--input-source-map"); words.push(source[..]);
                words.push("--output-source-map"); words.push(dest[..]);
                words.push("--output-source-map-url"); words.push("pen-optimized.map");
            }
        }
    } else if op == "show" || op == "recipe" {
        if !find_tool("just",program) { launch_status(failed); return true; }
        cwd.clear(); cwd.append(field_bytes(data,c));
        let name = field_bytes(data,c);
        if name.len == 0 || name[0] == '-' { return false; }
        if capture { words.push("--show"); }
        words.push(name);
    } else if op == "cargo" {
        if dev_host.command[..] != "tool" { return false; }
        if !find_tool("cargo",program) { launch_status(127); return true; }
        cwd.clear(); cwd.append(field_bytes(data,c));
        let manifest = field_bytes(data,c);
        let bin = field_bytes(data,c);
        let count = field_int(data,c);
        if !c.ok || count > data.len || !starts_with(manifest,str(cwd,"/")) { return false; }
        words.push("run"); words.push("--quiet"); words.push("--locked");
        words.push("--manifest-path"); words.push(manifest);
        words.push("--bin"); words.push(bin); words.push("--");
        for _ in count { words.push(field_bytes(data,c)); }
    } else if op == "steamcmd" || op == "butler" {
        if dev_host.command[..] != "build" { return false; }
        let steam = op == "steamcmd";
        if (steam && id != 5) || (!steam && id != 4 && id != 6) { return false; }
        var available: u8[>..] = [];
        if !host_env(if steam { "STEAM_BUILD_USER" } else { "BUTLER_API_KEY" },available) || available.len == 0 ||
           !program_path(op,if steam { "PEN_STEAMCMD" } else { "PEN_BUTLER" },program) {
            launch_status(1); return true;
        }
        for _ in id { words.push(field_bytes(data,c)); }
    } else { return false; }
    if !c.ok || c.pos != data.len || cwd.len == 0 { return false; }
    let file = if capture { str(dev_host.work,"/capture") } else { str("") };
    let code = checkout_command(cwd,program,words,file,op=="cargo",op!="recipe");
    if capture && code == 0 {
        var bytes: u8[>..] = [];
        if read_file(file,bytes) { launch_payload(bytes); return true; }
    }
    launch_status(if capture { failed } else { code });
    return true;
}

fn package_bytes(data: const u8[:], c: RequestCursor&, list: bool) -> bool {
    let path = field_bytes(data,c);
    var bytes: u8[>..] = [];
    var ok = false;
    if list {
        if dev_host.command[..] != "push" { return false; }
        ok = c.ok && path.len > 0 && dev_walk(path,"package-list","",0,bytes);
    } else {
        let n = field_int(data,c);
        if c.ok && n < 0x80000000000 && tool_stat(path).kind == 1 {
            ok = read_file(path,n*1048576,1048576,bytes) >= 0;
        }
    }
    if !c.ok || c.pos != data.len { return false; }
    if ok { launch_payload(bytes); } else { launch_status(LAUNCH_TIMEOUT); }
    return true;
}

// A serve request may only name an installation. The local interpreter
// owns the command line, so a package cannot select a native executable,
// a compiled guest, a plugin, or a working directory for its launch.
struct Installation {
    target: Sha256Digest,
    process: Connection,
}
root struct ReceivedPlayers { active: Installation[>..] = [] }
var received = ReceivedPlayers {};

fn retire_players(target: const u8[:]) {
    let key = sha256_bytes(target);
    var i = 0;
    while i < received.active.len {
        let player = received.active[i];
        if tool_wait(player.process,0) >= 0 {
            program_close(player.process);
        } else if target.len == 0 || player.target.bytes[..] == key.bytes[..] {
            tool_kill(player.process);
            let _ = program_wait(player.process);
        } else { i += 1; continue; }
        let last = received.active.pop();
        if i < received.active.len { received.active[i] = last; }
    }
}

fn play_installation(op: const u8[:], target: const u8[:]) -> bool {
    if dev_host.command[..] != "serve" || target.len == 0 { return false; }
    retire_players(target);
    if op == "player-stop" { return true; }
    let exe = str(dev_host.dir,"player",PROGRAM_SUFFIX);
    if !file_exists(exe) || file_exists(str(dev_host.dir,"module.sha256")) { return false; }
    let game = str(target,if op == "player-bundle" { "/game" } else { "" });
    if !file_exists(str(game,"/game.wasm")) || !file_exists(str(game,"/assets/catalog.json")) { return false; }
    let saves = str(target,"/data");
    let args: const u8[:][5] = ["--game",game[..],"--data",saves[..],"--headless"];
    let count = if interactive_player() { 4 } else { 5 };
    // These settings apply for the lifetime of the dedicated receiver.
    if !program_variable("PEN_STEAM","0",true) || !program_variable("PEN_REPORTS","off",true) ||
       !program_variable("PEN_KERNEL_WORKERS","0",true) { return false; }
    var child = Connection {};
    if !program_spawn(child,exe,args[..count],dev_host.dir,"",false,true) { return false; }
    received.active.push(Installation { target: sha256_bytes(target), process: child });
    return true;
}
