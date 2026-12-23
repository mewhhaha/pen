// On-disk format shared with Pen's content-addressed asset store. Each
// step record is published only after all of its output objects are present.
import std;
import os;
import json;
import json_parse;
import globs;
import pipeline_graph;
import sha256;
import assets;
import file_stats;
import staging;
import launcher;
import protocol;
import text_util;

fn platform_cache_root(out: u8[>..]&) -> bool {
    if !env("XDG_CACHE_HOME",out) || path_root(out) == 0 {
        out.clear();
        if !env("HOME",out) || path_root(out) == 0 { return false; }
        out.append("/.cache");
    }
    while out.len > 0 && out[out.len-1] == '/' { out.resize(out.len-1,0); }
    out.append("/pen");
    return true;
}

fn default_asset_cache(out: u8[>..]&) -> bool {
    if env("PEN_ASSET_CACHE",out) && out.len > 0 { return true; }
    out.clear();
    if !platform_cache_root(out) { return pipeline_error("pass --cache DIR to select an asset cache"); }
    out.append("/assets");
    return true;
}

fn deleted_size(message: u8[>..]&, bytes: i64) {
    format_flt(message,(bytes as f64)/1000000.0,1);
    message.append(" MB");
}

// Only delete the platform cache categories maintained by Pen. Keep the
// root, unrelated directories, checkout builds and custom asset stores.
fn clean_platform_caches() -> i64 {
    var base: u8[>..] = [];
    if !platform_cache_root(base) { write_stderr("no platform cache directory\n"); return 1; }
    var freed: i64 = 0;
    let names: const u8[:][10] = ["wasm","components","programs","plugins","pipelines","meshlets",
                                  "assets","tmp","wtime-aot","web-hosts"];
    for name in names {
        let path = str(base,"/",name);
        if !is_dir(path) && !file_exists(path) { continue; }
        var actual: u8[>..] = [];
        if !resolve_path(path,actual) || actual[..] != path[..] || !is_dir(path) {
            write_stderr(str("expected a cache directory at ",path,"\n")); return 1;
        }
        var sizes: u8[>..] = [];
        child_request("sizes",1,1);
        pipe_field(path);
        let count = child_reply();
        if count < 0 || count == CHILD_TIMEOUT || !child_payload(sizes,count) { return 1; }
        var bytes: i64 = 0;
        for value in split(sizes,'\n') {
            if value.len == 0 { continue; }
            let n,ok = parse_int(value);
            if !ok || n < 0 { return 1; }
            bytes += n;
        }
        if !discard_output(path) { write_stderr(str("could not delete ",path,"\n")); return 1; }
        freed += bytes;
        var line = str("deleted ",path," (");
        deleted_size(line,bytes);
        write_stderr(str(line,")\n"));
    }
    var summary = str("pen clean: ");
    deleted_size(summary,freed);
    write_stderr(str(summary," freed\n"));
    return 0;
}

fn asset_digest(data: const u8[:]) -> u8[>..] {
    var hash: u8[>..] = [];
    let digest = sha256_bytes(data);
    append_sha256_hex(hash,digest);
    return hash;
}

fn valid_digest(text: const u8[:]) -> bool {
    if text.len != 64 { return false; }
    for c in text { if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) { return false; } }
    return true;
}

fn object_path(cache: const u8[:], hash: const u8[:]) -> u8[>..] {
    let path = str(cache,"/objects/",hash[..2],"/",hash);
    return path;
}

fn step_record(cache: const u8[:], key: const u8[:]) -> u8[>..] {
    let path = str(cache,"/records/steps/",key,".json");
    return path;
}

fn record_step(g: const AssetPipeline&, step: AssetStep, root: const u8[:], cache: const u8[:],
               key: const u8[:], seconds: f64) -> bool {
    var paths = PathSet {};
    step_files(g,root,step.outputs,paths);
    let name = step_string(g,step.name);
    if paths.names.len == 0 { return pipeline_error(str("step ",name," wrote nothing matching its outputs")); }
    var record = str("{\"step\":");
    json::format_string(record,name);
    record.append(",\"seconds\":");
    json::format_number(record,seconds);
    record.append(",\"outputs\":[");
    for _,i in paths.names {
        let path = file_key(paths,i);
        var data: u8[>..] = [];
        if !read_file(str(root,"/",path),data) { return pipeline_error(str("cannot read output ",path)); }
        let hash = asset_digest(data);
        let object = object_path(cache,hash);
        if !file_exists(object) && (!ensure_directory(path_dir(object)) || !write_file_atomic(object,data)) {
            return pipeline_error(str("cannot store ",path));
        }
        if i > 0 { record.push(','); }
        record.append("{\"path\":");
        json::format_string(record,path);
        format(record,",\"digest\":\"",hash,"\",\"size\":",data.len,"}");
    }
    record.append("]}");
    return write_file_atomic(step_record(cache,key),record) || pipeline_error("cannot publish cache record");
}

