// Inspect every asset, including files the publication graph prunes.
import std;
import os;
import json;
import json_parse;
import assets;
import asset_graph;
import asset_checks;
import asset_inspect;
import material_checks;
import locale_checks;
import wgsl_checks;
import text_util;
import gpu_wire;
import protocol;
import check_payload;
import globs;
import wgsl;

struct AssetUse {
    entry: bool = false,
    included: bool = false,
    checked: bool = false,
    valid: bool = false,
    diagnostic: StrSpan = StrSpan {0,0},
    sprite: bool = false,
    on_mesh: i64 = -1,
}

fn lint_index(paths: const AssetPaths&, key: const u8[:]) -> i64 {
    var lo: i64 = 0;
    var hi = paths.keys.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        let cmp = compare(asset_key(paths,mid),key);
        if cmp == 0 { return mid; }
        if cmp < 0 { lo = mid+1; } else { hi = mid; }
    }
    return -1;
}

fn lint_link(c: AssetChecks&, paths: const AssetPaths&, by: const u8[:], key: const u8[:]) -> i64 {
    let index = lint_index(paths,key);
    if index < 0 { asset_finding(c,LINT_MISSING,key,str(by," names it, and there is no such file"),true); }
    return index;
}

fn lint_catalog(c: AssetChecks&, dir: const u8[:], paths: const AssetPaths&, materials: PathSet&) {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/catalog.json"),raw) { return; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    let kinds: const u8[:][3] = ["meshes","materials","sounds"];
    for kind in kinds {
        let list = json::member(root,kind);
        if !list || !json_is_arr(list) { continue; }
        var item .= list.first;
        while item {
            let key,ok = json::as_string(item);
            if ok {
                if kind == "materials" { add_path(materials,key); }
                let _ = lint_link(c,paths,"catalog.json",key);
            }
            item .= item.next;
        }
    }
}

fn check_shader(c: AssetChecks&, dir: const u8[:], key: const u8[:], gpu: bool, usage: AssetUse&) {
    if usage.checked { return; }
    usage.checked = true;
    var code: u8[>..] = [];
    if !load_wgsl(dir,key,code) { return; }
    usage.sprite = vertex_stages(code).sprite;
    var message: u8[>..] = [];
    usage.valid = if gpu { device_shader_check(code) } else { offline_shader_check(c.native_checks,code,message) };
    // Materials may inspect a shader before its turn in the file list.
    // Keep diagnostics in file order and apply the same lint policy once.
    if message.len != 0 {
        usage.diagnostic = StrSpan {c.shader_errors.len,message.len};
        c.shader_errors.append(message);
    }
}

fn lint_material_links(c: AssetChecks&, dir: const u8[:], paths: const AssetPaths&, i: i64,
                       materials: const PathSet&, usage: AssetUse[:], gpu: bool) {
    let key = asset_key(paths,i);
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/",key),raw) { return; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    var error: u8[>..] = [];
    let obj,_ = parse_json(raw,doc,decoded);
    if !inspect_material(obj,error) { return; }
    let source,is_key = json::as_string(json::member(obj,"fieldSource"));
    if is_key && !has_path(materials,source) {
        asset_finding(c,LINT_MISSING,key,str("fieldSource ",source," is absent from catalog.json materials"),true);
    }
    let shader,_ = json::as_string(json::member(obj,"shader"));
    let entry = lint_link(c,paths,key,shader);
    var sprite = false;
    if entry >= 0 {
        usage[entry].entry = true;
        check_shader(c,dir,shader,gpu,usage[entry]);
        sprite = usage[entry].sprite;
    }
    let maps: const u8[:][3] = ["texture","normalTexture","layerTexture"];
    for property in maps {
        let texture,ok = json::as_string(json::member(obj,property));
        if !ok { continue; }
        let index = lint_link(c,paths,key,texture);
        if index >= 0 && !sprite && usage[index].on_mesh < 0 { usage[index].on_mesh = i; }
    }
}

fn lint_shader_links(c: AssetChecks&, dir: const u8[:], paths: const AssetPaths&, key: const u8[:], usage: AssetUse[:]) {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/",key),raw) { return; }
    var depth: i64 = 0;
    for line in split(raw,'\n') {
        let path,active = shader_include(line,depth);
        if active && !starts_with(path,"pen/") {
            var resolved: u8[>..] = [];
            if shader_relative(key,path,resolved) {
                let index = lint_link(c,paths,key,resolved);
                if index >= 0 { usage[index].included = true; }
            }
        }
    }
}

fn megabytes(size: i64, text: u8[>..]&) {
    var tenths = size/100000;
    let rest = size%100000;
    if rest > 50000 || (rest == 50000 && (tenths&1) != 0) { tenths += 1; }
    text.append(str(tenths/10,".",tenths%10," MB"));
}

