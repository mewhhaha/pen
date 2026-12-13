// PENPATCH v1. Build beside the installed game, then publish only after
// every output matches the target version. No patch data is executed.
import std;
import os;
import json;
import binary;
import assets;
import launcher;
import text_util;
import package_manifest;
import asset_cache;
import staging;
import png;
import deflate;
import delta;

struct PatchCounts {
    kept: i64 = 0, moved: i64 = 0, deltas: i64 = 0, whole: i64 = 0,
    removed: i64 = 0, total: i64 = 0,
}

fn patch_part(before: const PackageVersion&, after: const PackageVersion&, i: i64,
              header: u8[>..]&, payload: u8[>..]&, counts: PatchCounts&) -> bool {
    let entry = after.files[i];
    let path = entry_text(after.pool,entry.name);
    let digest = entry_text(after.pool,entry.digest);
    let old = entry_index(before,path);
    if i != 0 { header.push(','); }
    header.append("{\"path\":");
    json::format_string(header,path);
    counts.total += entry.size;
    if old >= 0 && entry_text(before.pool,before.files[old].digest) == digest {
        header.append(",\"how\":\"keep\"}");
        counts.kept += 1;
        return true;
    }
    for n in before.files.len {
        let candidate = before.files[before.files.len-1-n];
        if entry_text(before.pool,candidate.digest) == digest {
            header.append(",\"how\":\"copy\",\"from\":");
            json::format_string(header,entry_text(before.pool,candidate.name));
            header.push('}');
            counts.moved += 1;
            return true;
        }
    }
    var data: u8[>..] = [];
    var whole: u8[>..] = [];
    if !entry_data(after,i,data) { return false; }
    zlib_deflate(data,whole);
    let at = payload.len;
    if old >= 0 && data.len >= 64 {
        var base: u8[>..] = [];
        var delta: u8[>..] = [];
        var packed: u8[>..] = [];
        if !entry_data(before,old,base) { return false; }
        delta_diff(base,data,delta);
        zlib_deflate(delta,packed);
        if packed.len < whole.len {
            header.append(",\"how\":\"delta\",\"base\":");
            json::format_string(header,path);
            payload.append(packed);
            counts.deltas += 1;
        }
    }
    if payload.len == at {
        header.append(",\"how\":\"whole\"");
        payload.append(whole);
        counts.whole += 1;
    }
    format(header,",\"at\":",at,",\"length\":",payload.len-at,"}");
    return true;
}

fn make_patch(old: const u8[:], next: const u8[:], store: const u8[:], path: const u8[:]) -> bool {
    var before = PackageVersion {};
    var after = PackageVersion {};
    if !open_version(before,old,store) || !open_version(after,next,store) { return false; }
    if before.game[..] != after.game[..] { return patch_error("versions are of different games"); }
    var header = str("{\"from\":\"",before.version,"\",\"to\":");
    encode_manifest(after.game,after.version,after.files,after.pool,header);
    header.append(",\"files\":[");
    var payload: u8[>..] = [];
    var counts = PatchCounts {};
    for i in after.files.len {
        if !patch_part(before,after,i,header,payload,counts) { return false; }
    }
    for file in before.files {
        if entry_index(after,entry_text(before.pool,file.name)) < 0 { counts.removed += 1; }
    }
    header.append("]}");
    var bytes = str("PENPATCH");
    binary::write_u32le(bytes,1);
    binary::write_u64le(bytes,header.len as u64);
    bytes.append(header);
    bytes.append(payload);
    if !write_file_atomic(path,bytes) { return patch_error(str("cannot write ",path)); }
    var summary = str("patch ",path,": ");
    format_flt(summary,(bytes.len as f64)/1000000.0,2);
    summary.append(" MB for a ");
    format_flt(summary,(counts.total as f64)/1000000.0,1);
    format(summary," MB package: ",counts.kept," files unchanged, ",counts.moved," moved, ",counts.deltas,
           " sent as deltas, ",counts.whole," sent whole, ",counts.removed," removed\n");
    write_stderr(summary);
    return true;
}

