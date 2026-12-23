// Shared process transport for bare reactors and composed WIT plugins.
// Both paths resolve the program name against the current checkout and
// pass a copied environment and argument vector to the same launcher.
import std;
import dev_log;
import os;
import assets;
import json;
import json_parse;
import protocol;
import text_util;
import packed_program;
import launcher;

struct PluginChild {
    alive: bool = true,
    input_closed: bool = false,
}

// Per-invocation state for the checkout’s language plugin.
root struct Compiler {
    enabled: bool = false,
    watch: bool = false,
    check_devtools: bool = false,
    tools_only: bool = false,
    last_build: BuildReport = BuildReport {},
    game_build: BuildReport = BuildReport {},
    tools_build: BuildReport = BuildReport {},
    children: PluginChild[>..] = [],
    first_child: i64 = 0,
    squid_hints: bool = false,
    root_dir: u8[>..] = [],
    entry: u8[>..] = [],
    cache: u8[>..] = [],
    grants: u8[>..] = [],
    roots: StrSpan[>..] = [],
    root_paths: u8[>..] = [],
    timeout: i64 = 0,
    session: u64 = 0,
    has_session: bool = false,
}

var compiler = Compiler {};

fn plugin_message(msg: const u8[:],error: bool) {
    write_stderr(msg);
    write_stderr("\n");
    log_keep(process_log,1.0,msg,error);
}

fn plugin_cache_path(name: const u8[:], out: u8[>..]&) {
    var base: u8[>..] = [];
    if !env("XDG_CACHE_HOME",base) || path_root(base) == 0 {
        base.clear();
        if env("HOME",base) && path_root(base) > 0 { base.append("/.cache"); }
        else { base.clear(); base.append("/var/tmp"); }
    }
    path_join(base,str("pen/plugins/",name),out);
}

fn spawn_program(name: const u8[:], vars: const u8[:], count: i64,
                 args: const u8[:], argc: i64, err: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = parse_json(compiler.grants,nodes,decoded);
    let program, granted = json::as_string(json::member(json::member(root,"run"),name));
    if !granted || program.len == 0 || contains(program,0) {
        format(err,"pen.json lets this plugin run no program named ",name);
        return true;
    }
    var exe: u8[>..] = [];
    if path_root(program) > 0 { exe.append(program); }
    else { path_join(compiler.root_dir,program,exe); }
    var digest: u8[>..] = [];
    if ends_with(exe,".gz") && !unpack_program(exe,digest) {
        format(err,"cannot unpack granted program ",program);
        return true;
    }
    var marker: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",marker) || marker[..] != "1" {
        err.append("process requires the pen launcher");
        return true;
    }
    child_request(if digest.len == 0 { "spawn" } else { "spawn-packed" },compiler.children.len+1,compiler.timeout*1000);
    if digest.len > 0 { pipe_field(digest); }
    pipe_field(compiler.root_dir);
    pipe_field(str(argc+count+1));
    pipe_field(str(count));
    write_stdout(vars);
    pipe_field(exe);
    write_stdout(args);
    let status = child_reply();
    if status < 0 { return false; }
    if status != 0 { format(err,"cannot start granted program ",program); return true; }
    compiler.children.push(PluginChild {});
    return true;
}

fn child_signal(id: i64, ms: i64, op: const u8[:]) {
    if op == "drop" { compiler.children[id-1].alive = false; }
    if op == "close" { compiler.children[id-1].input_closed = true; }
    child_request(op,id,ms);
    flush_stdout();
}

fn child_send(id: i64, ms: i64, data: const u8[:]) -> i64 {
    // Closing stdin leaves the handle usable for output and exit status.
    // Reject even empty writes without sending data to a closed pipe.
    if compiler.children[id-1].input_closed { return 2; }
    child_request("write",id,ms);
    pipe_field(str(data.len));
    if data.len > 0 { write_stdout(data); }
    return child_reply();
}

fn child_write_error(status: i64) -> const u8[:] {
    return if status == 2 { "its input is closed" } else { "compiler input closed or timed out" };
}

fn child_receive(id: i64, ms: i64, n: i64, bytes: u8[>..]&) -> i64 {
    child_request("read",id,ms);
    pipe_field(str(n));
    let size = child_reply();
    if size == 0 || size == CHILD_TIMEOUT { return size; }
    if size < 0 || size > n || !child_payload(bytes,size) { return -1; }
    return size;
}

fn child_tail(id: i64, remaining: i64, text: u8[>..]&) -> bool {
    child_request("tail",id,remaining);
    let size = child_reply();
    if size < 0 || size > 65536 { return false; }
    var bytes: u8[>..] = [];
    if !child_payload(bytes,size) { return false; }
    // Child stderr is an arbitrary byte stream. The WIT result must
    // be text, even when truncation cut through a multi-byte character.
    each_utf8(bytes) { push_utf8(text,it); }
    var first = max(0,text.len-65536);
    while first < text.len && (text[first] & 192) == 128 { first += 1; }
    if first != 0 {
        for i in text.len-first { text[i] = text[i+first]; }
        text.resize(text.len-first,0);
    }
    return true;
}

fn readable_path(input: const u8[:], path: u8[>..]&) -> bool {
    if path_root(input) == 0 || !resolve_path(input,path) { return false; }
    if within_root(path,compiler.root_dir) { return true; }
    for span in compiler.roots {
        if within_root(path,compiler.root_paths[span.start..span.start+span.len]) { return true; }
    }
    return false;
}
