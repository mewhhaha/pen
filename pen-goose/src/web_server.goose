// Development exposes the published guest and data files. Checkout source
// stays with the language plugin. Both players use the same revision files.
import std;
import os;
import json;
import assets;
import asset_graph;
import protocol;
import locale;
import plugins;
import launcher;
import text_util;
import reload;
import http;
import tunables;

fn web_mime(path: const u8[:]) -> const u8[:] {
    if ends_with(path,".js") { return "text/javascript; charset=utf-8"; }
    if ends_with(path,".wasm") { return "application/wasm"; }
    if ends_with(path,".json") { return "application/json"; }
    if ends_with(path,".png") { return "image/png"; }
    if ends_with(path,".jpg") || ends_with(path,".jpeg") { return "image/jpeg"; }
    if ends_with(path,".wgsl") { return "text/plain; charset=utf-8"; }
    return "application/octet-stream";
}

fn web_entry(index: u8[>..]&, path: const u8[:], url: const u8[:]) {
    if index[index.len-1] != '[' { index.push(','); }
    index.push('[');
    json::format_string(index,path);
    index.push(',');
    json::format_string(index,url);
    index.push(']');
}

fn web_translations(source: const u8[:], index: u8[>..]&, names: u8[>..]&) {
    var files: u8[>..] = [];
    var tags: StrSpan[>..] = [];
    translation_files(str(source,"/locales"),files,tags);
    names.push('[');
    for span,i in tags {
        let tag = files[span.start..span.start+span.len];
        if i > 0 { names.push(','); }
        json::format_string(names,tag);
        let path = str("locales/",tag,".json");
        web_entry(index,str("game/src/",path),path);
    }
    names.push(']');
}

// A code-only rebuild needs just the new Wasm. Keep assets uncompressed
// during development so material edits don't trigger a shipping build.
fn development_index(source: const u8[:], build: i64, art: i64, tools: i64, gpu: bool) {
    var files = AssetPaths {};
    if !asset_files(str(source,"/assets"),files) {
        http_text("500 Internal Server Error","cannot read assets");
        return;
    }
    var index = str("{\"build\":",build,",\"assets\":",art,",\"tools\":",tools,",\"gpu\":",if gpu {1} else {0},",\"files\":[");
    web_entry(index,"game/.pen/runtime/game.wasm","game.wasm");
    if tools > 0 { web_entry(index,"game/.pen/runtime/devtools.wasm","devtools.wasm"); }
    for i in files.keys.len {
        let name = asset_key(files,i);
        web_entry(index,str("game/src/assets/",name),str("assets/",name));
    }
    if file_exists(str(source,"/main.scene")) { web_entry(index,"game/src/main.scene","scene.bin"); }
    if file_exists(str(source,"/text.json")) {
        web_entry(index,"game/src/text.json","text.json");
        web_entry(index,"game/src/locales/index.json","locales/index.json");
        var names: u8[>..] = [];
        web_translations(source,index,names);
    }
    index.append("]}");
    http_reply("200 OK","application/json",index);
}

fn web_bake(req: const LocalRequest&, source: const u8[:]) {
    if req.method[..] != "POST" { http_text("405 Method Not Allowed","bake takes a POST"); return; }
    if !req.own_origin || !req.json_body {
        http_text("403 Forbidden","baking takes JSON from this server's own page"); return;
    }
    let file = str(source,"/tunables.json");
    var original: u8[>..] = [];
    var updated: u8[>..] = [];
    var result: u8[>..] = [];
    var path: u8[>..] = [];
    if !resolve_path(file,path) || path[..] != file[..] || !read_file(file,original) {
        http_text("400 Bad Request","cannot read tunables.json");
    } else if !bake_tunables(original,req.body,updated,result) {
        http_text("400 Bad Request",result);
    } else if updated.len > 0 && !write_file_atomic(file,updated) {
        http_text("400 Bad Request","cannot write tunables.json");
    } else { http_text("200 OK",result); }
}

fn web_route(req: const LocalRequest&, root: const u8[:], host: const u8[:], work: const u8[:], gpu: bool) {
    let path = req.path[..];
    let source = str(root,"/src");
    if path == "__pen/bake" { web_bake(req,source); return; }
    if req.method[..] != "GET" { http_text("405 Method Not Allowed","GET required"); return; }
    if path == "__pen/revision" || path == "files.json" {
        let build = dev_revision(work,"build");
        let art = dev_revision(work,"assets");
        let tools = dev_revision(work,"tools");
        if path == "__pen/revision" { http_text("200 OK",str(build+art+tools)); }
        else { development_index(source,build,art,tools,gpu); }
    } else if path.len == 0 || path == "index.html" {
        http_file(host,"index.html","text/html; charset=utf-8");
    } else if path == "development.js" {
        http_reply("200 OK",web_mime(path),embed_file("../web/development.js"));
    } else if path == "player.wasm" || (!contains(path,'/') && ends_with(path,".js")) {
        http_file(host,path,web_mime(path));
    } else if path == "game.wasm" {
        http_file(root,".pen/runtime/game.wasm",web_mime(path));
    } else if path == "devtools.wasm" && dev_revision(work,"tools") > 0 {
        http_file(root,".pen/runtime/devtools.wasm",web_mime(path));
    } else if path == "catalog.json" {
        http_file(source,"assets/catalog.json","application/json");
    } else if path == "scene.bin" {
        http_file(source,"main.scene",web_mime(path));
    } else if path == "assets/saved.json" && !file_exists(str(source,"/",path)) {
        http_reply("200 OK","application/json","{\"format\":\"opaque\"}");
    } else if path == "locales/index.json" && file_exists(str(source,"/text.json")) {
        var index = str("[");
        var names: u8[>..] = [];
        web_translations(source,index,names);
        http_reply("200 OK","application/json",names);
    } else if starts_with(path,"assets/") || path == "text.json" ||
              (starts_with(path,"locales/") && !contains(path[8..],'/') && ends_with(path,".json") && path != "locales/index.json") {
        http_file(source,path,web_mime(path));
    } else { http_text("404 Not Found","file unavailable"); }
}

fn web_host() -> i64 {
    var root: u8[>..] = [];
    var work: u8[>..] = [];
    var exe: u8[>..] = [];
    var gpu = false;
    var port: u32 = FREE_PORT;
    arg(0,exe);
    arg(2,root);
    arg(3,work);
    var i: i64 = 4;
    while i < arg_count() {
        var option: u8[>..] = [];
        arg(i,option);
        if option[..] == "--gpu" { gpu = true; }
        else if option[..] == "--port" {
            let selected,ok = local_port(i+1);
            if !ok { write_stderr("invalid web port\n"); return 2; }
            port = selected;
            i += 1;
        } else { write_stderr(str("unknown web option ",option,"\n")); return 2; }
        i += 1;
    }
    var host: u8[>..] = [];
    if root.len == 0 || work.len == 0 || !file_exists(str(work,"/build")) { return 2; }
    if !resolve_path(str(path_dir(exe),"/browser"),host) || !file_exists(str(host,"/player.wasm")) {
        write_stderr("build the browser player with just pen-goose --web\n"); return 1;
    }
    finish_compilation();
    let bound = local_open(port,"pen web");
    if bound == 0 { return 1; }
    while true {
        var req = LocalRequest {};
        let live,ready = local_request(bound,req);
        if !live { break; }
        if ready { web_route(req,root,host,work,gpu); }
    }
    return 0;
}
