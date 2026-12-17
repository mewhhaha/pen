// Pen's synchronous wasm32 plugin interfaces. Normalize Standard32
// names once at load time so the ABI call paths share argument handling,
// post-return, deadlines and file/process grants with wit-bindgen.
import std;
import wasm_dec;
import wasm_vm;
import plugin_core;
import text_util;

fn standard_namespace(ns: const u8[:], out: u8[>..]&) -> bool {
    if starts_with(ns,"cm32p2|_ex_") {
        out.append("[export]");
        out.append(ns[11..]);
    } else if starts_with(ns,"cm32p2|") {
        out.append(ns[7..]);
    } else { return false; }
    // Standard32 uses the compatibility track, the outer component
    // still carries the actual version.
    if ends_with(ns,"@0.4") || ends_with(ns,"@0.2") { out.append(".0"); }
    return true;
}

fn standard_export(name: const u8[:], out: u8[>..]&) -> bool {
    if name == "cm32p2_memory" { out.append("memory"); return true; }
    if name == "cm32p2_realloc" { out.append("cabi_realloc"); return true; }
    if !starts_with(name,"cm32p2|pen:plugin/") { return false; }
    var split: i64 = 7;
    while split < name.len && name[split] != '|' { split += 1; }
    if split >= name.len || !ends_with(name[..split],"@0.4") { return false; }
    let method = name[split+1..];
    let post = ends_with(method,"_post");
    if post { out.append("cabi_post_"); }
    out.append(name[7..split]);
    out.append(".0#");
    if post { out.append(method[..method.len-5]); }
    else if method == "session_dtor" { out.append("[dtor]session"); }
    else { out.append(method); }
    return true;
}

fn normalize_reactor(m: WasmModule&) -> bool {
    var name: u8[>..] = [];
    for i in m.exports.len {
        name.clear();
        let exp = m.exports[i];
        if standard_export(mod_str(m,exp.name_span),name) {
            if mod_find_export(m,name,exp.kind) >= 0 { return false; }
            let sp = mod_push_str(m,name);
            m.exports[i].name_span = sp;
        }
    }
    for i in m.imports.len {
        name.clear();
        let imp = m.imports[i];
        if !standard_namespace(mod_str(m,imp.mod_span),name) { continue; }
        let sp = mod_push_str(m,name);
        m.imports[i].mod_span = sp;
        let method = mod_str(m,imp.name_span);
        name.clear();
        if method == "session_new" { name.append("[resource-new]session"); }
        if method == "session_rep" { name.append("[resource-rep]session"); }
        if method == "session_drop" { name.append("[resource-drop]session"); }
        if method == "child_drop" { name.append("[resource-drop]child"); }
        if name.len > 0 {
            let resource = mod_push_str(m,name);
            m.imports[i].name_span = resource;
        }
    }
    return true;
}

struct ReactorModule {
    first: i64,
    end: i64,
}

// Forwarding components can wrap a normal reactor without adding code.
// Resolve instance indices and names through each explicit pass-through.
// Spans are absolute offsets into the original component, including
// names in an outer wrapper that are no longer in the selected slice.
struct PluginInstance {
    component: i64 = -1,
    imported: bool = false,
    alias: bool = false,
    method_start: i64 = 0,
    method_count: i64 = 0,
    host: StrSpan = StrSpan {0,0},
    arg_start: i64 = 0,
    arg_count: i64 = 0,
    first: i64 = 0,
    end: i64 = 0,
}

struct ForwardMethod {
    owner: i64,
    inner: StrSpan,
    outer: StrSpan,
}

root struct ForwardRoute {
    composed: bool = false,
    methods: ForwardMethod[>..] = [],
    // Keep method names across nested instances. Owner indices are local
    // to the wrapper, so rebind them when importing an argument.
    groups: ForwardMethod[>..] = [],
    args: PluginInstance[>..] = [],
    iface: StrSpan = StrSpan {0,0},
    compiler: StrSpan = StrSpan {0,0},
}

fn forwarded_import(src: const u8[:], route: const ForwardRoute&, key: const u8[:]) -> PluginInstance {
    for arg in route.args {
        if key == src[arg.first..arg.end] { return arg; }
    }
    return PluginInstance {};
}

fn host_interface(name: const u8[:]) -> bool {
    return starts_with(name,"wasi:") || name == "pen:plugin/types@0.4.0" ||
           name == "pen:plugin/log@0.4.0" || name == "pen:plugin/files@0.4.0" ||
           name == "pen:plugin/process@0.4.0" || name == "pen:plugin/guest@0.4.0";
}

fn component_name(src: const u8[:], r: Rdr&) -> const u8[:] {
    let n = r_uleb(src,r);
    if r.bad || n > (r.end-r.pos) as u64 { r.bad = true; return src[..0]; }
    let at = r.pos;
    r.pos += n as i64;
    return src[at..r.pos];
}

