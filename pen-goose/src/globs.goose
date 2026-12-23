// Match pipeline.json paths in the checkout. A single * or ? only
// matches bytes in a name. A ** component can consume zero directories.
import std;
import os;
import protocol;
import launcher;
import text_util;

root struct PathSet {
    pool: u8[>..] = [],
    names: StrSpan[>..] = [],
}

fn file_key(paths: const PathSet&, i: i64) -> const u8[:] {
    let span = paths.names[i];
    return paths.pool[span.start..span.start+span.len];
}

fn add_path(paths: PathSet&, key: const u8[:]) {
    paths.names.push(StrSpan {paths.pool.len,key.len});
    paths.pool.append(key);
}

fn sort_paths(paths: PathSet&) {
    let bytes = paths.pool[..];
    sort(paths.names) { x,y => compare(bytes[x.start..x.start+x.len],bytes[y.start..y.start+y.len]) < 0 };
    var n: i64 = 0;
    for i in paths.names.len {
        if n == 0 || file_key(paths,n-1) != file_key(paths,i) {
            paths.names[n] = paths.names[i];
            n += 1;
        }
    }
    paths.names.resize(n,StrSpan {0,0});
}

fn has_path(paths: const PathSet&, value: const u8[:]) -> bool {
    for _,i in paths.names { if file_key(paths,i) == value { return true; } }
    return false;
}

fn glob_name(pattern: const u8[:], name: const u8[:]) -> bool {
    var p: i64 = 0;
    var n: i64 = 0;
    var star: i64 = -1;
    var retry: i64 = 0;
    while n < name.len {
        if p < pattern.len && pattern[p] == '*' {
            p += 1;
            star = p;
            retry = n;
        } else if p < pattern.len && (pattern[p] == '?' || name[n] == pattern[p]) {
            n += 1;
            p += 1;
        } else if star >= 0 {
            retry += 1;
            n = retry;
            p = star;
        } else { return false; }
    }
    while p < pattern.len && pattern[p] == '*' { p += 1; }
    return p == pattern.len;
}

fn component_end(path: const u8[:], at: i64) -> i64 {
    var i = at;
    while i < path.len && path[i] != '/' { i += 1; }
    return i;
}

fn glob_matches(pattern: const u8[:], path: const u8[:]) -> bool {
    var p: i64 = 0;
    var n: i64 = 0;
    var star: i64 = -1;
    var retry: i64 = 0;
    while n < path.len {
        let end = component_end(pattern,p);
        let last = component_end(path,n);
        if p < pattern.len && pattern[p..end] == "**" {
            p = end+1;
            star = p;
            retry = n;
        } else if p < pattern.len && glob_name(pattern[p..end],path[n..last]) {
            n = last+1;
            p = end+1;
        } else if star >= 0 {
            retry = component_end(path,retry)+1;
            n = retry;
            p = star;
        } else { return false; }
    }
    while p < pattern.len {
        let end = component_end(pattern,p);
        if pattern[p..end] != "**" { return false; }
        p = end+1;
    }
    return true;
}

fn any_glob(globs: const PathSet&, path: const u8[:]) -> bool {
    for _,i in globs.names { if glob_matches(file_key(globs,i),path) { return true; } }
    return false;
}

fn literal_path(pattern: const u8[:]) -> bool {
    return !contains(pattern,'?') && !contains(pattern,'*');
}

fn pipeline_temporary(name: const u8[:]) -> bool {
    for part in split(name,'/') {
        if part.len == 0 || part[0] == '.' || part == "__pycache__" { return true; }
    }
    return ends_with(name,"~") || ends_with(name,".tmp") || ends_with(name,".swp") ||
           ends_with(name,".pyc") || ends_with(name,".blend1") || ends_with(name,".part");
}

// Watch the deepest literal directory for each glob. A wildcard in only
// the last component doesn't require traversing an entire source tree.
fn glob_roots(globs: const PathSet&, dirs: PathSet&, descend: bool[>..]&) {
    for _,i in globs.names {
        let glob = file_key(globs,i);
        var at: i64 = 0;
        var end = component_end(glob,at);
        while end < glob.len && literal_path(glob[at..end]) {
            at = end+1;
            end = component_end(glob,at);
        }
        let dir = glob[..max(0,at-1)];
        let deep = end < glob.len || glob[at..end] == "**";
        var found = false;
        for _,j in dirs.names {
            if file_key(dirs,j) == dir {
                if deep { descend[j] = true; }
                found = true;
                break;
            }
        }
        if !found { add_path(dirs,dir); descend.push(deep); }
    }
}

fn walk_globs(root: const u8[:], globs: const PathSet&, paths: PathSet&) {
    var dirs = PathSet {};
    var descend: bool[>..] = [];
    glob_roots(globs,dirs,descend);
    let initial = dirs.names.len;
    var i: i64 = 0;
    while i < dirs.names.len {
        let dir = str(file_key(dirs,i));
        let deep = descend[i];
        i += 1;
        if dir.len > 0 && pipeline_temporary(dir) { continue; }
        if i <= initial {
            var covered = false;
            for j in initial {
                if !descend[j] || j+1 == i { continue; }
                let other = file_key(dirs,j);
                if other.len == 0 || within_root(dir,other) { covered = true; break; }
            }
            if covered { continue; }
        }
        var full = str(root);
        if dir.len > 0 { format(full,"/",dir); }
        var canonical: u8[>..] = [];
        if !resolve_path(full,canonical) || canonical[..] != full[..] { continue; }
        var entries: u8[>..] = [];
        if !list_dir(full,entries) { continue; }
        for item in split(entries,'\n') {
            if item.len == 0 || item[0] == '.' || item == "__pycache__" || contains(item,'/') { continue; }
            var key = str(dir);
            if dir.len > 0 { key.push('/'); }
            key.append(item);
            if !safe_relative(key) { continue; }
            let want = !pipeline_temporary(item) && any_glob(globs,key);
            if !want && !deep { continue; }
            let path = str(full,"/",item);
            if deep && is_dir(path) {
                add_path(dirs,key);
                descend.push(true);
            } else if want && file_exists(path) {
                var real: u8[>..] = [];
                if resolve_path(path,real) && real[..] == path[..] { add_path(paths,key); }
            }
        }
    }
    sort_paths(paths);
}
