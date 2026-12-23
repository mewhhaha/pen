// Build the reachable set from the catalog, nested JSON strings, local
// shader includes and literal asset names embedded in the guest module.
import std;
import os;
import json;
import json_parse;
import wgsl;
import protocol;
import text_util;

root struct AssetPaths {
    names: u8[>..] = [],
    keys: StrSpan[>..] = [],
    used: bool[>..] = [],
    queue: i64[>..] = [],
}

fn asset_key(paths: const AssetPaths&, index: i64) -> const u8[:] {
    let span = paths.keys[index];
    return paths.names[span.start..span.start+span.len];
}

fn asset_files(dir: const u8[:], paths: AssetPaths&) -> bool {
    var folders: u8[>..] = [];
    var queue: StrSpan[>..] = [StrSpan {0,0}];
    var next: i64 = 0;
    while next < queue.len {
        let span = queue[next];
        next += 1;
        let prefix = str(folders[span.start..span.start+span.len]);
        var list: u8[>..] = [];
        if !list_dir(str(dir,"/",prefix),list) { return false; }
        for part in split(list,'\n') {
            if part.len == 0 || part[0] == '.' { continue; }
            let key = str(prefix,part);
            if !safe_relative(key) { return false; }
            if is_dir(str(dir,"/",key)) {
                queue.push(StrSpan {folders.len,key.len+1});
                folders.append(key);
                folders.push('/');
            } else {
                paths.keys.push(StrSpan {paths.names.len,key.len});
                paths.names.append(key);
                paths.used.push(false);
            }
        }
    }
    return true;
}

fn select_asset(paths: AssetPaths&, key: const u8[:]) {
    for span,i in paths.keys {
        if span.len == key.len && !paths.used[i] && paths.names[span.start..span.start+span.len] == key {
            paths.used[i] = true;
            paths.queue.push(i);
            return;
        }
    }
}

fn asset_links(dir: const u8[:], key: const u8[:], paths: AssetPaths&) -> bool {
    let shader = ends_with(key,".wgsl");
    if !shader && (!ends_with(key,".json") || ends_with(key,".mesh.json")) { return true; }
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/",key),raw) { return false; }
    if shader {
        var comment: i64 = 0;
        for line in split(raw,'\n') {
            let include_path,active = shader_include(line,comment);
            if active {
                var child: u8[>..] = [];
                if shader_relative(key,include_path,child) { select_asset(paths,child); }
            }
        }
    } else {
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root,_ = parse_json(raw,doc,decoded);
        if root {
            for i in doc.len {
                match doc[i].val {
                    Str value => { select_asset(paths,value.s); },
                    _ => {},
                }
            }
        }
    }
    return true;
}

fn named_type(key: const u8[:]) -> bool {
    let kinds: const u8[:][9] = [".json",".wgsl",".png",".jpg",".jpeg",".gtex",".wav",".ogg",".sound"];
    for kind in kinds { if ends_with(key,kind) { return true; } }
    return false;
}

fn asset_prefix(key: const u8[:], start: i64) -> i64 {
    let a = key[start] as i64;
    let b = key[start+1] as i64;
    let c = key[start+2] as i64;
    return (a*509+b*31+c)&65535;
}

fn guest_assets(wasm: const u8[:], paths: AssetPaths&) -> bool {
    // All supported suffixes have at least three bytes. Search the module
    // once, even in a checkout with thousands of unreferenced assets.
    var first: i64[>..] = [];
    var link: i64[>..] = [];
    var needed: i64 = 0;
    for i in paths.keys.len {
        if paths.used[i] { continue; }
        let key = asset_key(paths,i);
        if !named_type(key) || key == "saved.json" {
            paths.used[i] = true;
        } else {
            if first.len == 0 { first.resize(65536,-1); link.resize(paths.keys.len,-1); }
            let bucket = asset_prefix(key,0);
            link[i] = first[bucket];
            first[bucket] = i;
            needed += 1;
        }
    }
    if needed == 0 || wasm.len == 0 { return true; }
    var game: u8[>..] = [];
    if !read_file(wasm,game) { return false; }
    var at: i64 = 0;
    while at+3 <= game.len && needed > 0 {
        let bucket = asset_prefix(game,at);
        var i = first[bucket];
        var prev: i64 = -1;
        while i >= 0 {
            let key = asset_key(paths,i);
            if at+key.len <= game.len && game[at..at+key.len] == key {
                paths.used[i] = true;
                needed -= 1;
                if prev < 0 { first[bucket] = link[i]; } else { link[prev] = link[i]; }
            } else { prev = i; }
            i = link[i];
        }
        at += 1;
    }
    return true;
}

fn shipping_assets(dir: const u8[:], wasm: const u8[:], paths: AssetPaths&) -> bool {
    if !asset_files(dir,paths) { return false; }
    return reachable_assets(dir,wasm,paths);
}

fn reachable_assets(dir: const u8[:], wasm: const u8[:], paths: AssetPaths&) -> bool {
    select_asset(paths,"catalog.json");
    if paths.queue.len == 0 {
        for i in paths.used.len { paths.used[i] = true; }
        return true;
    }
    select_asset(paths,"captions.json");
    var next: i64 = 0;
    while next < paths.queue.len {
        let key = str(asset_key(paths,paths.queue[next]));
        if !asset_links(dir,key,paths) { return false; }
        next += 1;
    }
    return guest_assets(wasm,paths);
}
