// Filesystem and child process protocol shared by developer tools and the updater.
import std;
import os;
import assets;
import text_util;

// Bundled goosew host import, provided by the pinned wtime-aot runtime.
extern fn gs_os_realpath(path: const u8[:], out: u8[:]) -> i64 = "gs_os_realpath";

fn pipe_field(s: const u8[:]) {
    write_stdout(s);
    let zero: u8[1] = [0];
    write_stdout(zero);
}

// The launcher multiplexes a separate input and output for each child.
// End the command stream before writing ordinary CLI output.
fn finish_launch() {
    var marker: u8[>..] = [];
    if env("PEN_LAUNCH_PIPE",marker) && marker[..] == "1" {
        pipe_field("");
        flush_stdout();
    }
}

fn child_request(op: const u8[:], handle: i64, ms: i64) {
    pipe_field(op);
    pipe_field(str(handle));
    pipe_field(str(max(ms,1)));
}

// Every reply begins with nine ASCII digits. Data follows only for
// successful reads and diagnostic tails.
const CHILD_TIMEOUT: i64 = 999999999;

fn child_payload(bytes: u8[>..]&, size: i64) -> bool {
    while bytes.len < size {
        let start = bytes.len;
        if !read_stdin(bytes,size-start) || bytes.len == start { return false; }
    }
    return bytes.len == size;
}

fn child_reply() -> i64 {
    flush_stdout();
    var code: u8[>..] = [];
    if !child_payload(code,9) { return -1; }
    let value,ok = parse_int(code);
    return if ok { value } else { -1 };
}

// The bundled host rejects ".." components. Resolve the existing directory
// before each parent step, so a failed lookup never becomes an implicit grant.
fn resolve_path(input: const u8[:], path: u8[>..]&) -> bool {
    if input.len == 0 || input.len >= 4096 || contains(input,0) { return false; }
    var buf: u8[4096] = [0;4096];
    var pending: u8[>..] = [];
    let prefix = path_root(input);
    if prefix > 0 { pending.append(input[..prefix]); } else { pending.push('.'); }
    var first = prefix;
    for i in prefix..input.len+1 {
        if i < input.len && input[i] != '/' { continue; }
        let part = input[first..i];
        first = i+1;
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            let n = gs_os_realpath(pending,buf[..]);
            if n <= 0 || n >= buf.len || !is_dir(buf[..n]) { return false; }
            pending.clear();
            pending.append(path_dir(buf[..n]));
        } else {
            if pending[pending.len-1] != '/' { pending.push('/'); }
            pending.append(part);
        }
    }
    let n = gs_os_realpath(pending,buf[..]);
    if n <= 0 || n >= buf.len || path_root(buf[..n]) == 0 { return false; }
    path.append(buf[..n]);
    return true;
}

fn within_root(path: const u8[:], root: const u8[:]) -> bool {
    return path == root || (starts_with(path,root) && ((root.len > 0 && root[root.len-1] == '/') || path[root.len] == '/'));
}