// A cache may be shared by checkouts. Never restore an unrelated file,
// follow a redirected output directory or trust an object's name alone.
fn restore_output(cache: const u8[:], path: const u8[:], hash: const u8[:], size: i64) -> bool {
    let dir = path_dir(path);
    var actual: u8[>..] = [];
    if !destination_path(dir,actual) || actual[..] != dir { return pipeline_error(str("invalid output directory ",dir)); }
    var baked: u8[>..] = [];
    if !read_file(object_path(cache,hash),baked) || baked.len != size || asset_digest(baked)[..] != hash {
        return pipeline_error(str("missing or damaged object ",hash));
    }
    return (ensure_directory(dir) && write_file_atomic(path,baked)) || pipeline_error(str("cannot restore ",path));
}

fn check_record(g: const AssetPipeline&, pos: i64, root: const u8[:], cache: const u8[:],
                key: const u8[:], check: bool, changed: PathSet&) -> bool {
    let step = g.steps[g.order[pos]];
    let file = step_record(cache,key);
    var raw: u8[>..] = [];
    if !read_file(file,raw) { return pipeline_error(str("cannot read ",file)); }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record,_ = parse_json(raw,doc,decoded);
    let name,ok = json::as_string(json::member(record,"step"));
    let outputs = json::member(record,"outputs");
    if !ok || name != step_string(g,step.name) || !outputs || !json_is_arr(outputs) || !outputs.first {
        return pipeline_error(str("bad step record ",file));
    }
    child_request("touch",1,1);
    pipe_field(file);
    let _ = child_reply();
    var item .= outputs.first;
    while item {
        let path,has_path = json::as_string(json::member(item,"path"));
        let hash,has_hash = json::as_string(json::member(item,"digest"));
        let size,has_size = json::as_i64(json::member(item,"size"));
        if !has_path || !safe_relative(path) || pipeline_temporary(path) || !step_matches(g,step.outputs,path) ||
           !has_hash || !valid_digest(hash) || !has_size || size < 0 {
            return pipeline_error(str("bad output in ",file));
        }
        if !later_output(g,pos,path) {
            let full = str(root,"/",path);
            var contents: u8[>..] = [];
            if !read_file(full,contents) || contents.len != size || asset_digest(contents)[..] != hash {
                add_path(changed,path);
                if !check && !restore_output(cache,full,hash,size) { return false; }
            }
        }
        item .= item.next;
    }
    return true;
}

// A check does not execute recipes or restore files. Share one read of
// each source across the steps of that check. A mutating build always
// hashes the live file, including the second lookup after a recipe runs.
root struct SourceDigests {
    reuse: bool = false,
    names: u8[>..] = [],
    paths: StrSpan[>..] = [],
    hashes: Sha256Digest[>..] = [],
}

fn append_source(h: SourceDigests&, root: const u8[:], name: const u8[:], text: u8[>..]&) -> bool {
    if h.reuse {
        for span,i in h.paths {
            if name == h.names[span.start..span.start+span.len] {
                append_sha256_hex(text,h.hashes[i]);
                return true;
            }
        }
    }
    var data: u8[>..] = [];
    if !read_file(str(root,"/",name),data) { return pipeline_error(str("cannot read source ",name)); }
    let digest = sha256_bytes(data);
    if h.reuse {
        h.paths.push(StrSpan {h.names.len,name.len});
        h.names.append(name);
        h.hashes.push(digest);
    }
    append_sha256_hex(text,digest);
    return true;
}

fn source_fingerprints(g: const AssetPipeline&, step: AssetStep, root: const u8[:],
                       h: SourceDigests&, text: u8[>..]&) -> bool {
    var inputs = PathSet {};
    step_files(g,root,step.sources,inputs);
    for _,i in inputs.names {
        let name = file_key(inputs,i);
        format(text,"source ",name," ");
        if !append_source(h,root,name,text) { return false; }
        text.push('\n');
    }
    return true;
}

