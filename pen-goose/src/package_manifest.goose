// A package version is the SHA-256 digest of a canonical sorted list of
// names, content digests, lengths and executable bits (game/files.json).
import std;
import os;
import json;
import json_parse;
import protocol;
import text_util;
import launcher;
import assets;
import asset_cache;
import sha256;
import binary_copy;

const PACKAGE_LIST: const u8[:] = "game/files.json";

struct VersionEntry {
    name: StrSpan,
    digest: StrSpan,
    size: i64,
    executable: bool,
}

root struct PackageVersion {
    source: u8[>..] = [],
    stored: bool = false,
    game: u8[>..] = [],
    version: u8[>..] = [],
    pool: u8[>..] = [],
    files: VersionEntry[>..] = [],
}

fn patch_error(reason: const u8[:]) -> bool {
    write_stderr(str("package: ",reason,"\n"));
    return false;
}

fn entry_text(pool: const u8[:], span: StrSpan) -> const u8[:] {
    return pool[span.start..span.start+span.len];
}

fn version_entry(files: VersionEntry[>..]&, pool: u8[>..]&, name: const u8[:], digest: const u8[:],
                 size: i64, executable: bool) {
    files.push(VersionEntry { StrSpan {pool.len,name.len}, StrSpan {pool.len+name.len,digest.len}, size,executable });
    pool.append(name);
    pool.append(digest);
}

fn version_digest(files: const VersionEntry[:], pool: const u8[:]) -> u8[>..] {
    var text = str("pen package 1\n");
    for file in files {
        format(text,entry_text(pool,file.name)," ",entry_text(pool,file.digest)," ",file.size,
               if file.executable { " 1\n" } else { " 0\n" });
    }
    let digest = asset_digest(text);
    return digest;
}

fn encode_manifest(game: const u8[:], version: const u8[:], files: const VersionEntry[:],
                   pool: const u8[:], out: u8[>..]&) {
    out.append("{\"game\":");
    json::format_string(out,game);
    format(out,",\"version\":\"",version,"\",\"files\":[");
    for file,i in files {
        if i > 0 { out.push(','); }
        out.append("{\"path\":");
        json::format_string(out,entry_text(pool,file.name));
        format(out,",\"digest\":\"",entry_text(pool,file.digest),"\",\"size\":",file.size);
        if file.executable { out.append(",\"executable\":true"); }
        out.push('}');
    }
    out.append("]}");
}

fn version_record(store: const u8[:], version: const u8[:]) -> u8[>..] {
    let path = str(store,"/records/packages/",version,".json");
    return path;
}

// The portable CLI already has a native Goose file service. Send the
// paths once so large binaries stay out of Wasm memory. Only the digest
// of the bytes actually staged comes back to the manifest writer.
fn stage_binary(native_copy: bool, source: const u8[:], dest: const u8[:], size: i64,
                archive: bool, marker: const u8[:], digest: u8[>..]&) -> bool {
    if !native_copy || archive { return copy_versioned(source,dest,size,archive,marker,digest); }
    child_request("package-copy",1,1);
    pipe_field(source);
    pipe_field(dest);
    pipe_field(str(size));
    pipe_field(marker);
    return child_reply() == 64 && child_payload(digest,64);
}

