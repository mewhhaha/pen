// A transfer publishes a complete directory only after all of its entries
// have been checked. Incomplete offers never modify the live package.
import std;
import os;
import binary;
import json;
import json_parse;
import text_util;
import sha256;
import launcher;
import assets;
import socket_stream;
import package_manifest;
import asset_cache;
import staging;
import transfer;
import link_io;
import settings;

fn token_matches(a: const u8[:],b: const u8[:]) -> bool {
    if a.len == 0 || a.len != b.len { return false; }
    var diff: u8 = 0;
    for c,i in a { diff |= c^b[i]; }
    return diff == 0;
}

// A push can select the Pen game inside the package. Only the installed
// player interprets it. Never pass a sender's file name to a process launcher.
root struct PlayOffer {
    entry: u8[>..] = [],
    loose: bool = false,
}

fn check_entry(v: const PackageVersion&, play: const PlayOffer&) -> const u8[:] {
    let entry = play.entry[..];
    var module = false;
    var catalog = false;
    var launcher: i64 = -1;
    var target: i64 = -1;
    // A sender may list entries in any order. Keep the original indices.
    for file,i in v.files {
        let path = entry_text(v.pool,file.name);
        if path == entry { target = i; }
        if path == "play" { launcher = i; }
        if path == (if play.loose { "game.wasm" } else { "game/game.wasm" }) { module = true; }
        if path == (if play.loose { "assets/catalog.json" } else { "game/assets/catalog.json" }) { catalog = true; }
    }
    if target < 0 { return "the requested game entry is missing"; }
    if !module || !catalog { return "expected a Pen game with game.wasm and assets/catalog.json"; }
    // Folder builds also copy play under the game's name.
    if play.loose || entry == "game/game.wasm" || entry == "pen" || entry == "play" ||
       (launcher >= 0 && !contains(entry,'/') &&
        entry_text(v.pool,v.files[target].digest) == entry_text(v.pool,v.files[launcher].digest)) { return ""; }
    return "only a Pen game launcher or game.wasm can start the installed player";
}

fn read_offer(v: PackageVersion&, raw: u8[>..]&, token: const u8[:], allow_run: bool,
              play: PlayOffer&) -> const u8[:] {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if !root { return "invalid offer"; }
    let kind,k = json::as_string(json::member(root,"pen"));
    let version,r = json::as_i64(json::member(root,"version"));
    if !k || kind != "push" || !r || version != 1 { return "expected push version 1"; }
    let given,g = json::as_string(json::member(root,"token"));
    if !g || !token_matches(given,token) { return "wrong token"; }
    let name,n = json::as_string(json::member(root,"name"));
    if !n || !push_name(name) { return "invalid package name"; }
    v.game.append(name);
    let requested = json::member(root,"run");
    let entry,run = json::as_string(requested);
    if requested && !run {
        match requested.val { Null => {}, _ => { return "invalid game entry"; }, }
    }
    if run {
        if !allow_run { return "this server starts nothing it is sent (pen serve --allow-run)"; }
        if !safe_relative(entry) { return "invalid game entry"; }
        play.entry.append(entry);
        play.loose = entry == "game.wasm";
    }
    let files = json::member(root,"files");
    if !files || !json_is_arr(files) || !files.first { return "empty file list"; }
    var item = files.first;
    var total: i64 = 0;
    var names: i64[>..] = [];
    while item {
        let path,p = json::as_string(json::member(item,"path"));
        let size,s = json::as_i64(json::member(item,"size"));
        let hash,h = json::as_string(json::member(item,"hash"));
        let executable,x = json::as_bool(json::member(item,"executable"));
        if !p || !safe_relative(path) || !s || size < 0 || !h || !valid_digest(hash) || !x {
            return "invalid file in package";
        }
        if size > PUSH_LIMIT-total { return "package is too large"; }
        total += size;
        names.push(v.files.len);
        version_entry(v.files,v.pool,path,hash,size,executable);
        item .= item.next;
    }
    // Sort only the indices. The sender needs its original file order.
    sort(names) { a,b => compare(entry_text(v.pool,v.files[a].name),entry_text(v.pool,v.files[b].name)) < 0 };
    for i in 1..names.len {
        let before = entry_text(v.pool,v.files[names[i-1]].name);
        let after = entry_text(v.pool,v.files[names[i]].name);
        if before == after { return "duplicate package file"; }
    }
    return if run { check_entry(v,play) } else { "" };
}