fn build_part(op: json::Node&, path: const u8[:], before: const PackageVersion&,
              payload: const u8[:], size: i64, data: u8[>..]&) -> bool {
    let how,h = json::as_string(json::member(op,"how"));
    if !h { return false; }
    if how == "keep" { return entry_data(before,entry_index(before,path),data); }
    if how == "copy" {
        let source,ok = json::as_string(json::member(op,"from"));
        return ok && entry_data(before,entry_index(before,source),data);
    }
    let at,a = json::as_i64(json::member(op,"at"));
    let length,l = json::as_i64(json::member(op,"length"));
    if !a || !l || at < 0 || length < 0 || length > payload.len-at { return false; }
    let bytes = payload[at..at+length];
    if how == "whole" { return zlib_inflate(bytes,size,data); }
    if how != "delta" || size > 0x3fffffffffefffff { return false; }
    let base,valid = json::as_string(json::member(op,"base"));
    var old: u8[>..] = [];
    var changes: u8[>..] = [];
    return valid && entry_data(before,entry_index(before,base),old) &&
           inflate_limit(bytes,2*size+1048576,changes) && delta_apply(old,changes,size,data);
}

fn build_version(stage: const u8[:], before: const PackageVersion&, after: const PackageVersion&,
                 files: json::Node&, payload: const u8[:]) -> bool {
    var seen: bool[>..] = [];
    seen.resize(after.files.len,false);
    var op = files.first;
    var total: i64 = 0;
    while op {
        let path,valid = json::as_string(json::member(op,"path"));
        let i = entry_index(after,path);
        if !valid || i < 0 || seen[i] { return patch_error("patch does not make each file once"); }
        seen[i] = true;
        total += 1;
        let entry = after.files[i];
        var data: u8[>..] = [];
        if !build_part(op,path,before,payload,entry.size,data) || data.len != entry.size ||
           asset_digest(data) != entry_text(after.pool,entry.digest) {
            return patch_error(str("patch made ",path," wrong"));
        }
        let target = str(stage,"/",path);
        if !ensure_directory(path_dir(target)) || !write_file(target,data) { return patch_error(str("cannot write ",path)); }
        if entry.executable {
            child_request("executable",1,1);
            pipe_field(target);
            if child_reply() != 0 { return patch_error(str("cannot make executable ",path)); }
        }
        op .= op.next;
    }
    if total != after.files.len { return patch_error("patch has missing files"); }
    var manifest: u8[>..] = [];
    encode_manifest(after.game,after.version,after.files,after.pool,manifest);
    return ensure_directory(str(stage,"/game")) && write_file(str(stage,"/",PACKAGE_LIST),manifest);
}

fn apply_patch(path: const u8[:], dir: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    if !read_file(path,bytes) || bytes.len < 20 || bytes[..8] != "PENPATCH" ||
       binary::u32le(bytes,8) != 1 || binary::u64le(bytes,12) > ((bytes.len-20) as u64) {
        return patch_error("invalid patch header");
    }
    let begin = 20+(binary::u64le(bytes,12) as i64);
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(bytes[20..begin],doc,decoded);
    let from,ok = json::as_string(json::member(root,"from"));
    let files = json::member(root,"files");
    var before = PackageVersion {};
    var after = PackageVersion {};
    if !ok || !files || !json_is_arr(files) || !read_version(after,json::member(root,"to")) ||
       !open_version(before,dir,"") { return patch_error("expected a patch and a package directory"); }
    if before.version[..] == after.version[..] { return patch_error("package is already that version"); }
    if before.version[..] != from || before.game[..] != after.game[..] {
        return patch_error("patch is for a different version or game");
    }
    if before.source[..] == "/" || is_dir(str(before.source,"/.git")) || file_exists(str(before.source,"/.git")) {
        return patch_error("expected a package directory");
    }
    var stage = Staging {};
    stage.target.append(before.source);
    path_join(path_dir(before.source),str(".pen-build-",random_seed()),stage.work);
    if is_dir(stage.work) || file_exists(stage.work) || !make_dir(stage.work) {
        return patch_error("cannot stage patch");
    }
    if !staging_finish(stage,build_version(stage.work,before,after,files,bytes[begin..])) { return false; }
    write_stderr(str(dir," is now version ",after.version,"\n"));
    return true;
}
