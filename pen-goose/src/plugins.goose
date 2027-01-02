// Canonical wasm32 bindings for wit/pen-plugin.wit. Resolve
// component lifts or use the export names of a bare core reactor.
import std;
import dev_log;
import os;
import json;
import json_parse;
import assets;
import wasm_dec;
import wasm_vm;
import text_util;
import diagnostics;
import protocol;
import guest;
import generator;
import plugin_abi;
import plugin_lifts;
import plugin_core;
import plugin_component;
import plugin_session;
import plugin_child;
import runtime.store;
import component.indirect;
import component.instance;
import wasi.context;
import component.linker;
import plugin_wasi;
import plugin_json;
import plugin_process;
import squid_project;
import squid_bindings;

import launcher;

const GENERATE: const u8[:] = "pen:plugin/codegen@0.4.0#generate";
fn plugin_version(name: const u8[:]) -> bool {
    if starts_with(name, "pen:plugin/") || starts_with(name, "[export]pen:plugin/") {
        if !ends_with(name, "@0.4.0") { return plugin_error(str("expected pen:plugin@0.4.0, got ", name)); }
    }
    return true;
}

// Resolve the reactor implementing the requested interface and its
// private core dependencies before instantiating any of them.
fn plugin_decode(data: const u8[:], iface: const u8[:], m: WasmModule&, graph: PluginGraph&) -> bool {
    if data.len < 8 || mem_r32(data,0) != 0x6d736100 { return plugin_error("expected Wasm plugin"); }
    var start: i64 = 0;
    var end = data.len;
    var lifted = false;
    var route = ForwardRoute {};
    while mem_r32(data,start+4) == 0x1000d {
        let base = start;
        let src = data[base..end];
        var r = Rdr { pos: 8, end: src.len, bad: false };
        let local = if route.iface.len == 0 { iface } else { data[route.iface.start..route.iface.start+route.iface.len] };
        let compiler_name = if route.compiler.len == 0 { "pen:plugin/compiler@0.4.0" }
                            else { data[route.compiler.start..route.compiler.start+route.compiler.len] };
        var exported = false;
        var has_core_instance = false;
        var nested = false;
        var imports = false;
        var modules: ReactorModule[>..] = [];
        while r.pos < r.end {
            let id = r_u8(src, r);
            let n = r_uleb(src, r);
            if r.bad || n > (r.end - r.pos) as u64 { return plugin_error("truncated component"); }
            let next = r.pos + (n as i64);
            if id == 1 { modules.push(ReactorModule { first: r.pos, end: next }); }
            if id == 2 { has_core_instance = true; }
            if id == 4 { nested = true; }
            if id == 10 { imports = true; }
            if id == 11 {
                var ex = Rdr { pos: r.pos, end: next, bad: false };
                let count = r_uleb(src, ex);
                if ex.bad || count > n { return plugin_error("invalid component exports"); }
                for _ in count as i64 {
                    let name,_,instance = component_instance_export(src,ex);
                    if ex.bad { return plugin_error("invalid component export"); }
                    if base == 0 && !plugin_version(name) { return false; }
                    if instance && name == local { exported = true; }
                }
                if ex.pos != next { return plugin_error("invalid component exports"); }
            }
            r.pos = next;
        }
        if !exported { return plugin_error(str("component does not expose ",iface)); }
        // A forwarding wrapper can pass its host arguments directly.
        // Sibling dependencies require instantiating the whole graph.
        var first: i64 = 0;
        var last: i64 = 0;
        if !has_core_instance && !(nested && !imports) {
            first,last = forwarding_component(data,base,end,local,compiler_name,route);
        }
        if nested && (!imports || route.composed) {
            graph.component = StrSpan {base,end-base};
            graph.iface = route.iface;
            // Method spans can refer to an outer wrapper. Copy just the
            // projected names so a session does not duplicate the module.
            for method in route.methods {
                var mapped = method;
                mapped.inner.start = graph.names.len;
                graph.names.append(data[method.inner.start..method.inner.start+method.inner.len]);
                mapped.outer.start = graph.names.len;
                graph.names.append(data[method.outer.start..method.outer.start+method.outer.len]);
                graph.methods.push(mapped);
            }
            if imports && !graph_services(graph,data,route) { return plugin_error("unsupported component services"); }
            return true;
        }
        if !has_core_instance {
            if last-first < 8 || mem_r32(data,first) != 0x6d736100 || mem_r32(data,first+4) != 0x1000d {
                return plugin_error(str("invalid or unsupported component forwarding for ",iface));
            }
            start = first;
            end = last;
            continue;
        }
        if !decode_lifted(data,base,end,route.methods,iface,local,compiler_name,modules,m) {
            return plugin_error(str("invalid or unsupported canonical bindings for ",iface));
        }
        // A private name is meaningful only in the innermost component.
        // Resolve imports against the public arguments before dispatch.
        if base != 0 {
            for i in m.imports.len {
                let name = mod_str(m,m.imports[i].mod_span);
                if name == "[export]pen:plugin/compiler@0.4.0" { continue; }
                let arg = forwarded_import(data,route,name);
                if !arg.imported { return plugin_error("missing forwarded import"); }
                if arg.method_count != 0 {
                    let key = mod_str(m,m.imports[i].name_span);
                    let start = arg.method_start;
                    let method = forwarded_method(data,route.groups[start..start+arg.method_count],key);
                    if method.owner < 0 { return plugin_error("missing forwarded method"); }
                    let binding = method.inner;
                    let field = mod_push_str(m,data[binding.start..binding.start+binding.len]);
                    m.imports[i].name_span = field;
                }
                let host = arg.host;
                let label = mod_push_str(m,data[host.start..host.start+host.len]);
                m.imports[i].mod_span = label;
            }
        }
        lifted = true;
        break;
    }
    if !lifted && !decode_wasm_module(data[start..end], m) { return plugin_error(m.err); }
    if !normalize_reactor(m) { return plugin_error("conflicting plugin export names"); }
    if !lifted {
        let common = mod_find_export(m,"cabi_realloc",0);
        let incoming = mod_find_export(m,"cabi_import_realloc",0);
        let outgoing = mod_find_export(m,"cabi_export_realloc",0);
        for i in m.imports.len { m.imports[i].canonical.realloc = if incoming >= 0 { incoming } else { common }; }
        for i in m.exports.len { m.exports[i].canonical.realloc = if outgoing >= 0 { outgoing } else { common }; }
    }
    for imp in m.imports {
        if !plugin_version(mod_str(m, imp.mod_span)) { return false; }
        if imp.kind != 0 { return plugin_error("expected a reactor with private memory and tables"); }
    }
    return m.has_mem && mod_find_export(m, "memory", 2) == 0 && !m.has_start;
}

fn plugin_import(vm: WasmVm&, m: const WasmModule&, may_leave: bool = true) -> bool {
    let index = if m.graph_start >= 0 { vm.yield_func_idx } else { m.funcs[vm.yield_func_idx].import_idx };
    let imp = m.imports[index];
    if imp.lowered && !may_leave { return plugin_error("cannot leave component instance"); }
    let ns = mod_str(m, imp.mod_span);
    let name = mod_str(m, imp.name_span);
    let a = vm.yield_args;
    let encoding = imp.canonical.encoding;
    if ns == "pen:plugin/log@0.4.0" && name == "write" && a.len == 3 {
        let p = u32v(a[1]) as i64;
        let n = u32v(a[2]) as i64;
        let message,valid = read_string(vm.mem,p,n,encoding);
        if !valid { return false; }
        plugin_message(message,a[0] != 0);
        return true;
    }
    if starts_with(ns,"wasi:") {
        // Returning a list can enter the reactor allocator again.
        var args: u64[4] = [0;4];
        let count = a.len;
        if count <= args.len {
            for i in count { args[i] = a[i]; }
            if wasi_import(vm,m,ns,name,args[..count],encoding) { return true; }
        }
        return plugin_error(str("failed or unsupported WASI call ",ns,".",name));
    }
    if ns == "pen:plugin/guest@0.4.0" && name == "run-u32-packet" {
        return plugin_generator(encoding,vm,m,a);
    }
    if ns == "pen:plugin/files@0.4.0" { return plugin_files(encoding,vm,m,name,a); }
    if compiler.enabled || ns == "pen:plugin/process@0.4.0" { return compiler_import(encoding,vm,m,ns,name); }
    return plugin_error(str("unsupported import ", ns, ".", name));
}

fn plugin_call(vm: WasmVm&, m: const WasmModule&, name: const u8[:], args: const u64[:], results: i64) -> i64 {
    return plugin_invoke(vm,m,mod_find_export(m,name,0),name,args,results);
}

fn plugin_invoke(vm: WasmVm&, m: const WasmModule&, idx: i64, name: const u8[:], args: const u64[:], results: i64) -> i64 {
    // Canonical allocation and post-return execute inside the component.
    // They cannot call a lowered import while arguments or results are live.
    let may_leave = name != "cabi_realloc" && !starts_with(name,"cabi_post_");
    if m.graph_start >= 0 {
        return invoke_graph(vm,m,idx,name,args,results) { v,mod => plugin_import(v,mod,may_leave) };
    }
    if idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import {
        let _ = plugin_error(str("missing export ", name));
        return -1;
    }
    let ty = m.types[m.funcs[idx].type_idx];
    var valid = ty.param_len == args.len && ty.res_len == results;
    for i in ty.param_len { if m.type_pool[ty.param_start+i] != VT_I32 { valid = false; } }
    for i in ty.res_len { if m.type_pool[ty.res_start+i] != VT_I32 { valid = false; } }
    if !valid {
        let _ = plugin_error(str("wrong signature for ", name));
        return -1;
    }
    var out: u64[>..] = [];
    var status = vm_call_nested(vm, m, idx, args, out);
    if status == VM_YIELD_HOST {
        while status == VM_YIELD_HOST {
            if !plugin_import(vm,m,may_leave) { return -1; }
            status = vm_run(vm, m, 0);
        }
        if status == VM_DONE && results == 1 { out.push(vm_pop(vm)); }
    }
    if status != VM_DONE {
        let _ = plugin_error(str(name, " trapped: ", vm.trap_msg));
        return -1;
    }
    return if results == 0 { 0 } else { u32v(out[0]) as i64 };
}

fn plugin_string(vm: WasmVm&, m: const WasmModule&, options: CanonicalOptions, data: const u8[:], args: u64[>..]&) -> bool {
    let encoding = options.encoding;
    var converted: u8[>..] = [];
    let size = if encoding == 0 { data.len } else { canonical_string(data,encoding,converted) };
    let bytes = if encoding == 0 { data } else { converted[..] };
    let alignment: i64 = if encoding == 0 { 1 } else { 2 };
    let alloc: u64[4] = [0,0,alignment as u64,bytes.len as u64];
    let p = plugin_invoke(vm,m,options.realloc,"cabi_realloc",alloc,1);
    if p < 0 || p%alignment != 0 || p+bytes.len > vm.mem.len { return false; }
    copy_from(vm.mem[p..p+bytes.len],bytes);
    args.push(p as u64);
    args.push(size as u64);
    return true;
}

fn plugin_list(mem: const u8[:], p: i64, stride: i64) -> i64, i64, bool {
    if p < 0 || p + 8 > mem.len { return 0, 0, false; }
    let start = mem_r32(mem,p) as i64;
    let n = mem_r32(mem,p+4) as i64;
    return start, n, start + n*stride <= mem.len;
}