fn component_instance_export(src: const u8[:], r: Rdr&) -> const u8[:],u64,bool {
    if r_u8(src,r) > 1 { r.bad = true; }
    let name = component_name(src,r);
    let kind = r_u8(src,r);
    let index = r_uleb(src,r);
    let typed = r_u8(src,r);
    if typed == 1 && kind == 5 && r_u8(src,r) == 5 {
        let _ = r_uleb(src,r);
    } else if typed != 0 { r.bad = true; }
    return name,index,kind == 5;
}

// Check the selected child's imports too. A missing argument must not
// silently become a direct host binding. Arguments can arrive in any order.
fn forwarding_arguments(src: const u8[:], child: ReactorModule, args: PluginInstance[:]) -> bool {
    var r = Rdr { pos: child.first+8, end: child.end, bad: false };
    if r.pos > r.end { return false; }
    var remaining = args.len;
    while r.pos < r.end {
        let id = r_u8(src,r);
        let n = r_uleb(src,r);
        if r.bad || n > (r.end-r.pos) as u64 { return false; }
        let next = r.pos+n as i64;
        if id == 10 {
            var part = Rdr { pos: r.pos, end: next, bad: false };
            let count = r_uleb(src,part);
            if part.bad || count > remaining as u64 { return false; }
            for _ in count as i64 {
                if r_u8(src,part) > 1 { return false; }
                let name = component_name(src,part);
                if r_u8(src,part) != 5 { return false; }
                let _ = r_uleb(src,part);
                var index = remaining-1;
                while index >= 0 && name != src[args[index].first..args[index].end] { index -= 1; }
                if index < 0 { return false; }
                remaining -= 1;
                let matched = args[index];
                args[index] = args[remaining];
                args[remaining] = matched;
            }
            if part.bad || part.pos != next { return false; }
        }
        r.pos = next;
    }
    return remaining == 0;
}

// A wrapper may alias individual functions and group them back into an
// interface. Keep their source instance and both names, so an outer rename
// never exposes a method omitted by an inner wrapper.
fn forwarded_method(src: const u8[:], methods: const ForwardMethod[:], key: const u8[:]) -> ForwardMethod {
    for method in methods {
        let outer = method.outer;
        if key == src[outer.start..outer.start+outer.len] { return method; }
    }
    return ForwardMethod {-1,StrSpan {0,0},StrSpan {0,0}};
}

fn forward_group(src: const u8[:], part: Rdr&, functions: const ForwardMethod[:],
                 instances: PluginInstance[>..]&, methods: ForwardMethod[>..]&) -> bool {
    let count = r_uleb(src,part);
    if part.bad || count > (part.end-part.pos) as u64 { return false; }
    let start = methods.len;
    var owner: i64 = -1;
    for _ in count as i64 {
        if r_u8(src,part) > 1 { return false; }
        let name = component_name(src,part);
        let label = StrSpan {part.pos-name.len,name.len};
        let sort = r_u8(src,part);
        let index = r_uleb(src,part);
        if part.bad { return false; }
        if sort == 3 { continue; }
        if sort != 1 || index >= functions.len as u64 { return false; }
        let source = functions[index as i64];
        if owner < 0 { owner = source.owner; }
        if owner != source.owner { return false; }
        methods.push(ForwardMethod {owner,source.inner,label});
    }
    if owner < 0 { return false; }
    var group = instances[owner];
    group.method_start = start;
    group.method_count = methods.len-start;
    instances.push(group);
    return true;
}

