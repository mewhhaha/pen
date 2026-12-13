// The bundled AOT host supplies file contents but no directory timestamps.
// Request metadata in one pass. Keep filtering, hashing and scheduling in Goose.
import std;
import os;
import protocol;
import launcher;
import globs;
import text_util;

struct FileEntry {
    path: StrSpan,
    stamp: StrSpan,
    size: i64,
    modified: i64,
}

root struct FileList {
    raw: u8[>..] = [],
    entries: FileEntry[>..] = [],
    stopped: bool = false,
}

fn stat_field(files: const FileList&, span: StrSpan) -> const u8[:] {
    return files.raw[span.start..span.start+span.len];
}

fn stat_name(files: const FileList&, i: i64) -> const u8[:] {
    return stat_field(files,files.entries[i].path);
}

fn collect_stats(roots: const PathSet&, files: FileList&) -> bool {
    files.raw.clear();
    files.entries.clear();
    child_request("metadata",1,1);
    pipe_field(str(roots.names.len));
    for _,i in roots.names { pipe_field(file_key(roots,i)); }
    let bytes = child_reply();
    files.stopped = bytes == CHILD_TIMEOUT;
    if files.stopped { return true; }
    return bytes >= 0 && child_payload(files.raw,bytes);
}

// Each record has four space-separated metadata fields and the entire
// absolute file name up to a NUL. File names may themselves contain spaces.
fn index_stats(files: FileList&, root: const u8[:], globs: const PathSet&) -> bool {
    let raw = files.raw[..];
    var start: i64 = 0;
    var sep: i64[4] = [0;4];
    var count: i64 = 0;
    for c,i in raw {
        if c == ' ' && count < 4 { sep[count] = i; count += 1; }
        if c != 0 { continue; }
        if count != 4 { return false; }
        let name = sep[3]+1;
        if name+root.len+1 < i && raw[name..name+root.len] == root && raw[name+root.len] == '/' {
            let at = name+root.len+1;
            let file = raw[at..i];
            if safe_relative(file) && !pipeline_temporary(file) && (globs.names.len == 0 || any_glob(globs,file)) {
                let size,ok = parse_int(raw[start..sep[0]]);
                var end = sep[0]+1;
                while end < sep[1] && raw[end] != '.' { end += 1; }
                let time,valid = parse_int(raw[sep[0]+1..end]);
                if !ok || !valid { return false; }
                files.entries.push(FileEntry {StrSpan {at,i-at},StrSpan {start,name-start},size,time});
            }
        }
        count = 0;
        start = i+1;
    }
    sort(files.entries) { x,y =>
        compare(raw[x.path.start..x.path.start+x.path.len],raw[y.path.start..y.path.start+y.path.len]) < 0
    };
    return start == raw.len;
}