fn plugin_text(mem: const u8[:], encoding: u8, p: i64) -> u8[>..],bool {
    var text: u8[>..] = [];
    if p < 0 || p+8 > mem.len { return text,false; }
    let raw,ok = read_string(mem,mem_r32(mem,p) as i64,mem_r32(mem,p+4) as i64,encoding);
    text.append(raw);
    return text,ok;
}

// Copy before post-return. Validate the entire change set before writing.
fn plugin_outputs(encoding: u8, mem: const u8[:], p: i64, pool: u8[>..]&, files: Generated[>..]&) -> bool {
    if p < 0 || p+12 > mem.len { return false; }
    if mem[p] == 1 {
        let msg, ok = plugin_text(mem,encoding, p+4);
        return plugin_error(if ok { msg } else { "invalid error" });
    }
    if mem[p] != 0 { return false; }
    for k in 2 {
        let stride: i64 = if k == 0 { 16 } else { 8 };
        let base, n, ok = plugin_list(mem,p+4+8*k,stride);
        if !ok || n > MAX_PLUGIN_FILES { return false; }
        for i in n {
            let at = base+i*stride;
            let name, valid = plugin_text(mem,encoding,at);
            if !valid { return plugin_error("invalid generated file path"); }
            if k == 0 {
                let contents,good = plugin_text(mem,encoding,at+8);
                if !good || !add_generated(pool,files,name,contents,false) { return false; }
            } else if !add_generated(pool,files,name,"",true) { return false; }
        }
    }
    return true;
}

fn apply_outputs(dir: const u8[:], pool: const u8[:], files: const Generated[:], check: bool) -> bool {
    var stale = false;
    var path: u8[>..] = [];
    for f in files {
        path_join(dir, pool[f.path.start..f.path.start+f.path.len], path);
        let data = pool[f.data.start..f.data.start+f.data.len];
        var old: u8[>..] = [];
        if f.remove {
            if !file_exists(path) { continue; }
        } else if read_file(path,old) && old[..] == data { continue; }
        if check {
            write_stderr(str("stale generated file: ", path, "\n"));
            stale = true;
        } else if f.remove {
            if !delete_file(path) { return plugin_error(str("cannot remove ", path)); }
        } else if !ensure_directory(path_dir(path)) || !write_file_atomic(path,data) {
            return plugin_error(str("cannot write ", path));
        }
    }
    return !stale;
}

// A checkout can pin a module. Otherwise search the same installed and
// development locations, then the checkout's plugin directory.
fn locate_plugin(dir: const u8[:], name: const u8[:], config: json::Node?, path: u8[>..]&) -> bool {
    let source = json::member(config,"wasm");
    if source {
        let wasm, ok = json::as_string(source);
        if !ok || wasm.len == 0 || contains(wasm,0) { return plugin_error("invalid plugin wasm path"); }
        if path_root(wasm) > 0 { path.clear(); path.append(wasm); }
        else { path_join(dir,wasm,path); }
        return true;
    }
    let file = str(name,".wasm");
    var installed: u8[>..] = [];
    if env("PEN_PLUGINS",installed) && installed.len > 0 {
        path_join(installed,file,path);
        if file_exists(path) { return true; }
    }
    var exe: u8[>..] = [];
    arg(0,exe);
    let bin = path_dir(exe);
    path_join(bin,str("plugins/",file),path);
    if file_exists(path) { return true; }
    path_join(dir,str("plugins/",file),path);
    if file_exists(path) { return true; }
    return plugin_error(str("cannot find ",file,"; set PEN_PLUGINS or plugins.",name,".wasm in pen.json"));
}

// Each public operation starts in a fresh store. Reuse the VM's backing
// storage and the compiled module, never resources from a previous store.
fn reset_plugin_resources(timeout: i64) {
    // The launcher keeps exit statuses by id. Do not reuse ids across stores.
    while compiler.first_child < compiler.children.len {
        let i = compiler.first_child;
        if compiler.children[i].alive {
            child_request("drop",i+1,timeout*1000);
            compiler.children[i].alive = false;
            flush_stdout();
        }
        compiler.first_child += 1;
    }
    compiler.has_session = false;
    reset_wasi();
}

fn start_reactor(vm: WasmVm&, m: const WasmModule&, timeout: i64) -> bool {
    reset_plugin_resources(timeout);
    vm.deadline_ns = clock_ns()+timeout*1000000000;
    if m.graph_start >= 0 {
        vm.mem.clear();
        return start_providers(m,vm.deadline_ns) { v,mod => plugin_import(v,mod) };
    }
    if !vm_instantiate(vm,m) { return plugin_error("cannot instantiate plugin reactor"); }
    return mod_find_export(m,"cm32p2_initialize",0) < 0 ||
           plugin_call(vm,m,"cm32p2_initialize",[],0) == 0;
}

fn run_plugin(dir: const u8[:], schema_path: const u8[:], output: const u8[:], check: bool, compile: bool) -> bool {
    var path: u8[>..] = [];
    path_join(dir,"pen.json",path);
    var manifest: u8[>..] = [];
    if !read_file(path,manifest) { return plugin_error(str("cannot read ",path)); }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = parse_json(manifest,nodes,decoded);
    if !root { return plugin_error(err); }
    let name, selected = json::as_string(json::member(json::member(root,"compiler"),"plugin"));
    if !selected || !safe_relative(name) || contains(name,'/') { return plugin_error("missing or invalid compiler.plugin"); }
    let config = json::member(json::member(root,"plugins"),name);
    if config && !json_is_obj(config) { return plugin_error(str("invalid plugin configuration for ", name)); }
    var built_in = name == "squid" && !json::member(config,"wasm");
    var installed: u8[>..] = [];
    if built_in && env("PEN_PLUGINS",installed) && installed.len > 0 {
        built_in = !file_exists(str(installed,"/squid.wasm"));
    }
    var bytes: u8[>..] = [];
    if !built_in {
        if !locate_plugin(dir,name,config,path) { return false; }
        if !read_file(path,bytes) { return plugin_error(str("cannot read ", path)); }
    }
    var schema: u8[>..] = [];
    if !compile {
        if schema_path.len == 0 { schema.append(embed_file("../../protocol/schema.json")); }
        else if !read_file(schema_path,schema) { return plugin_error(str("cannot read ",schema_path)); }
    }
    var m = WasmModule {};
    var vm = WasmVm {};
    let iface = if compile { "pen:plugin/compiler@0.4.0" } else { "pen:plugin/codegen@0.4.0" };
    var host = wcomp::ComponentLinker {};
    var io = wwasi::Preview2 {};
    var graph = PluginGraph {host:host,io:io,..};
    if !built_in && !plugin_decode(bytes,iface,m,graph) { return plugin_error("cannot decode plugin reactor"); }
    var timeout: i64 = 300;
    let limit = json::member(config,"timeout");
    if limit {
        let value, ok = json::as_i64(limit);
        if !ok || value < 1 || value > 86400 { return plugin_error("invalid plugin timeout"); }
        timeout = value;
    }
    let grants = raw_field(raw_field(manifest,"plugins"),name);
    compiler.grants.clear();
    compiler.root_dir.clear();
    compiler.root_paths.clear();
    compiler.roots.clear();
    compiler.grants.append(grants);
    if !resolve_path(dir,compiler.root_dir) || !is_dir(compiler.root_dir) {
        return plugin_error("cannot resolve checkout directory");
    }
    if !configure_read_roots() { return false; }
    compiler.timeout = timeout;
    compiler.cache.clear();
    plugin_cache_path(name,compiler.cache);
    let choice = json::member(root,"compiler");
    var settings: u8[>..] = [];
    if !plugin_json(raw_field(raw_field(manifest,"compiler"),"settings"),settings) {
        return plugin_error("invalid compiler settings");
    }
    if settings[..] == "null" { settings.clear(); settings.append("{}"); }
    if compile {
        compiler.squid_hints = name == "squid";
        let entry_node = json::member(choice,"entry");
        let entry,has_entry = json::as_string(entry_node);
        if entry_node && !has_entry { return plugin_error("invalid compiler.entry"); }
        var tools_entry: u8[>..] = [];
        if compiler.check_devtools || compiler.tools_only {
            let tools = json::member(choice,"devtools");
            if tools {
                let path,ok = json::as_string(tools);
                if !ok || !safe_relative(path) { return plugin_error("invalid compiler.devtools"); }
                tools_entry.append(path);
            } else if file_exists(str(dir,"/devtools/main.sq")) {
                tools_entry.append("devtools/main.sq");
            } else { tools_entry.append("src/devtools/main.sq"); }
            if !file_exists(str(dir,"/",tools_entry)) { tools_entry.clear(); }
        }
        let target = str(dir,"/.pen/runtime/devtools.wasm");
        if compiler.tools_only {
            if tools_entry.len == 0 { return true; }
            return compile_project(vm,m,bytes,graph,dir,tools_entry,settings,
                if output.len == 0 { target } else { output },timeout);
        }
        if !compile_project(vm,m,bytes,graph,dir,if has_entry { entry } else { "src/main.sq" },
            settings,output,timeout) { return false; }
        compiler.game_build = compiler.last_build;
        if tests_request.enabled && !tests_request.session && tests_request.paths.len == 0 {
            return plan_reference_checks(json::member(root,"tests"));
        }
        if tools_entry.len > 0 {
            path_join(compiler.root_dir,tools_entry,compiler.entry);
            if !compile_once(vm,m,bytes,graph,settings,target) { return false; }
            compiler.tools_build = compiler.last_build;
        }
        return true;
    }
    var extensions: u8[>..] = [];
    if !json::member(root,"protocol") { extensions.append("null"); }
    else if !plugin_json(raw_field(manifest,"protocol"),extensions) { return plugin_error("invalid protocol extensions"); }
    var pool: u8[>..] = [];
    var files: Generated[>..] = [];
    if built_in {
        if !squid_bindings(dir,root,schema,pool,files) { return false; }
    } else if graph.component.len > 0 {
        reset_plugin_resources(timeout);
        let ok = graph_scope(bytes,graph,iface) { engine,store,inst,rt =>
            graph_generate(engine,store,inst,graph,rt,schema,extensions,settings,pool,files)
        };
        if !ok { return false; }
    } else {
        if mod_find_export(m,GENERATE,0) < 0 { return plugin_error(str("missing export ",GENERATE)); }
        if !start_reactor(vm,m,timeout) { return false; }
        var args: u64[>..] = [];
        let options = method_options(m,GENERATE);
        if !plugin_string(vm,m,options,schema,args) ||
           !plugin_string(vm,m,options,extensions,args) ||
           !plugin_string(vm,m,options,settings,args) { return false; }
        let result = plugin_call(vm,m,GENERATE,args,1);
        if result < 0 { return false; }
        let valid = plugin_outputs(options.encoding,vm.mem,result,pool,files);
        if !plugin_post(vm,m,GENERATE,result) || !valid { return plugin_error("invalid or rejected generation"); }
    }
    finish_compilation();
    if !apply_outputs(dir,pool,files,check) { return false; }
    print("plugin ",name," codegen complete");
    return true;
}