fn incoming_file(t: Transfer&,path: const u8[:],size: i64,hash: const u8[:]) -> bool {
    if !write_file(path,"") { return false; }
    var state = Sha256State {};
    var part: u8[>..] = [];
    var left = size;
    while true {
        let n = min(left,PUSH_BLOCK);
        if !transfer_read(t,n,part) || (n > 0 && !append_file(path,part)) { return false; }
        left -= n;
        sha256_blocks(state,part,left == 0);
        if left == 0 { break; }
    }
    var digest: u8[>..] = [];
    let result = sha256_result(state);
    append_sha256_hex(digest,result);
    return digest[..] == hash;
}

fn transfer_held(v: const PackageVersion&,stage: const Staging&,need: i64[>..]&) -> bool {
    for file,i in v.files {
        let name = entry_text(v.pool,file.name);
        let held = str(stage.target,"/",name);
        let path = str(stage.work,"/",name);
        if !ensure_directory(path_dir(path)) { return false; }
        var real: u8[>..] = [];
        var digest: u8[>..] = [];
        if !file_exists(held) || !resolve_path(held,real) || real[..] != held[..] ||
           !package_stream(held,path,"",file.size,digest) || digest[..] != entry_text(v.pool,file.digest) {
            need.push(i);
        }
    }
    return true;
}

fn transfer_install(t: Transfer&,v: const PackageVersion&,stage: const Staging&,need: const i64[:]) -> bool {
    for i in need {
        let file = v.files[i];
        let path = str(stage.work,"/",entry_text(v.pool,file.name));
        if !incoming_file(t,path,file.size,entry_text(v.pool,file.digest)) { return false; }
    }
    for file in v.files {
        if !file.executable { continue; }
        child_request("executable",1,1);
        pipe_field(str(stage.work,"/",entry_text(v.pool,file.name)));
        if child_reply() != 0 { return false; }
    }
    return true;
}

fn refuse_offer(t: const Transfer&,reason: const u8[:]) {
    var reply = str("{\"need\":[],\"refused\":");
    json::format_string(reply,reason);
    reply.push('}');
    let _ = transfer_reply(t.pipe,reply);
}

fn player_request(op: const u8[:], destination: const u8[:]) -> bool {
    child_request(op,1,1);
    pipe_field(destination);
    return child_reply() == 0;
}

fn transfer_receive(t: Transfer&,root: const u8[:],token: const u8[:],allow_run: bool) {
    t.inbound.clear(); t.cursor = 0;
    var raw: u8[>..] = [];
    if !transfer_message(t,raw) { return; }
    var v = PackageVersion {};
    var play = PlayOffer {};
    let reason = read_offer(v,raw,token,allow_run,play);
    if reason.len > 0 { refuse_offer(t,reason); return; }
    var stage = Staging {};
    path_join(root,v.game,stage.target);
    // A transfer must not replace the receiver's own installation, nor
    // adopt an external save directory through a package symlink.
    var exe: u8[>..] = [];
    var installation: u8[>..] = [];
    var previous: u8[>..] = [];
    arg(0,exe);
    if !resolve_path(path_dir(exe),installation) || within_root(installation,stage.target) ||
       (is_dir(stage.target) && (!resolve_path(stage.target,previous) || previous[..] != stage.target[..])) {
        refuse_offer(t,"invalid package destination"); return;
    }
    path_join(root,str(".pen-build-",random_seed()),stage.work);
    if file_exists(stage.target) || file_exists(stage.work) || is_dir(stage.work) || !make_dir(stage.work) {
        refuse_offer(t,"cannot stage this package"); return;
    }
    var need: i64[>..] = [];
    if !transfer_held(v,stage,need) {
        let _ = discard_output(stage.work);
        refuse_offer(t,"cannot prepare package files"); return;
    }
    var reply = str("{\"refused\":null,\"need\":[");
    var bytes: i64 = 0;
    for idx,j in need {
        if j != 0 { reply.push(','); }
        format(reply,idx);
        bytes += v.files[idx].size;
    }
    reply.append("]}");
    if !transfer_reply(t.pipe,reply) { let _ = discard_output(stage.work); return; }
    var received = transfer_install(t,v,stage,need);
    let requested = play.entry.len > 0;
    var invalid_module = false;
    if received && requested {
        let wasm = str(stage.work,if play.loose { "/game.wasm" } else { "/game/game.wasm" });
        var header: u8[>..] = [];
        received = read_file(wasm,0,8,header) == 8 && header[..] == "\x00asm\x01\x00\x00\x00";
        invalid_module = !received;
    }
    // Even an update without --run replaces the previous game's files.
    // Wait until every digest matches before retiring its player.
    if received && allow_run { received = player_request("player-stop",stage.target); }
    let ok = staging_finish(stage,received);
    let started = ok && requested && player_request(if play.loose { "player-loose" } else { "player-bundle" },stage.target);
    reply.clear();
    format(reply,"{\"files\":",v.files.len,",\"sent\":",if ok { need.len } else { 0 },
           ",\"bytes\":",if ok { bytes } else { 0 },",\"at\":");
    json::format_string(reply,stage.target);
    reply.append(",\"started\":");
    if started { json::format_string(reply,play.entry); } else { reply.append("null"); }
    reply.append(",\"failed\":");
    if invalid_module { reply.append("\"invalid game.wasm header\""); }
    else if !ok { reply.append("\"package transfer or digest check failed\""); }
    else if requested && !started { reply.append("\"cannot start the installed Pen player\""); }
    else { reply.append("null"); }
    reply.push('}');
    let _ = transfer_reply(t.pipe,reply);
    if ok { write_stderr(str("serve: received ",need.len," of ",v.files.len," files for ",v.game,"\n")); }
}

