// Canonical UTF-8 / wasm32 bindings for wit/pen-plugin.wit. A wit-bindgen
// reactor can also be supplied as a bare core module. The interpreter calls
// the versioned exports directly, without running any component adapters.
import std;
import os;
import json;
import assets;
import wasm_dec;
import wasm_vm;
import text_util;
import protocol;

const GENERATE: const u8[:] = "pen:plugin/codegen@0.4.0#generate";
const MAX_PLUGIN_FILES: i64 = 4096;

fn plugin_error(msg: const u8[:]) -> bool {
    write_stderr("plugin: "); write_stderr(msg); write_stderr("\n");
    return false;
}

fn plugin_version(name: const u8[:]) -> bool {
    if starts_with(name, "pen:plugin/") || starts_with(name, "[export]pen:plugin/") {
        if !ends_with(name, "@0.4.0") { return plugin_error(str("expected pen:plugin@0.4.0, got ", name)); }
    }
    return true;
}

// The WASIp2 toolchain embeds the application reactor as its first core
// module. Require the selected interface to be exported by the component.
fn plugin_decode(src: const u8[:], iface: const u8[:], m: WasmModule&) -> bool {
    if src.len < 8 || mem_r32(src, 0) != 0x6d736100 { return plugin_error("expected Wasm plugin"); }
    var start: i64 = 0;
    var end = src.len;
    if mem_r32(src, 4) == 0x1000d {
        var r = Rdr { pos: 8, end: src.len, bad: false };
        var exported = false;
        while r.pos < r.end {
            let id = r_u8(src, r);
            let n = r_uleb(src, r);
            if r.bad || n > (r.end - r.pos) as u64 { return plugin_error("truncated component"); }
            let next = r.pos + (n as i64);
            if id == 1 && start == 0 { start = r.pos; end = next; }
            if id == 11 {
                var ex = Rdr { pos: r.pos, end: next, bad: false };
                let count = r_uleb(src, ex);
                if ex.bad || count > n { return plugin_error("invalid component exports"); }
                for _ in count as i64 {
                    if r_u8(src, ex) != 0 { return plugin_error("unsupported component export"); }
                    let size = r_uleb(src, ex);
                    if ex.bad || size > (next - ex.pos) as u64 { return plugin_error("truncated export"); }
                    let name = src[ex.pos..ex.pos + (size as i64)];
                    ex.pos += size as i64;
                    if !plugin_version(name) { return false; }
                    let kind = r_u8(src, ex);
                    let _ = r_uleb(src, ex);
                    if r_u8(src, ex) != 0 || ex.bad { return plugin_error("unsupported typed component export"); }
                    if kind == 5 && name == iface { exported = true; }
                }
                if ex.pos != next { return plugin_error("invalid component exports"); }
            }
            r.pos = next;
        }
        if start == 0 || !exported { return plugin_error(str("component does not expose ", iface)); }
    }
    if !decode_wasm_module(src[start..end], m) { return plugin_error(m.err); }
    for imp in m.imports {
        if !plugin_version(mod_str(m, imp.mod_span)) { return false; }
        if imp.kind != 0 { return plugin_error("expected a reactor with private memory and tables"); }
    }
    return m.has_mem && mod_find_export(m, "memory", 2) == 0 && !m.has_start;
}

fn plugin_import(vm: WasmVm&, m: const WasmModule&) -> bool {
    let imp = m.imports[m.funcs[vm.yield_func_idx].import_idx];
    let ns = mod_str(m, imp.mod_span);
    let name = mod_str(m, imp.name_span);
    let a = vm.yield_args;
    if ns == "pen:plugin/log@0.4.0" && name == "write" && a.len == 3 {
        let p = u32v(a[1]) as i64;
        let n = u32v(a[2]) as i64;
        if p+n > vm.mem.len { return false; }
        write_stderr(vm.mem[p..p+n]); write_stderr("\n");
        return true;
    }
    if starts_with(ns, "wasi:random/insecure-seed@0.2.") && name == "insecure-seed" && a.len == 1 {
        let p = u32v(a[0]) as i64;
        if p+16 > vm.mem.len { return false; }
        mem_w64(vm.mem, p, random_seed());
        mem_w64(vm.mem, p+8, random_seed());
        return true;
    }
    return plugin_error(str("unsupported import ", ns, ".", name));
}