fn finish_compilation() {
    compiler.enabled = false;
    finish_launch();
}

// Invalid ABI data or a broken launcher fails the call. A program that
// cannot be started returns the WIT error so the plugin can recover.
fn start_program(encoding: u8, mem: const u8[:], a: const u64[:], err: u8[>..]&) -> bool {
    let p = u32v(a[0]) as i64;
    let n = u32v(a[1]) as i64;
    let name,valid_name = read_string(mem,p,n,encoding);
    if !valid_name { return false; }
    let args = u32v(a[2]) as i64;
    let argc = u32v(a[3]) as i64;
    let vars = u32v(a[4]) as i64;
    let count = u32v(a[5]) as i64;
    if argc+count > 4096 || args+argc*8 > mem.len || vars+count*16 > mem.len { return false; }
    var vector: u8[>..] = [];
    for i in count {
        let key, ok = plugin_text(mem,encoding,vars+16*i);
        let value, valid = plugin_text(mem,encoding,vars+16*i+8);
        if !ok || !valid || key.len == 0 || contains(key,0) || contains(key,'=') || contains(value,0) { return false; }
        vector.append(key); vector.push('='); vector.append(value); vector.push(0);
    }
    let split_at = vector.len;
    for i in argc {
        let s, ok = plugin_text(mem,encoding,args+8*i);
        if !ok || contains(s,0) || vector.len+s.len > 1048576 { return false; }
        vector.append(s); vector.push(0);
    }
    return spawn_program(name,vector[..split_at],count,vector[split_at..],argc,err);
}

// Canonical wasm32 result<list<u32>, call-error>. The largest case is
// trapped(string, option<trap-info>), occupying 48 bytes including tags.
fn plugin_generator(encoding: u8, vm: WasmVm&, m: const WasmModule&, a: const u64[:]) -> bool {
    if a.len != 7 { return false; }
    let wasm = u32v(a[0]) as i64;
    let size = u32v(a[1]) as i64;
    let name = u32v(a[2]) as i64;
    let n = u32v(a[3]) as i64;
    let input = u32v(a[4]) as i64;
    let words = u32v(a[5]) as i64;
    let at = u32v(a[6]) as i64;
    let entry,valid = read_string(vm.mem,name,n,encoding);
    if !valid || wasm+size > vm.mem.len || input+words*4 > vm.mem.len ||
       input%4 != 0 || at%4 != 0 || at+48 > vm.mem.len { return false; }
    var out = GeneratorResult {};
    generator_call(vm.mem[wasm..wasm+size],entry,
                   vm.mem[input..input+words*4],vm.deadline_ns,out);
    if out.error_kind < 0 {
        vm.mem[at] = 0;
        return return_bytes(vm,m,at+4,out.data,4);
    }
    vm.mem[at] = 1;
    vm.mem[at+4] = out.error_kind as u8;
    if out.error_kind == 2 { return true; }
    if !return_string(vm,m,at+8,out.data,encoding) { return false; }
    if out.error_kind == 0 { return true; }
    vm.mem[at+16] = if out.kind.len > 0 { 1 } else { 0 };
    if out.kind.len == 0 { return true; }
    mem_w32(vm.mem,at+36,out.unit);
    mem_w32(vm.mem,at+40,out.start);
    mem_w32(vm.mem,at+44,out.end);
    return return_string(vm,m,at+20,out.kind,encoding) && return_string(vm,m,at+28,out.message,encoding);
}

fn compiler_import(encoding: u8, vm: WasmVm&, m: const WasmModule&, ns: const u8[:], name: const u8[:]) -> bool {
    let a = vm.yield_args;
    if ns == "[export]pen:plugin/compiler@0.4.0" && a.len == 1 {
        if name == "[resource-new]session" {
            compiler.session = a[0];
            compiler.has_session = true;
            vm_push(vm,1);
            return true;
        }
        if name == "[resource-rep]session" && compiler.has_session && a[0] == 1 { vm_push(vm,compiler.session); return true; }
        if name == "[resource-drop]session" { return true; }
    }
    if a.len == 0 { return plugin_error(str("unsupported import ",ns,".",name)); }
    let at = u32v(a[a.len-1]) as i64;
    if ns != "pen:plugin/process@0.4.0" { return plugin_error(str("unsupported import ",ns,".",name)); }
    if name == "cache-directory" && a.len == 1 {
        if !ensure_directory(compiler.cache) { return plugin_error("cannot create compiler cache"); }
        return return_string(vm,m,at,compiler.cache,encoding);
    }
    if name == "spawn" && a.len == 7 && at+12 <= vm.mem.len {
        var err: u8[>..] = [];
        if !start_program(encoding,vm.mem,a,err) { return false; }
        if err.len > 0 {
            vm.mem[at] = 1;
            return return_string(vm,m,at+4,err,encoding);
        }
        vm.mem[at] = 0;
        mem_w32(vm.mem,at+4,compiler.children.len as u32);
        return true;
    }
    let id = u32v(a[0]) as i64;
    if id == 0 || id > compiler.children.len || !compiler.children[id-1].alive {
        return plugin_error("invalid child handle");
    }
    let remaining = max((vm.deadline_ns-clock_ns()+999999)/1000000,1);
    if name == "[method]child.close-input" || name == "[resource-drop]child" || name == "[method]child.kill" {
        child_signal(id,remaining,if name == "[resource-drop]child" { "drop" }
                                else if name == "[method]child.kill" { "kill" } else { "close" });
        return true;
    }
    if name == "[method]child.write" && a.len == 4 && at+12 <= vm.mem.len {
        let p = u32v(a[1]) as i64;
        let n = u32v(a[2]) as i64;
        if p+n > vm.mem.len { return false; }
        let status = child_send(id,remaining,vm.mem[p..p+n]);
        if status < 0 { return false; }
        if status != 0 {
            vm.mem[at] = 1;
            return return_string(vm,m,at+4,child_write_error(status),encoding);
        }
        vm.mem[at] = 0;
        return true;
    }
    if name == "[method]child.read" && a.len == 5 && at+16 <= vm.mem.len {
        let n = max(1,min(u32v(a[1]) as i64,1048576));
        let ms = if a[2] == 0 { remaining } else { min(remaining,u32v(a[3]) as i64) };
        var bytes: u8[>..] = [];
        let size = child_receive(id,ms,n,bytes);
        if size == CHILD_TIMEOUT && ms >= remaining { return plugin_error("compiler call exceeded deadline"); }
        if size == 0 || size == CHILD_TIMEOUT {
            vm.mem[at] = 1;
            vm.mem[at+4] = if size == 0 { 0 } else { 1 };
            return true;
        }
        if size < 0 { return false; }
        vm.mem[at] = 0;
        return return_bytes(vm,m,at+4,bytes);
    }
    if name == "[method]child.wait" && a.len == 4 && at+8 <= vm.mem.len {
        let ms = if a[1] == 0 { remaining } else { min(remaining,u32v(a[2]) as i64) };
        child_request("wait",id,ms);
        let code = child_reply();
        if code < 0 { return false; }
        vm.mem[at] = if code > 255 { 0 } else { 1 };
        mem_w32(vm.mem,at+4,code as u32);
        return true;
    }
    if name == "[method]child.error-tail" && a.len == 2 && at+8 <= vm.mem.len {
        var text: u8[>..] = [];
        if !child_tail(id,remaining,text) { return false; }
        return return_string(vm,m,at,text,encoding);
    }
    return plugin_error(str("unsupported process method ",name));
}

const OPEN_SESSION: const u8[:] = "pen:plugin/compiler@0.4.0#[static]session.open";
const BUILD_SESSION: const u8[:] = "pen:plugin/compiler@0.4.0#[method]session.build";
const CLOSE_SESSION: const u8[:] = "pen:plugin/compiler@0.4.0#[method]session.close";

fn plugin_success(encoding: u8, mem: const u8[:], result: i64) -> bool {
    if result < 0 || result+12 > mem.len { return false; }
    if mem[result] == 0 { return true; }
    let msg, ok = plugin_text(mem,encoding,result+4);
    return plugin_error(if ok { msg } else { "invalid result" });
}

fn plugin_post(vm: WasmVm&, m: const WasmModule&, name: const u8[:], result: i64) -> bool {
    let post: u64[1] = [result as u64];
    let cleanup = str("cabi_post_",name);
    return mod_find_export(m,cleanup,0) < 0 || plugin_call(vm,m,cleanup,post,0) == 0;
}

fn diagnostic_option(mem: const u8[:], encoding: u8, at: i64) -> u8[>..],bool {
    var text: u8[>..] = [];
    if mem[at] == 0 { return text,true; }
    if mem[at] != 1 { return text,false; }
    let raw,ok = plugin_text(mem,encoding,at+4);
    text.append(raw);
    return text,ok;
}

// Test overlays are owned copies made before post-return. The compiler
// is free to reuse the memory containing its build arguments.
fn diagnostic_source(file: const u8[:], plan: const TestPlan&, index: i64,
                     shown: u8[>..]&, text: u8[>..]&) -> bool {
    if index >= 0 {
        let test = plan.modules[index];
        if file == plan_text(plan,test.entry) { shown.append(plan_text(plan,test.path)); }
        for i in test.count {
            let overlay = plan.overlays[test.start+i];
            if file == plan_text(plan,overlay.path) {
                if overlay.present { text.append(plan_text(plan,overlay.contents)); }
                return overlay.present;
            }
        }
    }
    // A diagnostic must not confer a new file grant.
    var path: u8[>..] = [];
    if !readable_path(file,path) || !file_exists(path) { return false; }
    return read_file(path,text) && !contains(text,0) && valid_utf8_bytes(text);
}

// A valid list of bytes may still contain a broken game. Let publish_module
// reject that build and keep watching. Test modules bypass publication.
fn copy_build(bytes: const u8[:], wasm: u8[>..]&, index: i64) -> bool {
    if index >= 0 && (bytes.len < 8 || mem_r32(bytes,0) != 0x6d736100 || mem_r32(bytes,4) != 1) {
        return plugin_error("invalid compiler output");
    }
    wasm.append(bytes);
    return true;
}

fn build_result(encoding: u8, mem: const u8[:], result: i64, wasm: u8[>..]&, diagnostics: u8[>..]&,
                plan: const TestPlan&, index: i64) -> bool {
    if !plugin_success(encoding,mem,result) || result+16 > mem.len { return false; }
    if mem[result+4] == 1 {
        // diagnostic: three strings, two offsets, message, three optional strings
        let p, n, ok = plugin_list(mem,result+8,76);
        if !ok || n > 4096 { return plugin_error("invalid build diagnostics"); }
        // Group consecutive reports against one source snapshot.
        var previous: u8[>..] = [];
        var shown: u8[>..] = [];
        var source: u8[>..] = [];
        var found = false;
        for i in n {
            let at = p+76*i;
            let file, f = plugin_text(mem,encoding,at);
            let _, s = plugin_text(mem,encoding,at+8);
            let code, c = plugin_text(mem,encoding,at+16);
            let msg, v = plugin_text(mem,encoding,at+32);
            let details,d = diagnostic_option(mem,encoding,at+40);
            let fix,x = diagnostic_option(mem,encoding,at+52);
            let doc,u = diagnostic_option(mem,encoding,at+64);
            if !f || !s || !c || !v || !d || !x || !u { return plugin_error("invalid diagnostic"); }
            if i == 0 || previous[..] != file[..] {
                previous.clear(); previous.append(file);
                shown.clear(); source.clear();
                found = diagnostic_source(file,plan,index,shown,source);
            }
            describe_problem(if shown.len > 0 { shown[..] } else { file[..] },source,found,code,
                             mem_r32(mem,at+24) as i64,mem_r32(mem,at+28) as i64,msg,details,fix,doc,compiler.squid_hints,diagnostics);
        }
        return n > 0;
    }
    let p, n, ok = plugin_list(mem,result+8,1);
    if mem[result+4] != 0 || !ok { return plugin_error("invalid compiler output"); }
    return copy_build(mem[p..p+n],wasm,index);
}

