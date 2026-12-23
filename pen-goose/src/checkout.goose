// Checkout discovery and explicitly requested native tools. A library may
// have bindings, tests and tools without a runnable game of its own.
import std;
import os;
import json;
import json_parse;
import plugins;
import launcher;
import text_util;
import assets;

fn find_checkout(start: const u8[:], root: u8[>..]&) -> bool {
    var path: u8[>..] = [];
    if !resolve_path(if start.len == 0 { "." } else { start },path) { return false; }
    var n = path.len;
    let prefix = path_root(path);
    while n > prefix {
        if file_exists(str(path[..n],"/pen.json")) { root.append(path[..n]); return true; }
        n = path_dir(path[..n]).len;
    }
    return false;
}

fn checkout_tool(root: const u8[:], name: const u8[:], start: i64) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(root,"/pen.json"),raw) { return plugin_error("tool needs a checkout with pen.json"); }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let config,err = parse_json(raw,doc,decoded);
    if !config { return plugin_error(err); }
    let entry = json::member(json::member(config,"tools"),name);
    if !entry || !json_is_obj(entry) { return plugin_error(str("no tool ",name," in pen.json")); }
    var field .= entry.first;
    while field {
        if field.key != "manifest" && field.key != "bin" { return plugin_error(str("unknown tool field ",field.key)); }
        field .= field.next;
    }
    let file,m = json::as_string(json::member(entry,"manifest"));
    let bin,b = json::as_string(json::member(entry,"bin"));
    if !m || !b || bin.len == 0 || contains(bin,0) || bin[0] == '-' || !safe_relative(file) {
        return plugin_error("expected a checkout-relative manifest and a binary name");
    }
    var manifest: u8[>..] = [];
    if !resolve_path(str(root,"/",file),manifest) || !within_root(manifest,root) || !file_exists(manifest) {
        return plugin_error("tool manifest must be inside the checkout");
    }
    var pipe: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" { return plugin_error("use the pen launcher to run a tool"); }
    child_request("cargo",1,1);
    pipe_field(root);
    pipe_field(manifest);
    pipe_field(bin);
    pipe_field(str(arg_count()-start));
    for i in start..arg_count() {
        var value: u8[>..] = [];
        arg(i,value);
        pipe_field(value);
    }
    let code = child_reply();
    return code == 0 || plugin_error(str("tool ",name," failed (",code,")"));
}

fn tool_command() -> i64 {
    var dir: u8[>..] = [];
    var name: u8[>..] = [];
    var i: i64 = 2;
    while i < arg_count() {
        var value: u8[>..] = [];
        arg(i,value);
        i += 1;
        if value[..] == "--" { break; }
        if value[..] == "--help" || value[..] == "-h" {
            print("Usage: pen tool NAME [--project DIR] [-- ARGS...]");
            return 0;
        }
        if value[..] == "--project" && i < arg_count() && dir.len == 0 { arg(i,dir); i += 1; }
        else if value.len > 0 && value[0] != '-' && name.len == 0 { name.append(value); }
        else { write_stderr("tool: pass a single name and put its arguments after --\n"); return 2; }
    }
    if name.len == 0 { write_stderr("tool: expected a tool name\n"); return 2; }
    var root: u8[>..] = [];
    if !find_checkout(dir,root) { write_stderr("tool: cannot find pen.json\n"); return 1; }
    let ok = checkout_tool(root,name,i);
    finish_compilation();
    return if ok { 0 } else { 1 };
}

// A scaffold can have assets before its owner chooses a language.
fn checkout_compiler(dir: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/pen.json"),raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if json::member(root,"compiler") { return true; }
    return false;
}