fn plugin_call(vm: WasmVm&, m: const WasmModule&, name: const u8[:], args: const u64[:], results: i64) -> i64 {
    let idx = mod_find_export(m, name, 0);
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
            if !plugin_import(vm, m) { return -1; }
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

fn plugin_string(vm: WasmVm&, m: const WasmModule&, data: const u8[:], args: u64[>..]&) -> bool {
    let alloc: u64[4] = [0, 0, 1, data.len as u64];
    let p = plugin_call(vm, m, "cabi_realloc", alloc, 1);
    if p < 0 || p + data.len > vm.mem.len { return false; }
    copy_from(vm.mem[p..p+data.len], data);
    args.push(p as u64); args.push(data.len as u64);
    return true;
}

fn plugin_list(mem: const u8[:], p: i64, stride: i64) -> i64, i64, bool {
    if p < 0 || p + 8 > mem.len { return 0, 0, false; }
    let start = mem_r32(mem,p) as i64;
    let n = mem_r32(mem,p+4) as i64;
    return start, n, start + n*stride <= mem.len;
}

fn plugin_text(mem: const u8[:], p: i64) -> const u8[:], bool {
    let start, n, ok = plugin_list(mem,p,1);
    if !ok { return "", false; }
    let text = mem[start..start+n];
    // Match canonical UTF-8 lifting, including a literal U+FFFD.
    var pos: i64 = 0;
    var valid = true;
    each_utf8(text) {
        if it == 0xfffd && (pos+3 > n || text[pos] != 0xef || text[pos+1] != 0xbf || text[pos+2] != 0xbd) {
            valid = false;
        }
        pos += if it < 128 { 1 } else if it < 2048 { 2 } else if it < 65536 { 3 } else { 4 };
    }
    return text, valid;
}

fn plugin_path(path: const u8[:]) -> bool {
    if path.len == 0 || path.len > 4096 { return false; }
    var start: i64 = 0;
    for i in path.len+1 {
        if i == path.len || path[i] == '/' {
            if i == start || path[start..i] == "." || path[start..i] == ".." { return false; }
            start = i+1;
        } else if path[i] < 32 || path[i] == '\\' || path[i] == ':' { return false; }
    }
    return true;
}

struct Generated {
    path: StrSpan,
    data: StrSpan,
    remove: bool,
}

// Copy before post-return. Validate the entire change set before writing.
fn plugin_outputs(mem: const u8[:], p: i64, pool: u8[>..]&, files: Generated[>..]&) -> bool {
    if p < 0 || p+12 > mem.len { return false; }
    if mem[p] == 1 {
        let msg, ok = plugin_text(mem, p+4);
        return plugin_error(if ok { msg } else { "invalid error" });
    }
    if mem[p] != 0 { return false; }
    for k in 2 {
        let stride: i64 = if k == 0 { 16 } else { 8 };
        let base, n, ok = plugin_list(mem,p+4+8*k,stride);
        if !ok || n > MAX_PLUGIN_FILES { return false; }
        for i in n {
            let at = base+i*stride;
            let name, valid = plugin_text(mem,at);
            if !valid || !plugin_path(name) { return plugin_error("invalid generated file path"); }
            for f in files {
                if pool[f.path.start..f.path.start+f.path.len] == name { return plugin_error("duplicate generated file"); }
            }
            let path = StrSpan { start: pool.len, len: name.len };
            pool.append(name);
            var contents = StrSpan { start: pool.len, len: 0 };
            if k == 0 {
                let s, good = plugin_text(mem,at+8);
                if !good || s.len + pool.len > 67108864 { return plugin_error("invalid generated contents"); }
                contents.len = s.len;
                pool.append(s);
            }
            files.push(Generated { path: path, data: contents, remove: k == 1 });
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

fn raw_field(text: const u8[:], key: const u8[:]) -> const u8[:] {
    var r = json::reader(text);
    var first: i64 = 0;
    var last: i64 = 0;
    json::each_member(r) {
        let begin = r.pos;
        json::skip(r);
        if it == key { first = begin; last = r.pos; }
    }
    if first == last { return "{}"; }
    return text[first..last];
}

fn plugin_codegen(dir: const u8[:], schema_path: const u8[:], check: bool) -> bool {
    var path: u8[>..] = [];
    path_join(dir,"pen.json",path);
    var manifest: u8[>..] = [];
    if !read_file(path,manifest) { return plugin_error(str("cannot read ",path)); }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = json::parse(manifest,nodes,decoded);
    if !root { return plugin_error(err); }
    let name, selected = json::as_string(json::member(json::member(root,"compiler"),"plugin"));
    if !selected || !plugin_path(name) || contains(name,'/') { return plugin_error("missing or invalid compiler.plugin"); }
    let config = json::member(json::member(root,"plugins"),name);
    if !config || !json_is_obj(config) { return plugin_error(str("missing plugin configuration for ", name)); }
    let wasm, explicit = json::as_string(json::member(config,"wasm"));
    if explicit && wasm.len > 0 && wasm[0] == '/' { path.clear(); path.append(wasm); }
    else if explicit { path_join(dir,wasm,path); }
    else { path_join(dir,str("plugins/",name,".wasm"),path); }
    var bytes: u8[>..] = [];
    if !read_file(path,bytes) { return plugin_error(str("cannot read ", path)); }
    var schema: u8[>..] = [];
    if !read_file(schema_path,schema) { return plugin_error(str("cannot read ", schema_path)); }
    var m = WasmModule {};
    var vm = WasmVm {};
    if !plugin_decode(bytes,"pen:plugin/codegen@0.4.0",m) || !vm_instantiate(vm,m) {
        return plugin_error("cannot instantiate plugin reactor");
    }
    var timeout: i64 = 300;
    let limit = json::member(config,"timeout");
    if limit {
        let value, ok = json::as_i64(limit);
        if !ok || value < 1 || value > 86400 { return plugin_error("invalid plugin timeout"); }
        timeout = value;
    }
    vm.deadline_ns = clock_ns() + timeout*1000000000;
    vm.next_poll = 1;
    var args: u64[>..] = [];
    if !plugin_string(vm,m,schema,args) ||
       !plugin_string(vm,m,raw_field(manifest,"protocol"),args) ||
       !plugin_string(vm,m,raw_field(raw_field(manifest,"compiler"),"settings"),args) { return false; }
    let result = plugin_call(vm,m,GENERATE,args,1);
    if result < 0 { return false; }
    var pool: u8[>..] = [];
    var files: Generated[>..] = [];
    let valid = plugin_outputs(vm.mem,result,pool,files);
    let post: u64[1] = [result as u64];
    if plugin_call(vm,m,str("cabi_post_",GENERATE),post,0) < 0 || !valid { return plugin_error("invalid or rejected generation"); }
    if !apply_outputs(dir,pool,files,check) { return false; }
    print("plugin ",name," codegen complete");
    return true;
}