fn compile_project(vm: WasmVm&, m: const WasmModule&, plugin: const u8[:], graph: const PluginGraph&, dir: const u8[:], entry: const u8[:],
    settings: const u8[:], output: const u8[:], timeout: i64) -> bool {
    if !safe_relative(entry) { return plugin_error("invalid compiler.entry"); }
    compiler.enabled = true;
    path_join(compiler.root_dir,entry,compiler.entry);
    if tests_request.enabled { return project_tests(vm,m,plugin,graph,settings); }
    var path: u8[>..] = [];
    if output.len == 0 { path_join(dir,".pen/runtime/game.wasm",path); } else { path.append(output); }
    return compile_once(vm,m,plugin,graph,settings,path);
}

fn compile_once(vm: WasmVm&, m: const WasmModule&, plugin: const u8[:], graph: const PluginGraph&,
                settings: const u8[:], path: const u8[:]) -> bool {
    var wasm: u8[>..] = [];
    var diagnostics: u8[>..] = [];
    var empty = TestPlan {};
    let started = clock_ns();
    if plugin.len == 0 {
        var project = SquidProject {};
        if !sq_open(project,settings) { return false; }
        let built = if compiler.watch {
            watch_project(path) { bytes,messages,watch =>
                sq_generators(project,settings) && sq_build(project,bytes,messages,empty,-1) && sq_watch(settings,watch)
            }
        } else { sq_generators(project,settings) && sq_build(project,wasm,diagnostics,empty,-1) };
        if !built || !sq_close(project) { return false; }
        if compiler.watch { return true; }
    } else if graph.component.len > 0 {
        reset_plugin_resources(compiler.timeout);
        let ok = graph_scope(plugin,graph,"pen:plugin/compiler@0.4.0") { engine,store,inst,rt =>
            let opened = graph_open(engine,store,inst,graph,rt,settings);
            let built = if !opened { false } else if compiler.watch {
                watch_project(path) { bytes,messages,watch =>
                    graph_build(engine,store,inst,graph,rt,bytes,messages,empty,-1) &&
                    graph_watched(engine,store,inst,graph,rt,watch)
                }
            } else { graph_build(engine,store,inst,graph,rt,wasm,diagnostics,empty,-1) };
            opened && graph_close(engine,store,inst,graph,rt) && built
        };
        if !ok || compiler.watch { return ok; }
    } else {
        let handle = open_compiler(vm,m,settings);
        if handle < 0 { return false; }
        let built = if compiler.watch {
            watch_project(path) { bytes,messages,watch =>
                build_module(vm,m,handle as u64,4,0,bytes,messages,empty,-1) && watch_inputs(vm,m,handle as u64,watch)
            }
        } else { build_module(vm,m,handle as u64,4,0,wasm,diagnostics,empty,-1) };
        if !close_compiler(vm,m,handle as u64) || !built { return false; }
        if compiler.watch { return true; }
    }
    if diagnostics.len > 0 { write_stderr(diagnostics); return plugin_error("build rejected"); }
    let elapsed = clock_ns()-started;
    let ok,changed = publish_module(path,wasm);
    compiler.last_build = BuildReport {elapsed_ns: elapsed, changed: changed};
    return ok;
}

// Validate even when an existing output has the same bytes. Only replace
// the file and signal a live reload when the program actually changed.
fn publish_module(path: const u8[:], wasm: const u8[:]) -> bool,bool {
    var game = WasmModule {};
    if !decode_with_code(wasm,game,[],[],WasmCode.Check) { return plugin_error(str("invalid game module: ",game.err)),false; }
    if game.abi_kind != ABI_PEN_GUEST_1 && game.abi_kind != ABI_SQUID { return plugin_error("missing Pen guest ABI"),false; }
    var old: u8[>..] = [];
    let same = read_file(path,old) && old[..] == wasm;
    if !same && (!ensure_directory(path_dir(path)) || !write_file_atomic(path,wasm)) {
        return plugin_error(str("cannot publish ",path)),false;
    }
    write_stderr(str("compiled ",path," (",wasm.len," bytes",if same { ", unchanged" } else { "" },")\n"));
    return true,!same;
}

const WATCHED_SESSION: const u8[:] = "pen:plugin/compiler@0.4.0#[method]session.watched";

root struct WatchPaths {
    paths: u8[>..] = [],
    roots: StrSpan[>..] = [],
}

fn watch_path(watch: WatchPaths&, path: const u8[:]) -> bool {
    if path_root(path) == 0 || path.len > 4096 || contains(path,0) { return false; }
    var full: u8[>..] = [];
    if !readable_path(path,full) {
        // A generator may refer to a source that has yet to be created.
        // Resolve its parent and keep the missing file in the watch set.
        let parent = path_dir(path);
        if full.len > 0 || parent.len+1 >= path.len ||
           !safe_relative(path[parent.len+1..]) || !readable_path(parent,full) { return false; }
        full.append(path[parent.len..]);
    }
    for span in watch.roots {
        if within_root(full,watch.paths[span.start..span.start+span.len]) { return true; }
    }
    if watch.roots.len >= MAX_PLUGIN_FILES { return false; }
    watch.roots.push(StrSpan { watch.paths.len,full.len });
    watch.paths.append(full);
    return true;
}

fn watch_inputs(vm: WasmVm&, m: const WasmModule&, handle: u64, watch: WatchPaths&) -> bool {
    begin_compiler_call(vm);
    let args: u64[1] = [handle];
    let encoding = method_options(m,WATCHED_SESSION).encoding;
    let result = plugin_call(vm,m,WATCHED_SESSION,args,1);
    if result < 0 { return false; }
    let table,n,valid = plugin_list(vm.mem,result,8);
    if !valid || n > MAX_PLUGIN_FILES { return plugin_error("invalid watched list"); }
    for i in n {
        let path,ok = plugin_text(vm.mem,encoding,table+i*8);
        if !ok || !watch_path(watch,path) { return plugin_error(str("invalid watched path ",path)); }
    }
    if !plugin_post(vm,m,WATCHED_SESSION,result) { return false; }
    return watch.roots.len > 0 || watch_path(watch,compiler.root_dir);
}

// The bundled host has no file timestamps. Ask the platform launcher
// for a digest of file names and metadata without loading entire asset trees.
fn watch_snapshot(watch: const WatchPaths&, output: const u8[:], digest: u8[>..]&) -> bool {
    child_request("snapshot",1,compiler.timeout*1000);
    pipe_field(output);
    pipe_field(str(watch.roots.len));
    for span in watch.roots { pipe_field(watch.paths[span.start..span.start+span.len]); }
    flush_stdout();
    digest.clear();
    return child_payload(digest,64);
}

fn watch_project<Build>(path: const u8[:]) -> bool {
    var marker: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",marker) || marker[..] != "1" { return plugin_error("watch requires the pen launcher"); }
    var dev: u8[>..] = [];
    let live = env("PEN_DEV_WORK",dev) && dev.len > 0;
    var art = WatchPaths {};
    var art_previous: u8[>..] = [];
    var art_current: u8[>..] = [];
    var art_changed = false;
    var art_revision: i64 = 0;
    var build_revision: i64 = 0;
    if live && !compiler.tools_only && (!write_file_atomic(str(dev,"/project"),compiler.root_dir) ||
                !watch_path(art,str(compiler.root_dir,"/src/assets")) ||
                !watch_path(art,str(compiler.root_dir,"/src/locales")) ||
                !watch_path(art,str(compiler.root_dir,"/src/main.scene")) ||
                !watch_path(art,str(compiler.root_dir,"/src/text.json")) ||
                !watch_snapshot(art,path,art_previous)) {
        return plugin_error("cannot watch assets");
    }
    var watch = WatchPaths {};
    var last: u8[>..] = [];
    var current: u8[>..] = [];
    var wasm: u8[>..] = [];
    var diagnostics: u8[>..] = [];
    // `pen live built` asks whether the last edit compiled. Keep the
    // reason for as long as the sources fail.
    var failed: u8[>..] = [];
    var asked: u8[>..] = [];
    var answered: u8[>..] = [];
    while true {
        wasm.clear();
        diagnostics.clear();
        let previous_count = watch.roots.len;
        if !Build(&wasm,&diagnostics,&watch) { return false; }
        if diagnostics.len > 0 {
            write_stderr(diagnostics);
            write_stderr("build rejected, keeping previous game\n");
            failed.clear();
            failed.append(diagnostics);
        } else {
            let ok,published = publish_module(path,wasm);
            failed.clear();
            if !ok {
                failed.append("the compiler produced an invalid module");
                write_stderr("build rejected, keeping previous game\n");
            } else if live && (published || build_revision == 0) {
                // Initial readiness is required even with a warm checkout.
                build_revision += 1;
                let marker_path = if compiler.tools_only { "/tools" } else { "/build" };
                if !write_file_atomic(str(dev,marker_path),str(build_revision)) { return plugin_error("cannot notify player"); }
            }
        }
        if compiler.tools_only && live && build_revision == 0 && !write_file_atomic(str(dev,"/tools"),"0") {
            return plugin_error("cannot notify player of developer build failure");
        }
        if !watch_snapshot(watch,path,current) { return false; }
        if current[0] == '!' { return true; }
        // Keep edits made while the compiler was busy. A new watch root
        // changes the digest by itself, so take a fresh baseline then.
        var changed = watch.roots.len == previous_count && last[..] != current[..];
        last.clear();
        last.append(current);
        write_stderr("watching for changes\n");
        // Wait for one quiet interval after a change before rebuilding.
        while true {
            // Read the question before looking at the files, so that the
            // answer covers every edit that was made before it.
            asked.clear();
            if live && !compiler.tools_only { let _ = read_file(str(dev,"/ask"),asked); }
            sleep_ms(200);
            if !watch_snapshot(watch,path,current) { return false; }
            if current[0] == '!' { return true; }
            if live && !compiler.tools_only {
                if !watch_snapshot(art,path,art_current) { return false; }
                if art_current[0] == '!' { return true; }
                if art_previous[..] != art_current[..] {
                    art_previous.clear();
                    art_previous.append(art_current);
                    art_changed = true;
                } else if art_changed {
                    art_changed = false;
                    art_revision += 1;
                    if !write_file_atomic(str(dev,"/assets"),str(art_revision)) {
                        return plugin_error("cannot notify player about assets");
                    }
                }
            }
            if last[..] == current[..] {
                if changed { break; }
                if asked.len > 0 && !art_changed && asked[..] != answered[..] {
                    let answer = str(asked," ",build_revision," ",art_revision,"\n",failed);
                    if !write_file_atomic(str(dev,"/answer"),answer) { return plugin_error("cannot answer the player"); }
                    answered.clear();
                    answered.append(asked);
                }
            } else {
                last.clear();
                last.append(current);
                changed = true;
            }
        }
    }
}

