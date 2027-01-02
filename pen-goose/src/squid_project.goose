// Squid project protocol v1. Keep a single compiler open across overlays,
// including rejections, which do not advance the accepted revision.
import std;
import os;
import json;
import text_util;
import json_parse;
import wasm_vm;
import plugin_component;
import plugin_process;
import launcher;

root struct SquidProject {
    sources: u8[>..] = [],
    payload: u8[>..] = [],
    child: i64 = 0,
    id: i64 = 0,
    revision: i64 = 0,
    epoch: u8[>..] = [],
    native_assets: bool = false,
}

fn sq_string(n: json::Node?, key: const u8[:]) -> const u8[:] {
    let v,_ = json::as_string(json::member(n,key));
    return v;
}

fn sq_number(n: json::Node?, key: const u8[:]) -> i64 {
    let v,ok = json::as_i64(json::member(n,key));
    return if ok { v } else { -1 };
}

fn sq_read(p: const SquidProject&, bytes: u8[>..]&, n: i64, deadline: i64) -> bool {
    while bytes.len < n {
        let ms = (deadline-clock_ns())/1000000;
        var chunk: u8[>..] = [];
        if ms <= 0 { return plugin_error("compiler call exceeded deadline"); }
        let count = child_receive(p.child,ms,min(1048576,n-bytes.len),chunk);
        if count == CHILD_TIMEOUT { return plugin_error("compiler call exceeded deadline"); }
        if count <= 0 {
            var tail: u8[>..] = [];
            child_tail(p.child,1000,tail);
            return plugin_error(str("Squid compiler closed its output: ",tail));
        }
        bytes.append(chunk);
    }
    return true;
}

fn sq_exchange(p: SquidProject&, kind: const u8[:], fields: const u8[:], payload: const u8[:],
               meta: u8[>..]&, body: u8[>..]&) -> bool {
    let ms = compiler.timeout*1000;
    let deadline = clock_ns()+ms*1000000;
    if kind != "hello" {
        p.id += 1;
        var frame: u8[>..] = [];
        frame.resize(8,0);
        format(frame,"{\"kind\":\"",kind,"\",\"id\":",p.id);
        if kind != "open" {
            frame.append(",\"epoch\":"); json::format_string(frame,p.epoch);
            format(frame,",\"revision\":",p.revision);
        }
        frame.append(fields);
        frame.push('}');
        if frame.len-8 > 1048576 || frame.len+payload.len > 67108864 { return plugin_error("oversize compiler request"); }
        mem_w32(frame,0,(frame.len-8) as u32);
        mem_w32(frame,4,payload.len as u32);
        frame.append(payload);
        if child_send(p.child,ms,frame) != 0 { return plugin_error("cannot send compiler request"); }
    }
    var header: u8[>..] = [];
    if !sq_read(p,header,8,deadline) { return false; }
    let a = mem_r32(header,0) as i64;
    let b = mem_r32(header,4) as i64;
    if a < 1 || a > 1048576 || a+b+8 > 67108864 || (kind != "build" && b != 0) {
        return plugin_error("invalid compiler frame length");
    }
    meta.clear();
    body.clear();
    if !sq_read(p,meta,a,deadline) || !sq_read(p,body,b,deadline) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(meta,nodes,decoded);
    if !root { return plugin_error(err); }
    if sq_string(root,"kind") != kind || (kind != "hello" && sq_number(root,"id") != p.id) {
        return plugin_error(str("unexpected compiler reply: ",meta));
    }
    if kind == "hello" { return true; }
    let epoch = sq_string(root,"epoch");
    if kind == "open" { p.epoch.append(epoch); }
    let success,valid = json::as_bool(json::member(root,"success"));
    if kind == "build" {
        if !valid { return plugin_error("missing compiler success flag"); }
        if success { p.revision += 1; }
    }
    return (epoch.len > 0 && epoch == p.epoch[..] && sq_number(root,"revision") == p.revision) ||
        plugin_error("wrong compiler epoch or revision");
}

fn sq_path(out: u8[>..]&, path: const u8[:]) -> bool {
    if path.len == 0 || contains(path,0) { return plugin_error("invalid Squid project path"); }
    if path_root(path) > 0 { json::format_string(out,path); }
    else { json::format_string(out,str(compiler.root_dir,"/",path)); }
    return true;
}

fn sq_assets(out: u8[>..]&, assets: json::Node?) -> bool {
    out.append(",\"nativeAssets\":{\"roots\":[");
    let roots = json::member(assets,"roots");
    if roots {
        if !json_is_arr(roots) { return false; }
        var root .= roots.first;
        while root {
            let path,ok = json::as_string(root);
            if !ok || !sq_path(out,path) { return false; }
            root .= root.next;
            if root { out.push(','); }
        }
    }
    out.append("],\"imports\":[");
    let imports = json::member(assets,"imports");
    if imports {
        if !json_is_arr(imports) { return false; }
        var item .= imports.first;
        while item {
            out.push('{');
            var field .= item.first;
            while field {
                json::format_string(out,field.key); out.push(':');
                if field.key == "module" || field.key == "path" {
                    let path,ok = json::as_string(field);
                    if !ok || !sq_path(out,path) { return false; }
                } else if !write_json_value(field,out,0,false) { return false; }
                field .= field.next;
                if field { out.push(','); }
            }
            out.push('}');
            item .= item.next;
            if item { out.push(','); }
        }
    }
    out.append("]}");
    return true;
}

