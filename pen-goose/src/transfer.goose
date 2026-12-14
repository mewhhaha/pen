// Pen push v1. The socket device owns the transport and the launcher
// supplies file modes and ranged reads missing from the AOT host.
import std;
import os;
import binary;
import json;
import text_util;
import sha256;
import launcher;
import assets;
import window_wire;
import socket_stream;
import package_manifest;
import asset_cache;

const PUSH_MESSAGE: i64 = 16777216;
const PUSH_LIMIT: i64 = 8589934592;
const PUSH_BLOCK: i64 = 1048576;

root struct Transfer {
    pipe: u8[>..] = [],
    inbound: u8[>..] = [],
    cursor: i64 = 0,
}

fn transfer_read(t: Transfer&,size: i64,out: u8[>..]&) -> bool {
    out.clear();
    var last = clock_ns();
    while out.len < size {
        if t.cursor == t.inbound.len {
            let n = link_call(t.pipe,LINK_RECV,"");
            if n > 65536 { return false; }
            if n == 0 {
                if clock_ns()-last >= 120000000000 { return false; }
                continue;
            }
            if !read_exact(t.inbound,n as i64) { return false; }
            last = clock_ns();
            t.cursor = 0;
        }
        let count = min(t.inbound.len-t.cursor,size-out.len);
        out.append(t.inbound[t.cursor..t.cursor+count]);
        t.cursor += count;
    }
    return true;
}

fn transfer_message(t: Transfer&,bytes: u8[>..]&) -> bool {
    if !transfer_read(t,4,bytes) { return false; }
    let size = binary::u32le(bytes,0) as i64;
    return size <= PUSH_MESSAGE && transfer_read(t,size,bytes);
}

fn transfer_send(pipe: const u8[:],data: const u8[:]) -> bool {
    var at: i64 = 0;
    while at < data.len {
        let end = min(at+65536,data.len);
        if link_call(pipe,LINK_SEND,data[at..end]) != 0 { return false; }
        at = end;
    }
    return true;
}

fn transfer_reply(pipe: const u8[:],data: const u8[:]) -> bool {
    if data.len > PUSH_MESSAGE { return false; }
    var header: u8[>..] = [];
    binary::write_u32le(header,data.len as u32);
    return transfer_send(pipe,header) && transfer_send(pipe,data);
}

fn push_name(name: const u8[:]) -> bool {
    return safe_relative(name) && name[0] != '.' && !contains(name,'/');
}

fn package_block(path: const u8[:],index: i64,out: u8[>..]&) -> bool {
    child_request("package-block",1,1);
    pipe_field(path); pipe_field(str(index));
    let size = child_reply();
    out.clear();
    return size >= 0 && size <= PUSH_BLOCK && child_payload(out,size);
}

// The same pass computes a manifest hash, copies unchanged bytes into a
// new staging tree, or sends a requested file. Memory stays independent
// of file size.
fn package_stream(path: const u8[:],target: const u8[:],pipe: const u8[:],size: i64,
                  digest: u8[>..]&) -> bool {
    if target.len > 0 && !write_file(target,"") { return false; }
    var chunk: u8[>..] = [];
    var state = Sha256State {};
    var index: i64 = 0;
    var left = size;
    while true {
        if !package_block(path,index,chunk) || chunk.len != min(left,PUSH_BLOCK) { return false; }
        left -= chunk.len;
        let final = chunk.len < PUSH_BLOCK;
        if target.len > 0 && chunk.len > 0 && !append_file(target,chunk) { return false; }
        if pipe.len > 0 && !transfer_send(pipe,chunk) { return false; }
        sha256_blocks(state,chunk,final);
        if final { break; }
        index += 1;
    }
    digest.clear();
    let result = sha256_result(state);
    append_sha256_hex(digest,result);
    return true;
}

fn push_field(data: const u8[:],at: i64&) -> const u8[:] {
    let first = at;
    while at < data.len && data[at] != 0 { at += 1; }
    if at == data.len { return ""; }
    at += 1;
    return data[first..at-1];
}