fn begin_compiler_call(vm: WasmVm&) {
    vm.deadline_ns = clock_ns()+compiler.timeout*1000000000;
    vm.next_poll = vm.steps+1;
}

fn open_compiler(vm: WasmVm&, m: const WasmModule&, settings: const u8[:]) -> i64 {
    if !start_reactor(vm,m,compiler.timeout) { return -1; }
    let options = method_options(m,OPEN_SESSION);
    var args: u64[>..] = [];
    if !plugin_string(vm,m,options,compiler.root_dir,args) || !plugin_string(vm,m,options,compiler.entry,args) ||
       !plugin_string(vm,m,options,settings,args) { return -1; }
    begin_compiler_call(vm);
    let opened = plugin_call(vm,m,OPEN_SESSION,args,1);
    if !plugin_success(options.encoding,vm.mem,opened) {
        if opened >= 0 { let _ = plugin_post(vm,m,OPEN_SESSION,opened); }
        return -1;
    }
    let handle = mem_r32(vm.mem,opened+4);
    if !plugin_post(vm,m,OPEN_SESSION,opened) { return -1; }
    return if compiler.has_session { compiler.session as i64 } else { handle as i64 };
}

fn build_module(vm: WasmVm&, m: const WasmModule&, rep: u64, overlays: i64, count: i64,
                wasm: u8[>..]&, diagnostics: u8[>..]&, plan: const TestPlan&, index: i64) -> bool {
    let build: u64[3] = [rep,overlays as u64,count as u64];
    begin_compiler_call(vm);
    let result = plugin_call(vm,m,BUILD_SESSION,build,1);
    if result < 0 { return false; }
    let built = build_result(method_options(m,BUILD_SESSION).encoding,vm.mem,result,wasm,diagnostics,plan,index);
    let released = plugin_post(vm,m,BUILD_SESSION,result);
    return released && built;
}

fn close_compiler(vm: WasmVm&, m: const WasmModule&, rep: u64) -> bool {
    let close: u64[1] = [rep];
    begin_compiler_call(vm);
    let closed = plugin_call(vm,m,CLOSE_SESSION,close,1);
    if closed < 0 { return false; }
    let ok = plugin_success(method_options(m,CLOSE_SESSION).encoding,vm.mem,closed);
    if !plugin_post(vm,m,CLOSE_SESSION,closed) || !ok { return false; }
    let dtor = "pen:plugin/compiler@0.4.0#[dtor]session";
    if mod_find_export(m,dtor,0) >= 0 && plugin_call(vm,m,dtor,close,0) != 0 { return false; }
    return true;
}

// A compiler plugin supplies test paths, entry overlays and expectations.
// The CLI never interprets test source or infers a language from a suffix.
const FIND_TESTS: const u8[:] = "pen:plugin/tests@0.4.0#find";
struct ScenarioModule {
    path: StrSpan,
    prefix: StrSpan,
}

root struct TestRequest {
    enabled: bool = false,
    names: u8[>..] = [],
    paths: StrSpan[>..] = [],
    filter: u8[>..] = [],
    timeout: i64 = 600,
    jobs: i64 = 0,
    session: bool = false,
    software: bool = false,
    golden: u8[>..] = [],
    scenarios: ScenarioModule[>..] = [],
    labels: u8[>..] = [],
    aot: bool = false,
    directory: u8[>..] = [],
}

var tests_request = TestRequest {};

// The launcher creates one private directory per invocation. Decide how
// many slots to use here so checkout checks receive the same thread limit.
fn prepare_test_suite() -> bool {
    let bridged = env("PEN_TEST_PLAN",tests_request.directory) && tests_request.directory.len > 0;
    if tests_request.jobs == 0 {
        var count: u8[>..] = [];
        let _ = env("PEN_TEST_CPUS",count);
        let n,ok = parse_int(count);
        tests_request.jobs = if ok { max(1,min(8,n/2)) } else { 1 };
    }
    if tests_request.session {
        if tests_request.paths.len == 0 { return plugin_error("--session requires explicit guest scenario files"); }
        if !bridged { return plugin_error("use the pen launcher to run session tests"); }
        tests_request.jobs = 1;
    }
    if !bridged {
        return (!tests_request.aot && tests_request.jobs == 1) || plugin_error("use the pen launcher for test workers");
    }
    return write_file(str(tests_request.directory,"/jobs"),str(tests_request.jobs,"\n"));
}

fn plan_test_modules(count: i64) {
    if tests_request.aot || (count > 1 && tests_request.jobs > 1) {
        test_plan_dir.append(tests_request.directory);
        test_plan_native = tests_request.aot;
    }
}

// This is an explicit checkout command, separate from a plugin's process
// grants. Never accept a tool or executable path from guest or plugin output.
fn plan_reference_checks(config: json::Node?) -> bool {
    if !config { return true; }
    if !json_is_obj(config) { return plugin_error("expected a tests object"); }
    let list = json::member(config,"native");
    if !list { return plugin_error("expected tests.native"); }
    if !json_is_arr(list) { return plugin_error("tests.native must be an array of executable paths"); }
    var item .= list.first;
    if !item { return true; }
    if tests_request.directory.len == 0 { return plugin_error("use the pen launcher for checkout reference checks"); }
    var plan: u8[>..] = [];
    plan.append(compiler.root_dir); plan.push(0);
    format(plan,tests_request.timeout); plan.push(0);
    plan.append(tests_request.filter); plan.push(0);
    while item {
        let path,ok = json::as_string(item);
        var executable: u8[>..] = [];
        if !ok || !safe_relative(path) || !resolve_path(str(compiler.root_dir,"/",path),executable) ||
           !within_root(executable,compiler.root_dir) || !file_exists(executable) {
            return plugin_error("native test executable must be a file inside the checkout");
        }
        plan.append(executable); plan.push(0);
        item .= item.next;
    }
    return write_file(str(tests_request.directory,"/native"),plan);
}

fn under_checkout(path: const u8[:]) -> bool {
    let root = compiler.root_dir[..];
    if path == root { return true; }
    if !starts_with(path,root) || path.len <= root.len || path[root.len] != '/' { return false; }
    return safe_relative(path[root.len+1..]);
}

fn return_names(encoding: u8, vm: WasmVm&, m: const WasmModule&, at: i64, lines: const u8[:]) -> bool {
    var names: StrSpan[>..] = [];
    sorted_plugin_names(lines,names);
    let table = import_allocate(vm,m,4,names.len*8);
    if table < 0 || table%4 != 0 || table+names.len*8 > vm.mem.len { return false; }
    for span,i in names {
        if !return_string(vm,m,table+i*8,lines[span.start..span.start+span.len],encoding) { return false; }
    }
    vm.mem[at] = 0;
    mem_w32(vm.mem,at+4,table as u32);
    mem_w32(vm.mem,at+8,names.len as u32);
    return true;
}

fn configure_read_roots() -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = parse_json(compiler.grants,nodes,decoded);
    let read = json::member(root,"read");
    if !read { return true; }
    if !json_is_arr(read) { return plugin_error("plugin read must be an array of paths"); }
    var cur .= read.first;
    while cur {
        let name,ok = json::as_string(cur);
        if !ok || name.len == 0 || contains(name,0) { return plugin_error("invalid plugin read root"); }
        var full: u8[>..] = [];
        if path_root(name) > 0 { full.append(name); } else { path_join(compiler.root_dir,name,full); }
        let start = compiler.root_paths.len;
        if resolve_path(full,compiler.root_paths) {
            compiler.roots.push(StrSpan { start,compiler.root_paths.len-start });
        }
        cur .= cur.next;
    }
    return true;
}

fn plugin_files(encoding: u8, vm: WasmVm&, m: const WasmModule&, name: const u8[:], a: const u64[:]) -> bool {
    if a.len < 2 { return false; }
    let p = u32v(a[0]) as i64;
    let n = u32v(a[1]) as i64;
    let requested,valid = read_string(vm.mem,p,n,encoding);
    if !valid { return false; }
    let entry = requested == compiler.entry[..];
    var path: u8[>..] = [];
    let allowed = readable_path(requested,path);
    if a.len == 2 && (name == "is-file" || name == "exists") {
        let found = allowed && (name == "exists" || file_exists(path));
        vm_push(vm,if found { 1 } else { 0 });
        return true;
    }
    if a.len != 3 { return false; }
    let at = u32v(a[2]) as i64;
    if at+12 > vm.mem.len { return false; }
    var data: u8[>..] = [];
    if allowed && name == "canonical" {
        vm.mem[at] = 0;
        return return_string(vm,m,at+4,path,encoding);
    }
    if allowed && name == "read" && read_file(path,data) {
        vm.mem[at] = 0;
        return return_bytes(vm,m,at+4,data);
    }
    if allowed && name == "read-directory" && list_dir(path,data) {
        return return_names(encoding,vm,m,at,data);
    }
    vm.mem[at] = 1;
    return return_string(vm,m,at+4,if entry { "cannot read compiler entry" } else { "path unavailable under plugin read grants" },encoding);
}

struct TestOverlay { path: StrSpan, contents: StrSpan, present: bool }
struct TestModule {
    path: StrSpan, entry: StrSpan, prefix: StrSpan, expected: StrSpan,
    kind: i64, start: i64, count: i64,
}

root struct TestPlan {
    pool: u8[>..] = [],
    modules: TestModule[>..] = [],
    overlays: TestOverlay[>..] = [],
}

fn plan_text(plan: const TestPlan&, span: StrSpan) -> const u8[:] {
    return plan.pool[span.start..span.start+span.len];
}

fn copy_plan_string(encoding: u8, plan: TestPlan&, mem: const u8[:], at: i64, path: bool) -> StrSpan, bool {
    let s, valid = plugin_text(mem,encoding,at);
    if !valid { return StrSpan {0,0},false; }
    return save_plan_string(plan,s,path);
}

fn save_plan_string(plan: TestPlan&, s: const u8[:], path: bool) -> StrSpan,bool {
    let span = StrSpan { plan.pool.len,s.len };
    if s.len+plan.pool.len > 67108864 || (path && !under_checkout(s)) { return span,false; }
    plan.pool.append(s);
    return span,true;
}