fn inspect_asset(device: bool, key: const u8[:], raw: u8[:], error: u8[>..]&) -> bool {
    if ends_with(key,".mesh.json") {
        if !validate_payload(device,G_CHECK_MESH,raw) { error.append("invalid mesh geometry, rig or packed stream"); }
    } else if ends_with(key,".json") {
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root,reason = parse_json(raw,doc,decoded);
        if !root { error.append(reason); }
        else if ends_with(key,".material.json") { let _ = inspect_material(root,error); }
    } else if ends_with(key,".sound") {
        if !validate_payload(device,G_CHECK_SOUND,raw) { error.append("invalid sound recipe"); }
    } else if ends_with(key,".wav") || ends_with(key,".ogg") {
        inspect_audio(raw,ends_with(key,".ogg"),error);
    } else {
        error.append("no loader reads a file of this kind");
        return false;
    }
    return true;
}

fn lint_file(c: AssetChecks&, dir: const u8[:], paths: const AssetPaths&, i: i64, usage: AssetUse&, gpu: bool) {
    let key = asset_key(paths,i);
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/",key),raw) {
        asset_finding(c,LINT_FORMAT,key,"cannot read asset",true);
        return;
    }
    if !paths.used[i] || raw.len > c.max_file {
        var size: u8[>..] = [];
        megabytes(raw.len,size);
        // The scene description is for `pen scene` and `pen dev`, and players do without it.
        if !paths.used[i] && key != "scene.json" { asset_finding(c,LINT_UNUSED,key,str("nothing names it (the catalog, a material or the program): ",size),false); }
        if raw.len > c.max_file {
            var limit: u8[>..] = [];
            megabytes(c.max_file,limit);
            asset_finding(c,LINT_OVERSIZED,key,str(size,", over ",limit," (maxFileSize)"),false);
        }
    }
    var lower: u8[>..] = [];
    for ch in key { lower.push(ascii_lower_byte(ch)); }
    if ends_with(lower,".wgsl") {
        if usage.included && !usage.entry { return; }
        check_shader(c,dir,key,gpu,usage);
        if !usage.valid {
            let span = usage.diagnostic;
            let error = if span.len == 0 { "invalid WGSL or shader include" }
                        else { c.shader_errors[span.start..span.start+span.len] };
            asset_finding(c,LINT_FORMAT,key,error,true);
        }
        return;
    }
    if ends_with(lower,".png") || ends_with(lower,".jpg") || ends_with(lower,".jpeg") ||
       ends_with(lower,".ktx2") || ends_with(lower,".gtex") {
        let mesh = if usage.on_mesh < 0 { "" } else { asset_key(paths,usage.on_mesh) };
        lint_texture(c,key,raw,mesh);
        return;
    }
    var error: u8[>..] = [];
    let fatal = inspect_asset(c.native_checks,lower,raw,error);
    if error.len != 0 { asset_finding(c,LINT_FORMAT,key,error,fatal); }
}

fn lint_project(root: const u8[:], gpu: bool, device: bool) -> i64, i64 {
    var c = AssetChecks {native_checks: device};
    var manifest: u8[>..] = [];
    let checkout = read_file(str(root,"/pen.json"),manifest);
    if !checkout && !read_file(str(root,"/game.json"),manifest) {
        write_stderr(str("error: missing pen.json or game.json in ",root,"\n"));
        return 0,1;
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let obj,reason = parse_json(manifest,doc,decoded);
    if !obj || !json_is_obj(obj) {
        write_stderr(str("error: invalid game manifest in ",root,": ",reason,"\n"));
        return 0,1;
    }
    if !read_lint_settings(c,json::member(json::member(obj,"assets"),"lints")) {
        write_stderr(str("error: invalid assets.lints in ",root,"\n"));
        return 0,1;
    }
    let started = clock_ns();
    let src = str(root,"/src");
    let parent = if is_dir(str(src,"/assets")) { src[..] } else { root };
    let dir = str(parent,"/assets");
    let game = str(root,if checkout { "/.pen/runtime/game.wasm" } else { "/game.wasm" });
    var paths = AssetPaths {};
    if !asset_files(dir,paths) { write_stderr(str("error: cannot list ",dir,"\n")); return 0,1; }
    {
        let pool = paths.names[..];
        sort(paths.keys) { a,b => compare(pool[a.start..a.start+a.len],pool[b.start..b.start+b.len]) < 0 };
    }
    if !reachable_assets(dir,if file_exists(game) { game[..] } else { "" },paths) {
        write_stderr(str("error: cannot read asset dependencies in ",dir,"\n"));
        return 0,1;
    }
    lint_locales(c,parent);
    var materials = PathSet {};
    var usage: AssetUse[>..] = [];
    usage.resize(paths.keys.len,AssetUse {});
    lint_catalog(c,dir,paths,materials);
    for i in paths.keys.len {
        if ends_with(asset_key(paths,i),".material.json") { lint_material_links(c,dir,paths,i,materials,usage,gpu); }
    }
    for i in paths.keys.len {
        let key = asset_key(paths,i);
        if ends_with(key,".wgsl") { lint_shader_links(c,dir,paths,key,usage); }
    }
    for i in paths.keys.len { lint_file(c,dir,paths,i,usage[i],gpu); }
    report_findings(c,paths.keys.len,clock_ns()-started);
    return c.findings.len-c.errors,c.errors;
}
