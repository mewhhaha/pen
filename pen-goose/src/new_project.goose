// Project creation belongs to the CLI, outside the shipping runtime.
import std;
import os;
import json;
import assets;
import game_identity;
import launcher;
import plugins;
import text_util;

fn write_scaffold(dir: const u8[:], file: const u8[:], data: const u8[:]) -> bool {
    let path = str(dir,"/",file);
    if write_file(path,data) { return true; }
    write_stderr(str("error: cannot write ",path,"\n"));
    return false;
}

fn cmd_new(dir: const u8[:], name_in: const u8[:], plugin: const u8[:], entry: const u8[:]) -> i64 {
    if (plugin.len > 0 || entry.len > 0) && (!safe_relative(plugin) || contains(plugin,'/') || !safe_relative(entry)) {
        write_stderr("error: use --plugin NAME with --entry RELATIVE_PATH\n");
        return 2;
    }
    let name = if name_in.len > 0 { name_in } else { path_stem(dir) };
    let assets_dir = str(dir,"/src/assets");
    if file_exists(str(dir,"/pen.json")) || is_dir(assets_dir) {
        write_stderr("error: project or assets already exist\n");
        return 1;
    }
    if !ensure_directory(assets_dir) {
        write_stderr("error: cannot create assets directory\n");
        return 1;
    }

    var content: u8[>..] = [];
    content.append("{\n  \"game\": { \"name\": ");
    json::format_string(content, name);
    content.append(", \"title\": ");
    json::format_string(content, name);
    content.append(" }");
    if plugin.len > 0 {
        content.append(",\n  \"compiler\": { \"plugin\": ");
        json::format_string(content,plugin);
        content.append(", \"entry\": ");
        json::format_string(content,entry);
        content.append(" }");
    }
    content.append("\n}\n");
    if !write_scaffold(dir,"pen.json",content) { return 1; }
    if !write_scaffold(assets_dir,"catalog.json",
        "{\n  \"meshes\": [\"quad.mesh.json\"],\n  \"materials\": [\"fill.material.json\"],\n  \"sounds\": []\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"quad.mesh.json",
        "{\n  \"positions\": [-1, 0, -1, 1, 0, -1, 1, 0, 1, -1, 0, 1],\n  \"normals\": [0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0],\n  \"uvs\": [0, 0, 1, 0, 1, 1, 0, 1],\n  \"indices\": [0, 2, 1, 0, 3, 2]\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"fill.material.json",
        "{\n  \"shader\": \"fill.wgsl\",\n  \"color\": [1, 1, 1, 1],\n  \"lighting\": \"unlit\"\n}\n") { return 1; }
    if !write_scaffold(assets_dir,"fill.wgsl",
        "@fragment fn fragment() -> @location(0) vec4f { return vec4f(1.0, 1.0, 1.0, 1.0); }\n") { return 1; }

    print("created new Pen project in ", dir, " (name=", name, ")");
    return 0;
}

// Optional starter for the repository's Squid plugin. The session, player
// and default project scaffold have no dependency on a language checkout.
const SQUID_GOOSE: const u8[:] = "compiler-goose/build/squidc-goose";
const SQUID_WINDOWS: const u8[:] = "compiler-goose/build/squidc-goose.exe";
const SQUID_PACKED: const u8[:] = "generated/compiler/squidc.gz";

fn compiler_at(dir: const u8[:]) -> const u8[:] {
    if file_exists(str(dir,"/std/prelude.sq")) {
        if path_root(dir) == 3 && file_exists(str(dir,"/",SQUID_WINDOWS)) { return SQUID_WINDOWS; }
        if file_exists(str(dir,"/",SQUID_GOOSE)) { return SQUID_GOOSE; }
        if file_exists(str(dir,"/",SQUID_PACKED)) { return SQUID_PACKED; }
    }
    return "";
}

fn find_squid(dir: const u8[:], given: const u8[:], root: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    if given.len > 0 { path.append(given); }
    else { let _ = env("PEN_SQUID",path); }
    if path.len > 0 {
        if path_root(dir) == 3 {
            for i in path.len { if path[i] == 92 { path[i] = '/'; } }
        }
        return resolve_path(path,root) && compiler_at(root).len > 0;
    }
    let prefix = path_root(dir);
    var parent = path_dir(dir);
    loop {
        path_join(parent,"squid-lang",path);
        if compiler_at(path).len > 0 { return resolve_path(path,root); }
        if parent.len <= prefix { return false; }
        parent = path_dir(parent);
    }
}