// Canonical wasm32 layouts from wit/pen-plugin.wit. Keep no borrowed views
// into the reactor after cabi_post_find.
fn read_test_plan(encoding: u8, mem: const u8[:], result: i64, plan: TestPlan&) -> bool {
    if !plugin_success(encoding,mem,result) { return false; }
    let base,n,valid = plugin_list(mem,result+4,44);
    if !valid || n > MAX_PLUGIN_FILES { return false; }
    for i in n {
        let at = base+i*44;
        let path,ok1 = copy_plan_string(encoding,plan,mem,at,true);
        let entry,ok2 = copy_plan_string(encoding,plan,mem,at+8,true);
        let overlays,count,ok3 = plugin_list(mem,at+16,20);
        let prefix,ok4 = copy_plan_string(encoding,plan,mem,at+24,false);
        let kind = mem[at+32] as i64;
        if !ok1 || !ok2 || !ok3 || !ok4 || count > MAX_PLUGIN_FILES || kind > 2 { return false; }
        var expected = StrSpan { 0,0 };
        if kind == 2 {
            let msg,ok = copy_plan_string(encoding,plan,mem,at+36,false);
            if !ok || msg.len == 0 { return false; }
            expected = msg;
        }
        let start = plan.overlays.len;
        for j in count {
            let row = overlays+j*20;
            let file,ok = copy_plan_string(encoding,plan,mem,row,true);
            if !ok || mem[row+8] > 1 { return false; }
            let present = mem[row+8] == 1;
            var text = StrSpan { 0,0 };
            if present {
                let s,good = copy_plan_string(encoding,plan,mem,row+12,false);
                if !good { return false; }
                text = s;
            }
            plan.overlays.push(TestOverlay { file,text,present });
        }
        plan.modules.push(TestModule { path,entry,prefix,expected,kind,start,count });
    }
    return true;
}

fn allocate_table(vm: WasmVm&, m: const WasmModule&, options: CanonicalOptions, size: i64) -> i64 {
    if size == 0 { return 4; }
    let args: u64[4] = [0,0,4,size as u64];
    let p = plugin_invoke(vm,m,options.realloc,"cabi_realloc",args,1);
    if p < 0 || p%4 != 0 || p+size > vm.mem.len { return -1; }
    return p;
}

fn lower_text(options: CanonicalOptions, vm: WasmVm&, m: const WasmModule&, at: i64, value: const u8[:]) -> bool {
    var ptr: u64[>..] = [];
    if !plugin_string(vm,m,options,value,ptr) || at+8 > vm.mem.len { return false; }
    mem_w32(vm.mem,at,ptr[0] as u32);
    mem_w32(vm.mem,at+4,ptr[1] as u32);
    return true;
}

fn test_file_path(span: StrSpan, full: u8[>..]&) -> bool {
    let path = tests_request.names[span.start..span.start+span.len];
    var local: u8[>..] = [];
    if !file_exists(path) && !starts_with(path,"/") { format(local,compiler.root_dir,"/"); }
    local.append(path);
    if !resolve_path(local,full) || !file_exists(full) {
        return plugin_error(str("there is no test module ",path));
    }
    return under_checkout(full) || plugin_error("invalid test path");
}

fn discover_tests(vm: WasmVm&, m: const WasmModule&, settings: const u8[:], plan: TestPlan&) -> bool {
    let options = method_options(m,FIND_TESTS);
    var args: u64[>..] = [];
    if !plugin_string(vm,m,options,compiler.root_dir,args) || !plugin_string(vm,m,options,compiler.entry,args) ||
       !plugin_string(vm,m,options,settings,args) { return false; }
    let table = allocate_table(vm,m,options,tests_request.paths.len*8);
    if table < 0 { return false; }
    for span,i in tests_request.paths {
        var full: u8[>..] = [];
        if !test_file_path(span,full) || !lower_text(options,vm,m,table+8*i,full) { return false; }
    }
    args.push(table as u64);
    args.push(tests_request.paths.len as u64);
    if tests_request.filter.len == 0 { args.push(0); args.push(0); args.push(0); }
    else {
        args.push(1);
        if !plugin_string(vm,m,options,tests_request.filter,args) { return false; }
    }
    let result = plugin_call(vm,m,FIND_TESTS,args,1);
    if result < 0 { return false; }
    let valid = read_test_plan(options.encoding,vm.mem,result,plan);
    if !plugin_post(vm,m,FIND_TESTS,result) || !valid { return plugin_error("invalid test discovery result"); }
    return true;
}

fn reactor_test(vm: WasmVm&, m: const WasmModule&, rep: u64, plan: const TestPlan&, index: i64,
                wasm: u8[>..]&, diagnostics: u8[>..]&) -> bool {
    let test = plan.modules[index];
    let options = method_options(m,BUILD_SESSION);
    let table = allocate_table(vm,m,options,test.count*20);
    if table < 0 { return false; }
    for i in test.count {
        let overlay = plan.overlays[test.start+i];
        let at = table+20*i;
        if !lower_text(options,vm,m,at,plan_text(plan,overlay.path)) { return false; }
        vm.mem[at+8] = if overlay.present { 1 } else { 0 };
        if overlay.present && !lower_text(options,vm,m,at+12,plan_text(plan,overlay.contents)) { return false; }
    }
    return build_module(vm,m,rep,table,test.count,wasm,diagnostics,plan,index);
}

fn evaluate_test(plan: const TestPlan&, index: i64, wasm: const u8[:], diagnostics: const u8[:]) -> i64,i64,bool {
    let test = plan.modules[index];
    if test.kind == 2 {
        let expected = plan_text(plan,test.expected);
        if diagnostics.len > 0 && find(diagnostics,expected) >= 0 {
            write_stderr(str("PASS rejected ",expected,"\n"));
            return 1,0,true;
        }
        write_stderr(str("FAIL expected rejection containing ",expected,"\n",diagnostics));
        return 0,1,true;
    }
    if diagnostics.len != 0 { write_stderr(diagnostics); return 0,1,true; }
    if tests_request.session {
        if test.kind != 0 { return 0,0,plugin_error("a session driver must export checks"); }
        let path = plan_text(plan,test.path);
        let prefix = plan_text(plan,test.prefix);
        let start = tests_request.labels.len;
        tests_request.labels.append(path);
        tests_request.labels.append(prefix);
        let file = str(tests_request.directory,"/driver-",tests_request.scenarios.len,".wasm");
        if !write_file(file,wasm) { return 0,0,plugin_error("cannot stage session driver"); }
        tests_request.scenarios.push(ScenarioModule {StrSpan {start,path.len},StrSpan {start+path.len,prefix.len}});
        return 0,0,true;
    }
    return run_module_tests(wasm,plan_text(plan,test.prefix),tests_request.filter,test.kind == 1,tests_request.timeout);
}

fn test_group<Build>(plan: const TestPlan&, first: i64, end: i64, passed: i64&, failed: i64&) -> bool {
    for index in first..end {
        write_stderr(str(plan_text(plan,plan.modules[index].path),"\n"));
        var wasm: u8[>..] = [];
        var diagnostics: u8[>..] = [];
        if !Build(index,&wasm,&diagnostics) { return false; }
        // A targeted file can run an entire game simulation. Choose the
        // checkout backend after the first build so a small standalone test
        // can still run inline. Explicit --aot always wins.
        if index == 0 && !tests_request.session {
            var available: u8[>..] = [];
            if (plan.modules.len > 1 || wasm.len >= 128*1024) && tests_request.directory.len != 0 &&
               env("PEN_TEST_AOT",available) && available[..] == "1" {
                tests_request.aot = true;
            }
            plan_test_modules(plan.modules.len);
        }
        let p,f,valid = evaluate_test(plan,index,wasm,diagnostics);
        if !valid { return false; }
        passed += p;
        failed += f;
    }
    return true;
}

fn project_tests(vm: WasmVm&, m: const WasmModule&, plugin: const u8[:], graph: const PluginGraph&, settings: const u8[:]) -> bool {
    if tests_request.session {
        // The game build has its own compiler session and no test overlays.
        if !compile_once(vm,m,plugin,graph,settings,str(tests_request.directory,"/game.wasm")) { return false; }
    }
    var plan = TestPlan {};
    // Only the copied plan is shared with the compiler. In a component
    // tests.find may live in a different core instance with its own memory.
    if plugin.len == 0 {
        if !sq_find(settings,plan) { return false; }
    } else if mem_r32(plugin,4) == 0x1000d {
        var finder = WasmModule {};
        var host = wcomp::ComponentLinker {};
        var io = wwasi::Preview2 {};
        var discovery = PluginGraph {host:host,io:io,..};
        let iface = "pen:plugin/tests@0.4.0";
        if !plugin_decode(plugin,iface,finder,discovery) { return false; }
        if discovery.component.len > 0 {
            reset_plugin_resources(compiler.timeout);
            let ok = graph_scope(plugin,discovery,iface) { engine,store,inst,rt =>
                graph_find(engine,store,inst,discovery,rt,settings,plan)
            };
            if !ok { return false; }
        } else if !start_reactor(vm,finder,compiler.timeout) || !discover_tests(vm,finder,settings,plan) { return false; }
    } else if !start_reactor(vm,m,compiler.timeout) || !discover_tests(vm,m,settings,plan) { return false; }
    if plan.modules.len == 0 {
        if tests_request.filter.len == 0 { return plugin_error("no test modules"); }
        write_stderr("no matching tests\n");
        return true;
    }
    var options: u8[>..] = [];
    options.append("{\"testMode\":true");
    var reader = json::reader(settings);
    json::each_member(reader) {
        let start = reader.pos;
        json::skip(reader);
        if it != "testMode" {
            options.push(','); json::format_string(options,it); options.push(':');
            options.append(settings[start..reader.pos]);
        }
    }
    options.push('}');
    var passed: i64 = 0;
    var failed: i64 = 0;
    var first: i64 = 0;
    while first < plan.modules.len {
        let entry = plan_text(plan,plan.modules[first].entry);
        compiler.entry.clear();
        compiler.entry.append(entry);
        var end = first+1;
        while end < plan.modules.len && plan_text(plan,plan.modules[end].entry) == entry { end += 1; }
        if plugin.len == 0 {
            var project = SquidProject {};
            if !sq_open(project,options) || !sq_generators(project,options) { return false; }
            let done = test_group(plan,first,end,passed,failed) { index,wasm,diagnostics =>
                sq_build(project,wasm,diagnostics,plan,index)
            };
            if !done || !sq_close(project) { return false; }
        } else if graph.component.len > 0 {
            reset_plugin_resources(compiler.timeout);
            let ok = graph_scope(plugin,graph,"pen:plugin/compiler@0.4.0") { engine,store,inst,rt =>
                let opened = graph_open(engine,store,inst,graph,rt,options);
                let done = opened && test_group(plan,first,end,passed,failed) { index,wasm,diagnostics =>
                    graph_build(engine,store,inst,graph,rt,wasm,diagnostics,plan,index)
                };
                opened && graph_close(engine,store,inst,graph,rt) && done
            };
            if !ok { return false; }
        } else {
            let handle = open_compiler(vm,m,options);
            if handle < 0 { return false; }
            let done = test_group(plan,first,end,passed,failed) { index,wasm,diagnostics =>
                reactor_test(vm,m,handle as u64,plan,index,wasm,diagnostics)
            };
            if !close_compiler(vm,m,handle as u64) || !done { return false; }
        }
        first = end;
    }
    if tests_request.session { return failed == 0; }
    if test_plan_dir.len > 0 {
        if !write_file(str(test_plan_dir,"/rejections"),str(passed,"\n")) { return false; }
        return failed == 0 && (passed+staged_modules > 0 || tests_request.filter.len > 0);
    }
    write_stderr(str("guest tests: ",passed," passed, ",failed," failed\n"));
    return failed == 0 && (passed > 0 || tests_request.filter.len > 0);
}