fn describe_package(v: PackageVersion&,directory: const u8[:]) -> bool {
    if !resolve_path(directory,v.source) || !is_dir(v.source) { return false; }
    child_request("package-list",1,1);
    pipe_field(v.source);
    let len = child_reply();
    var list: u8[>..] = [];
    if len <= 0 || len > PUSH_MESSAGE || !child_payload(list,len) { return false; }
    var total: i64 = 0;
    var at: i64 = 0;
    while at < list.len {
        let name = push_field(list,at);
        let size,ok = parse_int(push_field(list,at));
        let mode = push_field(list,at);
        if !safe_relative(name) || !ok || size < 0 || size > PUSH_LIMIT-total || mode.len < 3 { return false; }
        total += size;
        var executable = false;
        for c in mode[mode.len-3..] { if (c&1) != 0 { executable = true; } }
        var digest: u8[>..] = [];
        if !package_stream(str(v.source,"/",name),"","",size,digest) { return false; }
        version_entry(v.files,v.pool,name,digest,size,executable);
    }
    sort(v.files) { a,b => compare(entry_text(v.pool,a.name),entry_text(v.pool,b.name)) < 0 };
    return v.files.len != 0;
}

fn push_offer(v: const PackageVersion&,token: const u8[:],run: const u8[:],out: u8[>..]&) {
    out.append("{\"pen\":\"push\",\"version\":1,\"token\":");
    json::format_string(out,token);
    out.append(",\"name\":"); json::format_string(out,v.game);
    out.append(",\"files\":[");
    for file,i in v.files {
        if i > 0 { out.push(','); }
        out.append("{\"path\":"); json::format_string(out,entry_text(v.pool,file.name));
        format(out,",\"size\":",file.size,",\"hash\":\"",entry_text(v.pool,file.digest),"\",\"executable\":",
               if file.executable { "true" } else { "false" },"}");
    }
    out.append("],\"run\":");
    if run.len == 0 { out.append("null"); } else { json::format_string(out,run); }
    out.push('}');
}

fn transfer_files(t: Transfer&,v: const PackageVersion&,raw: u8[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    if !root { return false; }
    let reason,refused = json::as_string(json::member(root,"refused"));
    if refused { write_stderr(str("pen serve refused the push: ",reason,"\n")); return false; }
    let need = json::member(root,"need");
    if !need || !json_is_arr(need) { return false; }
    var item = need.first;
    var seen: bool[>..] = [];
    seen.resize(v.files.len,false);
    while item {
        let idx,ok = json::as_i64(item);
        if !ok || idx < 0 || idx >= v.files.len || seen[idx] { return false; }
        seen[idx] = true;
        let file = v.files[idx];
        let name = entry_text(v.pool,file.name);
        var digest: u8[>..] = [];
        if !package_stream(str(v.source,"/",name),"",t.pipe,file.size,digest) ||
           digest[..] != entry_text(v.pool,file.digest) {
            write_stderr(str(name," changed while it was pushed\n")); return false;
        }
        item .= item.next;
    }
    return true;
}

fn push_done(raw: u8[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    if !root { return false; }
    let reason,failed = json::as_string(json::member(root,"failed"));
    if failed { write_stderr(str("pen serve: ",reason,"\n")); return false; }
    let sent,s = json::as_i64(json::member(root,"sent"));
    let files,f = json::as_i64(json::member(root,"files"));
    let bytes,b = json::as_i64(json::member(root,"bytes"));
    let at,a = json::as_string(json::member(root,"at"));
    if !s || !f || !a || !b { return false; }
    write_stderr(str("push: ",sent," of ",files," files (",bytes," bytes) to ",at,"\n"));
    return true;
}

fn package_name(v: PackageVersion&) -> bool {
    var raw: u8[>..] = [];
    let manifest = str(v.source,"/game/game.json");
    if !file_exists(manifest) { v.game.append("pen"); return true; }
    if !read_file(manifest,raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    let name,ok = json::as_string(json::member(root,"name"));
    let _,title = json::as_string(json::member(root,"title"));
    if !ok || !title { return false; }
    v.game.append(name);
    return true;
}

fn push_package(t: Transfer&,address: const u8[:],directory: const u8[:],name: const u8[:],token: const u8[:],run: const u8[:]) -> bool {
    var v = PackageVersion {};
    v.game.append(name);
    if !describe_package(v,directory) { write_stderr("cannot read package files\n"); return false; }
    if (v.game.len == 0 && !package_name(v)) || !push_name(v.game) { write_stderr("invalid package name\n"); return false; }
    if run.len > 0 && entry_index(v,run) < 0 { write_stderr("package has no such launcher\n"); return false; }
    var spec: u8[>..] = [];
    if !stream_address(address,spec) || link_call(t.pipe,LINK_CONNECT,spec) != 0 { return false; }
    var data: u8[>..] = [];
    push_offer(v,token,run,data);
    return transfer_reply(t.pipe,data) && transfer_message(t,data) && transfer_files(t,v,data) &&
           transfer_message(t,data) && push_done(data);
}