fn recipe_key(g: const AssetPipeline&, step: AssetStep, root: const u8[:], h: SourceDigests&, key: u8[>..]&) -> bool {
    let name = step_string(g,step.name);
    var text = str("pen asset step 1\nname ",name,"\n");
    if step.atlas { format(text,"builtin atlas 1\noptions ",step_string(g,step.options),"\n"); }
    else {
        child_request("show",1,1);
        pipe_field(root);
        pipe_field(name);
        let bytes = child_reply();
        var recipe: u8[>..] = [];
        if bytes < 0 || bytes >= CHILD_TIMEOUT || !child_payload(recipe,bytes) {
            return pipeline_error(str("the Justfile has no recipe ",name));
        }
        format(text,"recipe ",recipe,"\n");
    }
    for span in g.items[step.outputs.start..step.outputs.start+step.outputs.len] {
        format(text,"output ",step_string(g,span),"\n");
    }
    if !source_fingerprints(g,step,root,h,text) { return false; }
    key.clear();
    key.append(asset_digest(text));
    return true;
}

struct StoredObject {
    file: i64,
    users: i64,
}

struct StepUse {
    file: i64,
    when: i64,
    refs: StrSpan,
}

fn stored_object(files: const FileList&, objects: const StoredObject[:], digest: const u8[:]) -> i64 {
    var lo: i64 = 0;
    var hi = objects.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let key = stat_name(files,objects[mid].file);
        let cmp = compare(key[key.len-64..],digest);
        if cmp == 0 { return mid; }
        if cmp < 0 { lo = mid+1; } else { hi = mid; }
    }
    return -1;
}

fn record_references(files: const FileList&, objects: StoredObject[>..]&, path: const u8[:], refs: i64[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if !root { return false; }
    for index in doc.len {
        match doc[index].val {
            Str value => {
                if valid_digest(value.s) {
                    let i = stored_object(files,objects,value.s);
                    if i >= 0 { refs.push(i); objects[i].users += 1; }
                }
            },
            _ => {},
        }
    }
    return true;
}

// Count references across all kinds before retiring any step. Updating
// these counts avoids rereading every record for each evicted build.
fn prune_cache(root: const u8[:]) -> bool {
    var roots = PathSet {};
    for dir in ["records","objects","tmp"] { add_path(roots,str(root,"/",dir)); }
    var files = FileList {};
    var all = PathSet {};
    if !collect_stats(roots,files) || !index_stats(files,root,all) { return false; }
    var total: i64 = 0;
    var objects: StoredObject[>..] = [];
    var steps: StepUse[>..] = [];
    var refs: i64[>..] = [];
    let now = time_ns()/1000000000;
    for entry,i in files.entries {
        let key = stat_name(files,i);
        if key.len == 75 && starts_with(key,"objects/") && key[10] == '/' &&
           key[8..10] == key[11..13] && valid_digest(key[11..]) {
            objects.push(StoredObject {i,0});
            total += entry.size;
        }
    }
    for entry,i in files.entries {
        let key = stat_name(files,i);
        if starts_with(key,"tmp/") && now-entry.modified > 86400 {
            var temp = true;
            for c in key[4..] { if (c < '0' || c > '9') && c != '-' { temp = false; } }
            if temp { let _ = delete_file(str(root,"/",key)); }
        }
        if !starts_with(key,"records/") || !ends_with(key,".json") { continue; }
        let start = refs.len;
        if !record_references(files,objects,str(root,"/",key),refs) { return false; }
        if key.len == 83 && starts_with(key,"records/steps/") && valid_digest(key[14..78]) {
            steps.push(StepUse {i,entry.modified,StrSpan {start,refs.len-start}});
        }
    }
    sort(steps) { a,b => a.when < b.when || (a.when == b.when && a.file < b.file) };
    for s,i in steps {
        if now-s.when <= 30*86400 && (total <= 4294967296 || i+1 == steps.len) { break; }
        if !delete_file(str(root,"/",stat_name(files,s.file))) { return false; }
        for j in refs[s.refs.start..s.refs.start+s.refs.len] {
            objects[j].users -= 1;
            if objects[j].users == 0 { total -= files.entries[objects[j].file].size; }
        }
    }
    var freed: i64 = 0;
    for entry in objects {
        if entry.users != 0 { continue; }
        if !delete_file(str(root,"/",stat_name(files,entry.file))) { return false; }
        freed += files.entries[entry.file].size;
    }
    if freed > 0 {
        var msg = str("assets: pruned ");
        format_flt(msg,freed as f64/1e6,1);
        write_stderr(str(msg," MB from the cache\n"));
    }
    return true;
}