fn graph_watched(engine: wrt::Engine&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
                 graph: const PluginGraph&, rt: PluginRuntime&, watch: WatchPaths&) -> bool {
    graph_begin(inst.bytes,inst.children,rt);
    var paths = wcomp::ComponentVal {};
    if !graph_invoke(engine,store,inst,graph,rt,rt.watch_id,[rt.session],paths) { return false; }
    if paths.length > MAX_PLUGIN_FILES { return plugin_error("invalid watched list"); }
    for i in paths.length {
        let path = graph_string(inst,paths,i);
        if !watch_path(watch,path) { return plugin_error(str("invalid watched path ",path)); }
    }
    return watch.roots.len > 0 || watch_path(watch,compiler.root_dir);
}

fn graph_build(engine: wrt::Engine&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
               graph: const PluginGraph&, rt: PluginRuntime&, wasm: u8[>..]&, diagnostics: u8[>..]&,
               plan: const TestPlan&, index: i64) -> bool {
    graph_begin(inst.bytes,inst.children,rt);
    var overlays = wcomp::ComponentVal {ty:rt.overlays,first:inst.children.len,..};
    if index >= 0 {
        let test = plan.modules[index];
        overlays.length = test.count;
        inst.children.resize(overlays.first+test.count,wcomp::ComponentVal {});
        for i in test.count {
            let item = plan.overlays[test.start+i];
            let path = generator_input(inst,plan_text(plan,item.path));
            var text = wcomp::ComponentVal {ty:rt.optional,..};
            if item.present {
                let body = generator_input(inst,plan_text(plan,item.contents));
                text = wcomp::variant_value(inst,rt.optional,1,body);
            }
            inst.children[overlays.first+i] = wcomp::ComponentVal {ty:rt.overlay,first:inst.children.len,length:2,..};
            inst.children.push(path);
            inst.children.push(text);
        }
    }
    var result = wcomp::ComponentVal {};
    if !graph_invoke(engine,store,inst,graph,rt,rt.build_id,[rt.session,overlays],result) || !graph_ok(inst,result) { return false; }
    let built = inst.children[result.first];
    let payload = inst.children[built.first];
    if built.bits == 0 {
        return copy_build(wcomp::byte_contents(inst,payload),wasm,index);
    }
    if payload.length == 0 || payload.length > MAX_PLUGIN_FILES { return plugin_error("invalid build diagnostics"); }
    var shown: u8[>..] = [];
    var source: u8[>..] = [];
    var found = false;
    for i in payload.length {
        let report = inst.children[payload.first+i];
        let file = graph_string(inst,report,0);
        if i == 0 || file != graph_string(inst,inst.children[payload.first+i-1],0) {
            shown.clear();
            source.clear();
            found = diagnostic_source(file,plan,index,shown,source);
        }
        describe_problem(if shown.len > 0 { shown[..] } else { file },source,found,graph_string(inst,report,2),
                         inst.children[report.first+3].bits as i64,inst.children[report.first+4].bits as i64,
                         graph_string(inst,report,5),graph_optional(inst,report,6),graph_optional(inst,report,7),
                         graph_optional(inst,report,8),compiler.squid_hints,diagnostics);
    }
    return true;
}

fn graph_find(engine: wrt::Engine&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
              graph: const PluginGraph&, rt: PluginRuntime&, settings: const u8[:], plan: TestPlan&) -> bool {
    let find = graph_export(graph,inst,rt,"find");
    if find < 0 { return plugin_error("missing tests.find"); }
    let rec = plugin_records(inst.bindings);
    let signature = graph_find_type(inst.bindings,rec);
    if !wcomp::compatible_signature(inst.bindings,inst.bindings.funcs[find].signature,signature) {
        return plugin_error("invalid test discovery signature");
    }
    let program = graph_program(inst,rec.program,settings);
    let paths = wcomp::ComponentVal {ty:rec.paths,first:inst.children.len,length:tests_request.paths.len,..};
    for span in tests_request.paths {
        var path: u8[>..] = [];
        if !test_file_path(span,path) { return false; }
        let value = generator_input(inst,path);
        inst.children.push(value);
    }
    var filter = wcomp::ComponentVal {ty:rec.optional,..};
    if tests_request.filter.len > 0 {
        let text = generator_input(inst,tests_request.filter);
        filter = wcomp::variant_value(inst,rec.optional,1,text);
    }
    var result = wcomp::ComponentVal {};
    if !graph_invoke(engine,store,inst,graph,rt,find,[program,paths,filter],result) || !graph_ok(inst,result) { return false; }
    let list = inst.children[result.first];
    if list.length > MAX_PLUGIN_FILES { return plugin_error("too many test modules"); }
    for i in list.length {
        let item = inst.children[list.first+i];
        let path,a = save_plan_string(plan,graph_string(inst,item,0),true);
        let entry,b = save_plan_string(plan,graph_string(inst,item,1),true);
        let overlays = inst.children[item.first+2];
        let prefix,c = save_plan_string(plan,graph_string(inst,item,3),false);
        let expect = inst.children[item.first+4];
        if !a || !b || !c || overlays.length > MAX_PLUGIN_FILES { return plugin_error("invalid test plan"); }
        var expected = StrSpan {0,0};
        if expect.bits == 2 {
            let msg,ok = save_plan_string(plan,graph_string(inst,expect,0),false);
            if !ok || msg.len == 0 { return plugin_error("invalid expected rejection"); }
            expected = msg;
        }
        let start = plan.overlays.len;
        for j in overlays.length {
            let row = inst.children[overlays.first+j];
            let file,f = save_plan_string(plan,graph_string(inst,row,0),true);
            let text,t = save_plan_string(plan,graph_optional(inst,row,1),false);
            if !f || !t { return plugin_error("invalid test overlay"); }
            plan.overlays.push(TestOverlay {file,text,inst.children[row.first+1].bits != 0});
        }
        plan.modules.push(TestModule {path,entry,prefix,expected,expect.bits as i64,start,overlays.length});
    }
    return true;
}

fn sq_build(p: SquidProject&, wasm: u8[>..]&, diagnostics: u8[>..]&, plan: const TestPlan&, index: i64) -> bool {
    var fields: u8[>..] = [];
    var body: u8[>..] = [];
    if index >= 0 || p.sources.len > 0 {
        fields.append(",\"sources\":[");
        fields.append(p.sources);
        body.append(p.payload);
    }
    if index >= 0 {
        let test = plan.modules[index];
        for i in test.count {
            if i > 0 || p.sources.len > 0 { fields.push(','); }
            let item = plan.overlays[test.start+i];
            let contents = plan_text(plan,item.contents);
            if contents.len > 16777216 { return plugin_error("overlay exceeds 16 MiB"); }
            fields.append("{\"path\":"); json::format_string(fields,plan_text(plan,item.path));
            format(fields,",\"start\":",body.len,",\"length\":",contents.len,",\"deleted\":",!item.present,"}");
            body.append(contents);
        }
    }
    if fields.len > 0 { fields.push(']'); }
    var meta: u8[>..] = [];
    if !sq_exchange(p,"build",fields,body,meta,wasm) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(meta,nodes,decoded);
    let success,_ = json::as_bool(json::member(root,"success"));
    if success {
        if p.native_assets {
            let assets = json::member(root,"assets");
            if !assets || !json_is_arr(assets) || assets.first || sq_number(root,"wasmBytes") != wasm.len {
                return plugin_error("guest ABI does not support native content handles");
            }
        }
        return (wasm.len >= 8 && mem_r32(wasm,0) == 0x6d736100 && mem_r32(wasm,4) == 1) ||
            plugin_error("invalid compiler output");
    }
    let errors = json::member(root,"diagnostics");
    if wasm.len > 0 || !errors || !errors.first { return plugin_error("invalid compiler rejection"); }
    var item .= errors.first;
    while item {
        let file = sq_string(item,"filename");
        let start = sq_number(item,"start");
        let end = sq_number(item,"end");
        if start < 0 || end < start || sq_string(item,"offset_encoding") != "utf8_bytes" {
            return plugin_error("invalid diagnostic offsets");
        }
        var shown: u8[>..] = [];
        var source: u8[>..] = [];
        let found = diagnostic_source(file,plan,index,shown,source);
        var details: u8[>..] = [];
        let info = json::member(item,"details");
        if info { write_json_value(info,details,0,false); }
        describe_problem(if shown.len > 0 { shown[..] } else { file },source,found,sq_string(item,"code"),
            start,end,sq_string(item,"message"),details,sq_string(item,"fix"),sq_string(item,"doc"),true,diagnostics);
        item .= item.next;
    }
    return true;
}

fn sq_watch_path(watch: WatchPaths&, path: const u8[:]) -> bool {
    if path.len == 0 { return true; }
    var full: u8[>..] = [];
    if path_root(path) == 0 { path_join(compiler.root_dir,path,full); }
    else { full.append(path); }
    return watch_path(watch,full) || plugin_error(str("invalid watched path ",full));
}

fn sq_watch(settings: const u8[:], watch: WatchPaths&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(settings,nodes,decoded);
    if !watch_path(watch,path_dir(compiler.entry)) { return false; }
    let keys: const u8[:][3] = ["std","prelude","dependencies"];
    for key in keys {
        if !sq_watch_path(watch,sq_string(root,key)) { return false; }
    }
    let assets = json::member(root,"nativeAssets");
    for i in 4 {
        var list .= json::member(root,"imports");
        if i == 1 { list .= json::member(assets,"roots"); }
        if i == 2 { list .= json::member(assets,"imports"); }
        if i == 3 { list .= json::member(root,"generators"); }
        if !list { continue; }
        var item .= list.first;
        while item {
            if i < 2 {
                let path,_ = json::as_string(item);
                if !sq_watch_path(watch,path) { return false; }
            } else if i == 2 {
                if !sq_watch_path(watch,sq_string(item,"path")) { return false; }
            } else {
                let pattern = sq_string(item,"match");
                if !sq_watch_path(watch,path_dir(sq_string(item,"generator"))) ||
                   !sq_watch_path(watch,sq_string(item,"input")) ||
                   (pattern.len > 0 && !sq_watch_path(watch,path_dir(pattern))) { return false; }
            }
            item .= item.next;
        }
    }
    return true;
}