fn forwarding_component(src: const u8[:], base: i64, limit: i64, iface: const u8[:],
                        compiler_name: const u8[:], route: ForwardRoute&) -> i64,i64 {
    var modules: ReactorModule[>..] = [];
    var instances: PluginInstance[>..] = [];
    var bindings: PluginInstance[>..] = [];
    var functions: ForwardMethod[>..] = [];
    var selected = PluginInstance {};
    var compiler = PluginInstance {};
    var r = Rdr { pos: base+8, end: limit, bad: false };
    while r.pos < r.end {
        let id = r_u8(src,r);
        let n = r_uleb(src,r);
        if r.bad || n > (r.end-r.pos) as u64 { return 0,0; }
        let next = r.pos + n as i64;
        if id == 4 {
            modules.push(ReactorModule { first: r.pos, end: next });
        } else if id == 5 || id == 6 || id == 10 || id == 11 {
            var part = Rdr { pos: r.pos, end: next, bad: false };
            let count = r_uleb(src,part);
            if part.bad || count > n { return 0,0; }
            for _ in count as i64 {
                if id == 10 {
                    if r_u8(src,part) > 1 { return 0,0; }
                    let name = component_name(src,part);
                    let end = part.pos;
                    if r_u8(src,part) != 5 { return 0,0; }
                    let _ = r_uleb(src,part);
                    var arg = PluginInstance { imported: true, host: StrSpan {end-name.len,name.len} };
                    if base == 0 {
                        if !host_interface(name) { return 0,0; }
                    } else {
                        arg = forwarded_import(src,route,name);
                        if !arg.imported { return 0,0; }
                    }
                    instances.push(arg);
                } else if id == 5 {
                    let kind = r_u8(src,part);
                    if kind == 1 {
                        if !forward_group(src,part,functions,instances,route.groups) { return 0,0; }
                        continue;
                    }
                    if kind != 0 { return 0,0; }
                    let index = r_uleb(src,part);
                    let args = r_uleb(src,part);
                    if part.bad || index >= modules.len as u64 || args > n { return 0,0; }
                    let arg_start = bindings.len;
                    for _ in args as i64 {
                        let name = component_name(src,part);
                        let end = part.pos;
                        if r_u8(src,part) != 5 { return 0,0; }
                        let from = r_uleb(src,part);
                        if part.bad || from >= instances.len as u64 { return 0,0; }
                        var source = instances[from as i64];
                        if !source.imported { route.composed = true; return 0,0; }
                        source.first = end-name.len;
                        source.end = end;
                        bindings.push(source);
                    }
                    instances.push(PluginInstance { component: index as i64, arg_start: arg_start,
                        arg_count: bindings.len-arg_start });
                } else if id == 6 {
                    let sort = r_u8(src,part);
                    if r_u8(src,part) != 0 { return 0,0; }
                    let from = r_uleb(src,part);
                    let name = component_name(src,part);
                    if part.bad || from >= instances.len as u64 { return 0,0; }
                    if sort == 5 {
                        let source = instances[from as i64];
                        if source.component < 0 || source.alias { return 0,0; }
                        instances.push(PluginInstance { component: source.component, alias: true,
                            arg_start: source.arg_start, arg_count: source.arg_count,
                            first: part.pos-name.len, end: part.pos });
                    } else if sort == 1 {
                        let group = instances[from as i64];
                        if !group.alias && !group.imported { return 0,0; }
                        let key = StrSpan {part.pos-name.len,name.len};
                        if group.method_count == 0 {
                            functions.push(ForwardMethod {from as i64,key,key});
                        } else {
                            let start = group.method_start;
                            let method = forwarded_method(src,route.groups[start..start+group.method_count],name);
                            if method.owner < 0 { return 0,0; }
                            let owner = if group.imported { from as i64 } else { method.owner };
                            functions.push(ForwardMethod {owner,method.inner,key});
                        }
                    } else if sort != 3 { return 0,0; }
                } else {
                    let name,index,instance = component_instance_export(src,part);
                    if part.bad || !instance || index >= instances.len as u64 { return 0,0; }
                    let source = instances[index as i64];
                    if !source.alias { return 0,0; }
                    if name == compiler_name { compiler = source; }
                    if name == iface {
                        if selected.component >= 0 { return 0,0; }
                        selected = source;
                    }
                    instances.push(source);
                }
                if part.bad { return 0,0; }
            }
            if part.pos != next { return 0,0; }
        // Definitions alone never instantiate a module or run its start.
        } else if id != 0 && id != 1 && id != 3 && id != 7 { return 0,0; }
        r.pos = next;
    }
    if selected.component < 0 { return 0,0; }
    let target = modules[selected.component];
    let begin = selected.arg_start;
    if !forwarding_arguments(src,target,bindings[begin..begin+selected.arg_count]) { return 0,0; }
    if selected.method_count != 0 {
        let start = selected.method_start;
        let group = route.groups[start..start+selected.method_count];
        if route.methods.len == 0 {
            route.methods.append(group);
        } else {
            for i in route.methods.len {
                let key = route.methods[i].inner;
                let method = forwarded_method(src,group,src[key.start..key.start+key.len]);
                if method.owner < 0 { return 0,0; }
                route.methods[i].inner = method.inner;
            }
        }
    }
    route.args.clear();
    route.args.append(bindings[begin..begin+selected.arg_count]);
    route.iface = StrSpan {selected.first,selected.end-selected.first};
    route.compiler = StrSpan {0,0};
    if compiler.component == selected.component && compiler.arg_start == begin {
        route.compiler = StrSpan {compiler.first,compiler.end-compiler.first};
    }
    return target.first,target.end;
}