fn record_package(dir: const u8[:], game: const u8[:], store: const u8[:],
                  files: VersionEntry[>..]&, pool: const u8[:], native_copy: bool) -> bool {
    sort(files) { a,b => compare(entry_text(pool,a.name),entry_text(pool,b.name)) < 0 };
    let version = version_digest(files,pool);
    var manifest: u8[>..] = [];
    encode_manifest(game,version,files,pool,manifest);
    // Mac apps keep game resources under Contents. The patch manifest
    // remains at the package root, alongside the entire app.
    if !ensure_directory(str(dir,"/game")) || !write_file_atomic(str(dir,"/",PACKAGE_LIST),manifest) {
        return patch_error("cannot record package");
    }
    if store.len > 0 {
        for file in files {
            let path = object_path(store,entry_text(pool,file.digest));
            if file_exists(path) { continue; }
            let source = str(dir,"/",entry_text(pool,file.name));
            if file.size > 4194304 {
                let pending = str(path,".tmp-",random_seed());
                var digest: u8[>..] = [];
                if !ensure_directory(path_dir(path)) ||
                   !stage_binary(native_copy,source,pending,file.size,false,"",digest) ||
                   digest[..] != entry_text(pool,file.digest) || !rename_file(pending,path) {
                    let _ = delete_file(pending);
                    return patch_error(str("cannot store object ",path));
                }
            } else {
                var data: u8[>..] = [];
                if !read_file(source,data) || !ensure_directory(path_dir(path)) || !write_file_atomic(path,data) {
                    return patch_error(str("cannot store object ",path));
                }
            }
        }
        let record = version_record(store,version);
        if !ensure_directory(path_dir(record)) || !write_file_atomic(record,manifest) {
            return patch_error("cannot record package version");
        }
    }
    write_stderr(str("package version ",version,"\n"));
    return true;
}

fn read_version(v: PackageVersion&, root: json::Node?) -> bool {
    let game,g = json::as_string(json::member(root,"game"));
    let digest,d = json::as_string(json::member(root,"version"));
    let list = json::member(root,"files");
    if !g || !d || !valid_digest(digest) || !list || !json_is_arr(list) { return patch_error("invalid manifest"); }
    v.game.append(game);
    v.version.append(digest);
    var item = list.first;
    while item {
        let path,p = json::as_string(json::member(item,"path"));
        let hash,h = json::as_string(json::member(item,"digest"));
        let size,s = json::as_i64(json::member(item,"size"));
        let flag = json::member(item,"executable");
        let exec,x = json::as_bool(flag);
        if !p || !safe_relative(path) || path == PACKAGE_LIST || !h || !valid_digest(hash) ||
           !s || size < 0 || (flag && !x) ||
           (v.files.len > 0 && compare(entry_text(v.pool,v.files[v.files.len-1].name),path) >= 0) {
            return patch_error("invalid or unsorted file list");
        }
        version_entry(v.files,v.pool,path,hash,size,x && exec);
        item .= item.next;
    }
    if version_digest(v.files,v.pool) != digest { return patch_error("version does not match files"); }
    return true;
}

fn open_version(v: PackageVersion&, source: const u8[:], store: const u8[:]) -> bool {
    var path: u8[>..] = [];
    var key: u8[>..] = [];
    if is_dir(source) {
        if !resolve_path(source,v.source) { return patch_error("invalid package directory"); }
        path_join(v.source,PACKAGE_LIST,path);
    } else {
        var list: u8[>..] = [];
        if source.len == 0 || store.len == 0 || !list_dir(str(store,"/records/packages"),list) {
            return patch_error(str("no package or store for ",source));
        }
        for file in split(list,'\n') {
            if file.len != 69 || !ends_with(file,".json") || !valid_digest(file[..64]) ||
               !starts_with(file[..64],source) { continue; }
            if key.len > 0 { return patch_error("ambiguous package version"); }
            key.append(file[..64]);
        }
        if key.len == 0 { return patch_error("unknown package version"); }
        v.source.append(store);
        v.stored = true;
        path.append(version_record(store,key));
    }
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return patch_error(str("cannot read ",path)); }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,nodes,decoded);
    return read_version(v,root) && (!v.stored || v.version[..] == key[..]);
}

fn entry_index(v: const PackageVersion&, name: const u8[:]) -> i64 {
    var lo: i64 = 0;
    var hi = v.files.len;
    while lo < hi {
        let mid = lo+(hi-lo)/2;
        let cmp = compare(entry_text(v.pool,v.files[mid].name),name);
        if cmp < 0 { lo = mid+1; } else if cmp == 0 { return mid; } else { hi = mid; }
    }
    return -1;
}

fn entry_path(v: const PackageVersion&, i: i64) -> u8[>..] {
    let file = v.files[i];
    var path: u8[>..] = [];
    if v.stored { path.append(object_path(v.source,entry_text(v.pool,file.digest))); }
    else { format(path,v.source,"/",entry_text(v.pool,file.name)); }
    return path;
}
