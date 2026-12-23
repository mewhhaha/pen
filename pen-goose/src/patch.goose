// PENPATCH v1. Build beside the installed game, then publish only after
// every output matches the target version. No patch data is executed.
import std;
import os;
import json;
import json_parse;
import binary;
import assets;
import launcher;
import text_util;
import package_manifest;
import binary_copy;
import asset_cache;
import staging;
import patch_data;
import patch_apply;

struct PatchCounts {
    kept: i64 = 0, moved: i64 = 0, deltas: i64 = 0, whole: i64 = 0,
    removed: i64 = 0, total: i64 = 0, payload: i64 = 0,
}

fn patch_part(before: const PackageVersion&, after: const PackageVersion&, i: i64,
              header: u8[>..]&, work: const u8[:], counts: PatchCounts&) -> bool {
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
    let length,changed = pack_changed(before,old,after,i,str(work,"/",i),str(work,"/candidate"));
    if length < 0 { return patch_error(str("could not pack or verify ",path)); }
    if changed {
        header.append(",\"how\":\"delta\",\"base\":");
        json::format_string(header,path);
        counts.deltas += 1;
    } else {
        header.append(",\"how\":\"whole\"");
        counts.whole += 1;
    }
    format(header,",\"at\":",counts.payload,",\"length\":",length,"}");
    counts.payload += length;
    return true;
}

fn make_patch(old: const u8[:], next: const u8[:], store: const u8[:], path: const u8[:]) -> bool {
    var before = PackageVersion {};
    var after = PackageVersion {};
    if !open_version(before,old,store) || !open_version(after,next,store) { return false; }
    if before.game[..] != after.game[..] { return patch_error("versions are of different games"); }
    var parent: u8[>..] = [];
    if !resolve_path(path_dir(path),parent) { return patch_error("invalid patch directory"); }
    var work: u8[>..] = [];
    path_join(parent,str(".pen-patch-",random_seed()),work);
    if file_exists(work) || is_dir(work) || !make_dir(work) { return patch_error("cannot stage patch"); }
    let ok = write_patch(before,after,path,work);
    let _ = discard_output(work);
    return ok;
}

fn write_patch(before: const PackageVersion&, after: const PackageVersion&, path: const u8[:],
               work: const u8[:]) -> bool {
    var header = str("{\"from\":\"",before.version,"\",\"to\":");
    encode_manifest(after.game,after.version,after.files,after.pool,header);
    header.append(",\"files\":[");
    var lengths: i64[>..] = [];
    var counts = PatchCounts {};
    for i in after.files.len {
        let start = counts.payload;
        if !patch_part(before,after,i,header,work,counts) { return false; }
        lengths.push(counts.payload-start);
    }
    for file in before.files {
        if entry_index(after,entry_text(before.pool,file.name)) < 0 { counts.removed += 1; }
    }
    header.append("]}");
    var bytes = str("PENPATCH");
    binary::write_u32le(bytes,1);
    binary::write_u64le(bytes,header.len as u64);
    bytes.append(header);
    let output = str(work,"/patch");
    if !write_file(output,bytes) { return patch_error(str("cannot write ",path)); }
    var unused: u8[>..] = [];
    for length,i in lengths {
        if length == 0 { continue; }
        let part = str(work,"/",i);
        if !copy_versioned(part,output,length,true,"",unused) || !delete_file(part) {
            return patch_error(str("cannot assemble ",path));
        }
    }
    if !rename_file(output,path) { return patch_error(str("cannot write ",path)); }
    var summary = str("patch ",path,": ");
    format_flt(summary,((bytes.len+counts.payload) as f64)/1000000.0,2);
    summary.append(" MB for a ");
    format_flt(summary,(counts.total as f64)/1000000.0,1);
    format(summary," MB package: ",counts.kept," files unchanged, ",counts.moved," moved, ",counts.deltas,
           " sent as deltas, ",counts.whole," sent whole, ",counts.removed," removed\n");
    write_stderr(summary);
    return true;
}

fn build_part(op: json::Node&, how: const u8[:], before: const PackageVersion&,
              patch: const u8[:], begin: i64, target: const u8[:], size: i64, expected: const u8[:]) -> bool {
    let at,a = json::as_i64(json::member(op,"at"));
    let length,l = json::as_i64(json::member(op,"length"));
    if !a || !l || at < 0 || at > 0x7fffffffffffffff-begin { return false; }
    var index: i64 = -1;
    if how == "delta" {
        let base,valid = json::as_string(json::member(op,"base"));
        index = entry_index(before,base);
        if !valid || index < 0 { return false; }
    } else if how != "whole" { return false; }
    return unpack_patch(patch,begin+at,length,target,size,expected,before,index);
}

fn build_version(stage: const u8[:], before: const PackageVersion&, after: const PackageVersion&,
                 files: json::Node&, patch: const u8[:], begin: i64) -> bool {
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
        let target = str(stage,"/",path);
        let expected = entry_text(after.pool,entry.digest);
        let how,h = json::as_string(json::member(op,"how"));
        if !h || !ensure_directory(path_dir(target)) { return patch_error(str("cannot build ",path)); }
        if how == "keep" || how == "copy" {
            // Unchanged players and assets can exceed one allocation region.
            // Check both manifests and hash the bytes as they enter staging.
            var source = entry_index(before,path);
            if how == "copy" {
                let from,ok = json::as_string(json::member(op,"from"));
                if !ok { return patch_error("missing copy source"); }
                source = entry_index(before,from);
            }
            var hash: u8[>..] = [];
            if source < 0 || before.files[source].size != entry.size ||
               entry_text(before.pool,before.files[source].digest) != expected ||
               !copy_versioned(entry_path(before,source),target,entry.size,false,"",hash) ||
               hash[..] != expected { return patch_error(str("patch made ",path," wrong")); }
        } else if !build_part(op,how,before,patch,begin,target,entry.size,expected) {
            return patch_error(str("patch made ",path," wrong"));
        }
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
    if read_file(path,0,20,bytes) != 20 || bytes[..8] != "PENPATCH" ||
       binary::u32le(bytes,8) != 1 || binary::u64le(bytes,12) > 0x7fffffffffffffeb {
        return patch_error("invalid patch header");
    }
    let begin = 20+(binary::u64le(bytes,12) as i64);
    bytes.clear();
    if begin <= 20 || read_file(path,begin-1,1,bytes) != 1 { return patch_error("invalid patch header"); }
    bytes.clear();
    if read_file(path,20,begin-20,bytes) != begin-20 { return patch_error("invalid patch header"); }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(bytes,doc,decoded);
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
    if before.source.len <= path_root(before.source) || is_dir(str(before.source,"/.git")) || file_exists(str(before.source,"/.git")) {
        return patch_error("expected a package directory");
    }
    var stage = Staging {};
    stage.target.append(before.source);
    path_join(path_dir(before.source),str(".pen-build-",random_seed()),stage.work);
    if is_dir(stage.work) || file_exists(stage.work) || !make_dir(stage.work) {
        return patch_error("cannot stage patch");
    }
    if !staging_finish(stage,build_version(stage.work,before,after,files,path,begin)) { return false; }
    write_stderr(str(dir," is now version ",after.version,"\n"));
    return true;
}