// Imported lists are allocated with the reactor's realloc while its
// exported function is suspended. The copied bytes belong to the plugin.
fn return_bytes(vm: WasmVm&, m: const WasmModule&, at: i64, data: const u8[:], stride: i64 = 1) -> bool {
    if at+8 > vm.mem.len { return false; }
    let p = import_allocate(vm,m,stride,data.len);
    if p < 0 || p%stride != 0 || p+data.len > vm.mem.len { return false; }
    copy_from(vm.mem[p..p+data.len],data);
    mem_w32(vm.mem,at,p as! u32);
    mem_w32(vm.mem,at+4,(data.len/stride) as! u32);
    return true;
}

// Each canonical lift and lowering has its own allocator and encoding.
// A core reactor gets its defaults after name normalization.
fn hook_allocator(m: const WasmModule&, idx: i64) -> bool {
    if idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import { return false; }
    let ty = m.types[m.funcs[idx].type_idx];
    if ty.param_len != 4 || ty.res_len != 1 { return false; }
    for i in 4 { if m.type_pool[ty.param_start+i] != VT_I32 { return false; } }
    return m.type_pool[ty.res_start] == VT_I32;
}

// A nested allocator call must finish synchronously, so the suspended
// import still identifies the allocator for every item in a returned list.
fn import_allocate(vm: WasmVm&, m: const WasmModule&, alignment: i64, size: i64) -> i64 {
    let args: u64[4] = [0,0,alignment as u64,size as u64];
    if m.graph_start >= 0 {
        return graph_realloc(vm,m,m.imports[vm.yield_func_idx].canonical.realloc,args);
    }
    let idx = m.imports[m.funcs[vm.yield_func_idx].import_idx].canonical.realloc;
    if !hook_allocator(m,idx) { return -1; }
    var out: u64[>..] = [];
    if vm_call_nested(vm,m,idx,args,out) != VM_DONE { return -1; }
    return u32v(out[0]) as i64;
}

const WIT_UTF16: u8 = 1;
const WIT_COMPACT: u8 = 2;
const WIT_WIDE: i64 = 2147483648;

fn method_options(m: const WasmModule&, name: const u8[:]) -> CanonicalOptions {
    for e in m.exports {
        if e.kind == 0 && mod_str(m,e.name_span) == name { return e.canonical; }
    }
    return CanonicalOptions {};
}

fn wide_unit(out: u8[>..]&, value: i64) {
    out.push((value & 255) as u8);
    out.push((value >> 8) as u8);
}

// Compact strings use untagged Latin-1 if every scalar fits. Otherwise
// the high bit selects UTF-16 and the length counts code units.
fn canonical_string(text: const u8[:], encoding: u8, out: u8[>..]&) -> i64 {
    var wide = encoding == WIT_UTF16;
    if !wide {
        each_utf8(text) {
            if it > 255 { wide = true; }
            else if !wide { out.push(it as u8); }
        }
        if !wide { return out.len; }
        out.clear();
    }
    each_utf8(text) {
        if it < 65536 { wide_unit(out,it); }
        else {
            let code = it-65536;
            wide_unit(out,0xd800+(code>>10));
            wide_unit(out,0xdc00+(code&1023));
        }
    }
    return out.len/2 + (if encoding == WIT_COMPACT { WIT_WIDE } else { 0 });
}

fn read_string(mem: const u8[:], p: i64, size: i64, encoding: u8) -> u8[>..],bool {
    var text: u8[>..] = [];
    if encoding == 0 {
        if p+size > mem.len { return text,false; }
        let valid = valid_utf8_bytes(mem[p..p+size]);
        if valid { text.append(mem[p..p+size]); }
        return text,valid;
    }
    if p%2 != 0 { return text,false; }
    if encoding == WIT_COMPACT && size < WIT_WIDE {
        if p+size > mem.len { return text,false; }
        for b in mem[p..p+size] { push_utf8(text,b as i64); }
        return text,true;
    }
    let count = if encoding == WIT_COMPACT { size-WIT_WIDE } else { size };
    let end = p+count*2;
    if end > mem.len { return text,false; }
    var i = p;
    while i < end {
        var c = (mem[i] as i64) | ((mem[i+1] as i64)<<8);
        i += 2;
        if c >= 0xd800 && c <= 0xdfff {
            if c >= 0xdc00 || i >= end { return text,false; }
            let low = (mem[i] as i64) | ((mem[i+1] as i64)<<8);
            i += 2;
            if low < 0xdc00 || low > 0xdfff { return text,false; }
            c = 65536+((c-0xd800)<<10)+(low-0xdc00);
        }
        push_utf8(text,c);
    }
    return text,true;
}

fn return_string(vm: WasmVm&, m: const WasmModule&, at: i64, text: const u8[:], encoding: u8) -> bool {
    if encoding == 0 { return return_bytes(vm,m,at,text); }
    var data: u8[>..] = [];
    let size = canonical_string(text,encoding,data);
    if !return_bytes(vm,m,at,data,2) { return false; }
    mem_w32(vm.mem,at+4,size as u32);
    return true;
}