fn sq_open(p: SquidProject&, settings: const u8[:], stage: const u8[:] = "") -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let config,err = parse_json(settings,nodes,decoded);
    if !config { return plugin_error(err); }
    var args = str("serve-project\0");
    var argc: i64 = 1;
    let flags: const u8[:][3] = ["parallelDispatch","runtimeIndexChecks","testMode"];
    let opts: const u8[:][3] = ["--no-parallel-dispatch","--runtime-index-checks","--test"];
    for field,i in flags {
        let node = json::member(config,field);
        if !node { continue; }
        let value,ok = json::as_bool(node);
        if !ok { return plugin_error(str("expected boolean for ",field)); }
        if value != (i == 0) { args.append(opts[i]); args.push(0); argc += 1; }
    }
    if stage.len > 0 && !json::member(config,"testMode") { args.append("--test\0"); argc += 1; }
    let numbers: const u8[:][2] = ["semanticWorkers","inferenceBudget"];
    for field,i in numbers {
        if !json::member(config,field) { continue; }
        let n = sq_number(config,field);
        if n < 1 || n > 4294967295 || (i == 0 && n > 16) { return plugin_error(str("invalid ",field)); }
        format(args,if i == 0 { "--semantic-workers" } else { "--inference-budget" },"\0",n,"\0");
        argc += 2;
    }
    let program = sq_string(config,"program");
    var error: u8[>..] = [];
    let vars = str("SQUID_CACHE_DIR=",compiler.cache,"\0");
    if !spawn_program(if program.len == 0 { "squidc" } else { program },vars,1,args,argc,error) || error.len > 0 {
        return plugin_error(str("starting the Squid compiler: ",error));
    }
    p.child = compiler.children.len;
    var meta: u8[>..] = [];
    var body: u8[>..] = [];
    if !sq_exchange(p,"hello","","",meta,body) { return false; }
    {
        var hello_nodes: json::Node[>..] = [];
        var pool: u8[>..] = [];
        let hello,_ = parse_json(meta,hello_nodes,pool);
        let id = sq_string(hello,"compilerIdentity");
        if sq_string(hello,"protocol") != "squid-project" || sq_number(hello,"version") != 1 ||
            sq_number(hello,"maxFrameBytes") != 67108864 || id.len != 64 { return plugin_error("invalid Squid compiler hello"); }
        let expected = sq_string(config,"expectedIdentity");
        if expected.len > 0 && expected != id { return plugin_error(str("unexpected compiler identity ",id)); }
    }
    var open = str(",\"version\":1,\"entry\":");
    json::format_string(open,if stage.len > 0 { stage } else { compiler.entry[..] });
    let std_root = sq_string(config,"std");
    let paths: const u8[:][3] = ["std","prelude","dependencies"];
    for key,i in paths {
        open.push(',');
        json::format_string(open,if i == 0 { "stdRoot" } else { key });
        open.push(':');
        let path = sq_string(config,key);
        if path.len > 0 {
            if !sq_path(open,path) { return false; }
        } else if i == 1 && !json::member(config,key) && std_root.len > 0 {
            if !sq_path(open,str(std_root,"/prelude.sq")) { return false; }
        } else { open.append("null"); }
    }
    open.append(",\"imports\":[");
    let imports = json::member(config,"imports");
    if imports {
        if !json_is_obj(imports) { return plugin_error("expected imports object"); }
        var item .= imports.first;
        while item {
            let path,ok = json::as_string(item);
            if !ok || !ends_with(item.key,"/") { return plugin_error("invalid Squid import"); }
            open.append("{\"prefix\":"); json::format_string(open,item.key);
            open.append(",\"root\":");
            if !sq_path(open,path) { return false; }
            open.push('}');
            item .= item.next;
            if item { open.push(','); }
        }
    }
    open.push(']');
    let options: const u8[:][2] = ["storage","codegenTier"];
    for key in options {
        let val = raw_field(settings,key);
        if json::member(config,key) && val != "null" { format(open,",\"",key,"\":",val); }
    }
    let assets = json::member(config,"nativeAssets");
    if assets && stage.len == 0 {
        if !sq_assets(open,assets) { return plugin_error("invalid nativeAssets"); }
        p.native_assets = true;
    }
    return sq_exchange(p,"open",open,"",meta,body);
}

fn sq_close(p: SquidProject&) -> bool {
    var meta: u8[>..] = [];
    var body: u8[>..] = [];
    if !sq_exchange(p,"close","","",meta,body) { return false; }
    child_signal(p.child,10000,"close");
    child_request("wait",p.child,10000);
    let code = child_reply();
    child_signal(p.child,1000,"drop");
    return code == 0 || plugin_error("Squid compiler failed on closing");
}