fn relative_checkout(from: const u8[:], target: const u8[:], out: u8[>..]&) {
    let prefix = path_root(from);
    // A project and its compiler can live on different Windows drives.
    if !starts_with(target,from[..prefix]) { out.append(target); return; }
    var parent = from;
    while !within_root(target,parent) {
        if out.len > 0 { out.push('/'); }
        out.append("..");
        parent = path_dir(parent);
    }
    if target.len > parent.len {
        if out.len > 0 { out.push('/'); }
        out.append(target[if parent.len == prefix { prefix } else { parent.len+1 }..]);
    }
    if out.len == 0 { out.push('.'); }
}

fn squid_starter(dir: const u8[:], given: const u8[:], name_in: const u8[:]) -> i64 {
    var entries: u8[>..] = [];
    if file_exists(dir) || (is_dir(dir) && (!list_dir(dir,entries) || entries.len != 0)) {
        write_stderr("error: the starter needs an empty project directory\n");
        return 1;
    }
    var plugin: u8[>..] = [];
    if !locate_plugin(dir,"squid",null,plugin) { return 1; }
    var root: u8[>..] = [];
    if !ensure_directory(dir) || !resolve_path(dir,root) { return 1; }
    var checkout: u8[>..] = [];
    if !find_squid(root,given,checkout) {
        write_stderr("error: pass --squid DIR or set PEN_SQUID to a Squid checkout with std/prelude.sq and a compiler\n");
        return 1;
    }
    var name: u8[>..] = [];
    if name_in.len > 0 { name.append(name_in); } else { default_game_name(root,name); }
    if !valid_game_name(name) { write_stderr("error: invalid game name\n"); return 1; }
    var relative: u8[>..] = [];
    relative_checkout(root,checkout,relative);
    let compiler_path = compiler_at(checkout);
    let library = str(relative,"/std");
    var content: u8[>..] = [];
    content.append("{\n  \"game\": { \"name\": ");
    json::format_string(content,name);
    content.append(", \"title\": ");
    json::format_string(content,name);
    content.append(" },\n  \"plugins\": {\n    \"squid\": {\n      \"read\": [");
    json::format_string(content,library);
    content.append("],\n      \"run\": { \"squidc\": ");
    json::format_string(content,str(relative,"/",compiler_path));
    content.append(" }\n    }\n  },\n  \"compiler\": {\n    \"plugin\": \"squid\",\n    \"settings\": {\n      \"std\": ");
    json::format_string(content,library);
    content.append(",\n      \"runtimeIndexChecks\": true");
    content.append(",\n      \"imports\": { \"pen/\": \"pen/\" },\n      \"nativeAssets\": { \"roots\": [\"src\"] }\n    }\n  }\n}\n");
    if !ensure_directory(str(root,"/src/assets")) || !ensure_directory(str(root,"/tests")) { return 1; }
    var readme: u8[>..] = [];
    format_replaced(readme,embed_file("../../crates/pen/templates/new/README.md"),"${TITLE}",name);
    if !write_scaffold(root,"pen.json",content) ||
       !write_scaffold(root,".gitignore",embed_file("../../crates/pen/templates/new/.gitignore")) ||
       !write_scaffold(root,"README.md",readme) ||
       !write_scaffold(root,"AGENTS.md",embed_file("../../crates/pen/templates/new/AGENTS.md")) ||
       !write_scaffold(root,"src/main.sq",embed_file("../../crates/pen/templates/new/src/main.sq")) ||
       !write_scaffold(root,"src/game.sq",embed_file("../../crates/pen/templates/new/src/game.sq")) ||
       !write_scaffold(root,"src/assets/catalog.json",embed_file("../../crates/pen/templates/new/src/assets/catalog.json")) ||
       !write_scaffold(root,"src/assets/cube.mesh.json",embed_file("../../crates/pen/templates/new/src/assets/cube.mesh.json")) ||
       !write_scaffold(root,"src/assets/cube.material.json",embed_file("../../crates/pen/templates/new/src/assets/cube.material.json")) ||
       !write_scaffold(root,"src/assets/lit.wgsl",embed_file("../../crates/pen/templates/new/src/assets/lit.wgsl")) ||
       !write_scaffold(root,"tests/game.sq",embed_file("../../crates/pen/templates/new/tests/game.sq")) { return 1; }
    if !run_plugin(root,"","",false,false) { return 1; }
    print("created new Pen project in ",dir," (name=",name,")");
    return 0;
}