fn sq_case(plan: TestPlan&, path: const u8[:], entry: const u8[:]) -> bool {
    var full: u8[>..] = [];
    var source: u8[>..] = [];
    if !resolve_path(path,full) || !under_checkout(full) || !read_file(full,source) || !valid_utf8_bytes(source) {
        return plugin_error(str("cannot read test module ",path));
    }
    let dir = diagnostic_leaf(path_dir(path));
    let rejected = dir == "rejected";
    let filter = tests_request.filter[..];
    var matches = filter.len == 0 || find(if rejected { diagnostic_leaf(path) } else { source[..] },filter) >= 0;
    var rejection: u8[>..] = [];
    var traps = false;
    var legacy = false;
    var declarations = false;
    for line in split(source,'\n') {
        let text = trim(line);
        if starts_with(text,"// rejects:") && rejection.len == 0 { rejection.append(trim(text[11..])); }
        if starts_with(text,"test ") { declarations = true; }
        let visible = if starts_with(text,"private ") { trim_start(text[8..]) } else { text };
        if !starts_with(visible,"io ") { continue; }
        let symbol = trim_start(visible[3..]);
        let name = if starts_with(symbol,"const ") { trim_start(symbol[6..]) }
            else if starts_with(symbol,"let ") { trim_start(symbol[4..]) } else { symbol };
        if starts_with(name,"trap_") { traps = true; }
        if starts_with(name,"test_") { legacy = true; }
    }
    if !matches && declarations {
        var escaped: u8[>..] = [];
        json::format_string(escaped,filter);
        matches = find(source,escaped[1..escaped.len-1]) >= 0 || find(filter,"__squid_test_") >= 0;
    }
    if !matches { return true; }
    if rejected && rejection.len == 0 { return plugin_error(str(path," needs a // rejects: TEXT line")); }
    let kind: i64 = if rejected { 2 } else if dir == "traps" && (!declarations || traps || legacy) { 1 } else { 0 };
    let file,a = save_plan_string(plan,path,true);
    let virtual,b = save_plan_string(plan,entry,true);
    let contents,c = save_plan_string(plan,source,false);
    let prefix,d = save_plan_string(plan,"test_",false);
    let expected,e = save_plan_string(plan,rejection,false);
    if !a || !b || !c || !d || !e { return plugin_error("invalid Squid test plan"); }
    let start = plan.overlays.len;
    plan.overlays.push(TestOverlay {virtual,contents,true});
    plan.modules.push(TestModule {file,virtual,prefix,expected,kind,start,1});
    if dir != "traps" && !rejected && traps {
        let extra,ok = save_plan_string(plan,"trap_",false);
        if !ok { return false; }
        plan.modules.push(TestModule {file,virtual,extra,expected,1,start,1});
    }
    return true;
}

fn sq_find(settings: const u8[:], plan: TestPlan&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(settings,nodes,decoded);
    let tests = json::member(root,"tests");
    let name = sq_string(tests,"entry");
    var entry: u8[>..] = [];
    if name.len == 0 { path_join(path_dir(compiler.entry),"test_fixture.sq",entry); }
    else { path_join(compiler.root_dir,name,entry); }
    let files = json::member(tests,"files");
    if tests_request.paths.len > 0 {
        for span in tests_request.paths {
            var path: u8[>..] = [];
            if !test_file_path(span,path) || !sq_case(plan,path,entry) { return false; }
        }
    } else if files {
        if !json_is_arr(files) { return plugin_error("expected tests.files array"); }
        var item .= files.first;
        while item {
            let file,ok = json::as_string(item);
            if !ok || !safe_relative(file) || !sq_case(plan,str(compiler.root_dir,"/",file),entry) { return false; }
            item .= item.next;
        }
    } else {
        let dirs: const u8[:][3] = ["tests","tests/traps","tests/rejected"];
        for dir in dirs {
            let base = str(compiler.root_dir,"/",dir);
            if !is_dir(base) { continue; }
            var listing: u8[>..] = [];
            if !list_dir(base,listing) { return plugin_error(str("cannot list ",base)); }
            var names = split(listing,'\n');
            sort(names) { a,b => compare(a,b) < 0 };
            for file in names {
                if ends_with(file,".sq") && !sq_case(plan,str(base,"/",file),entry) { return false; }
            }
        }
    }
    return true;
}

// Compile a generator using a separate project. The entry and any
// wrapper are overlays. Neither the tools nor the game's sources change.
fn sq_generator(settings: const u8[:], file: const u8[:], name: const u8[:], text: bool,
                wasm: u8[>..]&, adapter: u8[>..]&, record: bool&, result: bool&) -> bool {
    var entry: u8[>..] = [];
    var source: u8[>..] = [];
    if !safe_relative(file) || !resolve_path(str(compiler.root_dir,"/",file),entry) ||
        !under_checkout(entry) || !read_file(entry,source) { return plugin_error(str("invalid generator path ",file)); }
    var stage = SquidProject {};
    if !sq_open(stage,settings,entry) { return false; }
    var errors: u8[>..] = [];
    var plan = TestPlan {};
    if !sq_build(stage,wasm,errors,plan,-1) { return false; }
    if errors.len == 0 {
        adapter.append(name);
        return sq_close(stage);
    }
    // A richer result or input record needs an exported adapter with the
    // same #[U32] ABI used by the component generator capability.
    var original: u8[>..] = [];
    original.append(errors);
    var demoted: u8[>..] = [];
    var matched = false;
    for line in split(source,'\n') {
        let code = trim_start(line);
        let visible = if starts_with(code,"private ") { trim_start(code[8..]) } else { code };
        if !matched && starts_with(visible,"io ") {
            let declaration = trim_start(visible[3..]);
            let constant = starts_with(declaration,"const ") || starts_with(declaration,"let ");
            let symbol = if starts_with(declaration,"const ") { trim_start(declaration[6..]) }
                else if starts_with(declaration,"let ") { trim_start(declaration[4..]) } else { declaration };
            if starts_with(symbol,name) && symbol.len > name.len && !diagnostic_word(symbol[name.len]) {
                format(demoted,if constant { "" } else { "func " },declaration,"\n");
                matched = true;
                continue;
            }
        }
        format(demoted,line,"\n");
    }
    if !matched { return plugin_error(original); }
    adapter.append("_squid_stage0");
    while find(source,adapter[..]) >= 0 { adapter.push('_'); }
    for i in 3 {
        record = i > 0;
        result = i < 2;
        var wrapper = str(demoted,"\nio ",adapter," (packet: #[U32]): #[U32] =>\n");
        if record { wrapper.append(embed_file("../bindings/record.sq.in")); }
        wrapper.append("  let generated");
        if result { wrapper.append(": Result [#[U32], #[U32]]"); }
        format(wrapper," = ",name," ");
        if record { format(wrapper,"{ path: path, ",if text { "text" } else { "bytes" },": input_values }\n"); }
        else { wrapper.append("packet\n"); }
        if result { wrapper.append(embed_file("../bindings/result.sq.in")); }
        else { wrapper.append("  return generated\n"); }
        let path,a = save_plan_string(plan,entry,true);
        let contents,b = save_plan_string(plan,wrapper,false);
        if !a || !b { return false; }
        let empty = StrSpan {0,0};
        plan.overlays.push(TestOverlay {path,contents,true});
        plan.modules.push(TestModule {path,path,empty,empty,0,i,1});
        errors.clear();
        if !sq_build(stage,wasm,errors,plan,i) { return false; }
        if errors.len == 0 { return sq_close(stage); }
    }
    return plugin_error(str(original,errors));
}

fn sq_word(packet: u8[>..]&, value: u32) {
    let at = packet.len;
    packet.resize(at+4,0);
    mem_w32(packet,at,value);
}

fn sq_generate_one(p: SquidProject&, wasm: const u8[:], adapter: const u8[:], input: const u8[:],
                   target: const u8[:], text: bool, record: bool, result: bool) -> bool {
    var file: u8[>..] = [];
    var bytes: u8[>..] = [];
    if !safe_relative(input) || !safe_relative(target) || !resolve_path(str(compiler.root_dir,"/",input),file) ||
        !under_checkout(file) || !read_file(file,bytes) { return plugin_error(str("invalid generator input ",input)); }
    let path = str(compiler.root_dir,"/",target,if ends_with(target,".sq") { "" } else { ".sq" });
    if file_exists(path) { return plugin_error(str("generated module would shadow ",path)); }
    if bytes.len > GENERATOR_WORD_LIMIT { return plugin_error("oversize generator input"); }
    var packet: u8[>..] = [];
    if record {
        sq_word(packet,0);
        each_utf8(file) { sq_word(packet,it as u32); }
        mem_w32(packet,0,(packet.len/4-1) as u32);
    }
    if text {
        if !valid_utf8_bytes(bytes) { return plugin_error(str("expected UTF-8 input ",input)); }
        each_utf8(bytes) { sq_word(packet,it as u32); }
    } else { for byte in bytes { sq_word(packet,byte as u32); } }
    var generated = GeneratorResult {};
    generator_call(wasm,adapter,packet,clock_ns()+compiler.timeout*1000000000,generated);
    if generated.error_kind >= 0 {
        return plugin_error(str("generator failed on ",input,": ",generated.data));
    }
    if result && (generated.data.len < 4 || mem_r32(generated.data,0) > 1) {
        return plugin_error("invalid generator result");
    }
    let start: i64 = if result { 1 } else { 0 };
    var contents: u8[>..] = [];
    for i in start..generated.data.len/4 {
        let word = mem_r32(generated.data,i*4);
        if word == 0 || word > 1114111 || (word >= 55296 && word <= 57343) {
            return plugin_error("invalid Unicode in generator output");
        }
        push_utf8(contents,word);
    }
    if result && mem_r32(generated.data,0) != 0 { return plugin_error(str(input,": ",contents)); }
    if contents.len > 0 && !ends_with(contents,"\n") { contents.push('\n'); }
    if p.sources.len > 0 { p.sources.push(','); }
    p.sources.append("{\"path\":"); json::format_string(p.sources,path);
    format(p.sources,",\"start\":",p.payload.len,",\"length\":",contents.len,",\"deleted\":false}");
    if p.payload.len+contents.len > 67108864 || contents.len > 16777216 { return plugin_error("oversize generator output"); }
    p.payload.append(contents);
    return true;
}

fn sq_generators(p: SquidProject&, settings: const u8[:]) -> bool {
    p.sources.clear();
    p.payload.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let config,_ = parse_json(settings,nodes,decoded);
    let list = json::member(config,"generators");
    if !list { return true; }
    if !json_is_arr(list) { return plugin_error("invalid generators"); }
    var item .= list.first;
    while item {
        let generator = sq_string(item,"generator");
        let mode = sq_string(item,"inputMode");
        if (mode.len > 0 && mode != "text" && mode != "bytes") || json::member(item,"reference") {
            return plugin_error("expected a text or bytes generator without references");
        }
        let text = mode == "text";
        let custom = sq_string(item,"exportName");
        let name = if custom.len == 0 { "generate" } else { custom };
        for ch in name { if !diagnostic_word(ch) { return plugin_error("invalid exportName"); } }
        var wasm: u8[>..] = [];
        var adapter: u8[>..] = [];
        var record = false;
        var result = false;
        if !sq_generator(settings,generator,name,text,wasm,adapter,record,result) { return false; }
        let pattern = sq_string(item,"match");
        let input = sq_string(item,"input");
        let target = sq_string(item,"module");
        if pattern.len == 0 {
            if !sq_generate_one(p,wasm,adapter,input,target,text,record,result) { return false; }
        } else {
            let leaf = diagnostic_leaf(pattern);
            if input.len > 0 || target.len > 0 || !safe_relative(pattern) || !starts_with(leaf,"*.") || leaf.len < 3 {
                return plugin_error("generator match must have the form dir/*.ext");
            }
            let prefix = pattern[..pattern.len-leaf.len];
            var dir: u8[>..] = [];
            var listing: u8[>..] = [];
            if !resolve_path(str(compiler.root_dir,"/",prefix),dir) || !within_root(dir,compiler.root_dir) ||
                !list_dir(dir,listing) { return plugin_error(str("cannot list ",prefix)); }
            var names = split(listing,'\n');
            sort(names) { a,b => compare(a,b) < 0 };
            for file in names {
                if !ends_with(file,leaf[1..]) { continue; }
                let path = str(prefix,file);
                let module = str(path,".sq");
                if !sq_generate_one(p,wasm,adapter,path,module,text,record,result) { return false; }
            }
        }
        item .= item.next;
    }
    return true;
}