fn package_server(t: Transfer&,address: const u8[:],dir: const u8[:],token: const u8[:],allow_run: bool) -> bool {
    var root: u8[>..] = [];
    if !ensure_directory(dir) || !resolve_path(dir,root) || root.len <= path_root(root) { return false; }
    var spec: u8[>..] = [];
    if !stream_address(address,spec) { return false; }
    let port = link_call(t.pipe,LINK_BIND,spec);
    if port == 0 || port > 65535 { return false; }
    var end = address.len;
    while address[end-1] != ':' { end -= 1; }
    write_stderr(str("serve: packages pushed to ",address[..end],port," go in ",root,"\n"));
    while link_call(t.pipe,LINK_ACCEPT,"") == 0 {
        transfer_receive(t,root,token,allow_run);
        if link_call(t.pipe,LINK_CLOSE,"") != 0 { return false; }
    }
    return false;
}

fn transfer_command(server: bool) -> i64 {
    var address: u8[>..] = [];
    var token: u8[>..] = [];
    var dir: u8[>..] = [];
    var name: u8[>..] = [];
    var run: u8[>..] = [];
    var allow_run = false;
    var i: i64 = 2;
    while i < arg_count() {
        var opt: u8[>..] = [];
        arg(i,opt); i += 1;
        if opt[..] == "--help" || opt[..] == "-h" {
            if server {
                print("pen serve [--listen ADDRESS:PORT] [--dir DIR] [--token TEXT] [--allow-run]");
                print("  --allow-run    Allow --run play or game.wasm to start the installed Pen player");
            }
            else { print("pen push ADDRESS [--package DIR] [--name NAME] [--token TEXT] [--run FILE]"); }
            return 0;
        }
        if server && opt[..] == "--allow-run" { allow_run = true; continue; }
        if !server && address.len == 0 && opt.len > 0 && opt[0] != '-' {
            address.append(opt); continue;
        }
        if i >= arg_count() { write_stderr(str("invalid or incomplete option ",opt,"\n")); return 2; }
        var value: u8[>..] = [];
        arg(i,value); i += 1;
        if value.len == 0 { write_stderr(str("empty value for ",opt,"\n")); return 2; }
        if opt[..] == "--token" { token.clear(); token.append(value); }
        else if server && opt[..] == "--listen" { address.clear(); address.append(value); }
        else if opt[..] == (if server { "--dir" } else { "--package" }) { dir.clear(); dir.append(value); }
        else if !server && opt[..] == "--name" { name.clear(); name.append(value); }
        else if !server && opt[..] == "--run" { run.clear(); run.append(value); }
        else { write_stderr(str("unexpected option ",opt,"\n")); return 2; }
    }
    var t = Transfer {};
    if !env("PEN_LINK_PIPE",t.pipe) || t.pipe.len == 0 {
        write_stderr("use the pen launcher built with --http\n"); return 1;
    }
    if token.len == 0 { let _ = env("PEN_PUSH_TOKEN",token); }
    var ok = false;
    if server {
        if address.len == 0 { address.append("127.0.0.1:7811"); }
        if dir.len == 0 { data_directory(dir); dir.append("/pen/pushed"); }
        if token.len == 0 {
            append_hex_u64(token,random_seed()); append_hex_u64(token,random_seed());
            write_stderr(str("serve: the token is ",token,"\n"));
        }
        ok = package_server(t,address,dir,token,allow_run);
    } else {
        if token.len == 0 { write_stderr("pen push needs --token TEXT or PEN_PUSH_TOKEN\n"); return 2; }
        if address.len == 0 { write_stderr("pen push needs an address\n"); return 2; }
        if !contains(address,':') { address.append(":7811"); }
        if dir.len == 0 { dir.append(".pen/package"); }
        ok = push_package(t,address,dir,name,token,run);
    }
    finish_launch();
    if !ok { write_stderr(str("package transfer failed at ",address,"\n")); return 1; }
    return 0;
}
