// Resolve Pen methods from the component's public instance, following
// the canonical lifts to their private core functions. Only synchronous
// UTF-8 lifts into one wasm32 reactor share a VM and its memory.
import std;
import protocol;
import wasm_dec;
import plugin_abi;

struct LinkName {
    name: StrSpan,
    index: i64,
}

struct PluginLift {
    func: i64 = -1,
    memory: i64 = -1,
    realloc: i64 = -1,
    post: i64 = -1,
}

struct LiftGroup {
    shim: i64 = -1,
    start: i64 = 0,
    count: i64 = 0,
}

root struct LiftTable {
    core: i64[>..] = [],
    functions: LinkName[>..] = [],
    memories: LinkName[>..] = [],
    lifts: PluginLift[>..] = [],
    shims: ReactorModule[>..] = [],
    groups: LiftGroup[>..] = [],
    names: LinkName[>..] = [],
    selected: i64 = -1,
    compiler_group: i64 = -1,
}

fn link_name(src: const u8[:], r: Rdr&) -> StrSpan {
    let name = component_name(src,r);
    return StrSpan { start: r.pos-name.len, len: name.len };
}

fn link_index(src: const u8[:], r: Rdr&) -> i64 {
    let n = r_uleb(src,r);
    if n > 0xffffffff { r.bad = true; return 0; }
    return n as i64;
}

fn link_count(src: const u8[:], r: Rdr&) -> i64 {
    let n = link_index(src,r);
    if n > r.end-r.pos { r.bad = true; return 0; }
    return n;
}

fn core_instance(src: const u8[:], r: Rdr&, t: LiftTable&, total: i64) -> bool {
    let kind = r_u8(src,r);
    var module_id: i64 = -1;
    if kind == 0 {
        module_id = link_index(src,r);
        if module_id >= total { return false; }
    } else if kind != 1 { return false; }
    for _ in link_count(src,r) {
        let _ = component_name(src,r);
        let sort = r_u8(src,r);
        let idx = link_index(src,r);
        if r.bad || (kind == 0 && (sort != 0x12 || idx >= t.core.len)) { return false; }
    }
    t.core.push(module_id);
    return !r.bad;
}

fn link_alias(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let sort = r_u8(src,r);
    if sort == 0 {
        let kind = r_u8(src,r);
        if r_u8(src,r) != 1 { return false; }
        let owner = link_index(src,r);
        let name = link_name(src,r);
        if r.bad || owner >= t.core.len { return false; }
        let alias = LinkName { name: name, index: owner };
        if kind == 0 { t.functions.push(alias); }
        else if kind == 2 { t.memories.push(alias); }
        else if kind > 4 { return false; }
        return true;
    }
    if r_u8(src,r) != 0 { return false; }
    let from = link_index(src,r);
    let _ = component_name(src,r);
    if sort == 1 { t.lifts.push(PluginLift {}); }
    return !r.bad && from < t.groups.len && (sort == 1 || sort == 3);
}

fn link_canonical(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let kind = r_u8(src,r);
    // Canonical lowerings and resource operations add a core function.
    // They cannot themselves implement a public Pen export.
    if kind != 0 { t.functions.push(LinkName { name: StrSpan {0,0}, index: -1 }); }
    if kind >= 2 && kind <= 4 {
        let _ = link_index(src,r);
        return !r.bad;
    }
    if kind > 1 || r_u8(src,r) != 0 { return false; }
    var lift = PluginLift { func: link_index(src,r) };
    for _ in link_count(src,r) {
        let op = r_u8(src,r);
        if op == 0 { continue; }
        if op == 3 && lift.memory < 0 { lift.memory = link_index(src,r); }
        else if op == 4 && lift.realloc < 0 { lift.realloc = link_index(src,r); }
        else if op == 5 && lift.post < 0 { lift.post = link_index(src,r); }
        else { return false; }
    }
    if kind == 0 {
        let _ = link_index(src,r);
        t.lifts.push(lift);
    }
    return !r.bad;
}

fn link_group(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let kind = r_u8(src,r);
    var group = LiftGroup { start: t.names.len };
    if kind == 0 {
        group.shim = link_index(src,r);
        if group.shim >= t.shims.len { return false; }
    } else if kind != 1 { return false; }
    for _ in link_count(src,r) {
        if kind == 1 && r_u8(src,r) > 1 { return false; }
        let name = link_name(src,r);
        let sort = r_u8(src,r);
        let index = link_index(src,r);
        if r.bad { return false; }
        if sort == 1 {
            if index >= t.lifts.len { return false; }
            t.names.push(LinkName { name: name, index: index });
        } else if sort != 3 { return false; }
    }
    group.count = t.names.len-group.start;
    t.groups.push(group);
    return !r.bad;
}

// Type references on imports and optional export annotations.
fn link_type(src: const u8[:], r: Rdr&, sort: u8) -> bool {
    if sort == 3 {
        let bound = r_u8(src,r);
        if bound == 1 { return true; }
        if bound != 0 { return false; }
    } else if sort != 1 && sort != 5 { return false; }
    let _ = link_index(src,r);
    return !r.bad;
}

fn read_lifts(src: const u8[:], iface: const u8[:], total: i64, t: LiftTable&) -> bool {
    var r = Rdr { pos: 8, end: src.len, bad: false };
    while r.pos < src.len {
        let id = r_u8(src,r);
        let size = link_count(src,r);
        if r.bad { return false; }
        let end = r.pos+size;
        if id == 4 { t.shims.push(ReactorModule { first: r.pos, end: end }); }
        if id == 0 || id == 1 || id == 3 || id == 4 || id == 7 { r.pos = end; continue; }
        r.end = end;
        for _ in link_count(src,r) {
            if id == 2 {
                if !core_instance(src,r,t,total) { return false; }
            } else if id == 5 {
                if !link_group(src,r,t) { return false; }
            } else if id == 6 {
                if !link_alias(src,r,t) { return false; }
            } else if id == 8 {
                if !link_canonical(src,r,t) { return false; }
            } else if id == 10 {
                if r_u8(src,r) > 1 { return false; }
                let _ = component_name(src,r);
                let sort = r_u8(src,r);
                if !link_type(src,r,sort) { return false; }
                if sort == 5 { t.groups.push(LiftGroup {}); }
                if sort == 1 { t.lifts.push(PluginLift {}); }
            } else if id == 11 {
                let name,index,instance = component_instance_export(src,r);
                if !instance || index >= t.groups.len as u64 { return false; }
                if name == "pen:plugin/compiler@0.4.0" {
                    if t.compiler_group >= 0 { return false; }
                    t.compiler_group = index as i64;
                }
                if name == iface {
                    if t.selected >= 0 { return false; }
                    t.selected = index as i64;
                }
                let alias = t.groups[index as i64];
                t.groups.push(alias);
            } else { return false; }
            if r.bad { return false; }
        }
        if r.bad || r.pos != end { return false; }
        r.end = src.len;
    }
    return t.selected >= 0;
}

// wit-component commonly packages a group of lifted methods by passing
// them to a small component which exports the functions with public names.
// Resolve the imported function indices by name, independently of types.
fn shim_methods(src: const u8[:], shim: ReactorModule, args: const LinkName[:], methods: LinkName[>..]&) -> bool {
    if shim.end-shim.first < 8 || src[shim.first..shim.first+8] != "\0asm\x0d\0\x01\0" { return false; }
    var funcs: i64[>..] = [];
    var r = Rdr { pos: shim.first+8, end: shim.end, bad: false };
    while r.pos < shim.end {
        let id = r_u8(src,r);
        let size = link_count(src,r);
        if r.bad { return false; }
        if id == 0 || id == 7 { r.pos += size; continue; }
        if id != 10 && id != 11 { return false; }
        r.end = r.pos+size;
        for _ in link_count(src,r) {
            if r_u8(src,r) > 1 { return false; }
            let name = link_name(src,r);
            let sort = r_u8(src,r);
            if id == 10 {
                if !link_type(src,r,sort) { return false; }
                if sort == 1 {
                    var found: i64 = -1;
                    for arg in args {
                        let key = arg.name;
                        if src[name.start..name.start+name.len] == src[key.start..key.start+key.len] {
                            if found >= 0 { return false; }
                            found = arg.index;
                        }
                    }
                    if found < 0 { return false; }
                    funcs.push(found);
                } else if sort != 3 { return false; }
            } else {
                let index = link_index(src,r);
                let typed = r_u8(src,r);
                if typed == 1 {
                    if r_u8(src,r) != sort || !link_type(src,r,sort) { return false; }
                } else if typed != 0 { return false; }
                if sort == 1 {
                    if index >= funcs.len { return false; }
                    let f = funcs[index];
                    methods.push(LinkName { name: name, index: f });
                    funcs.push(f);
                } else if sort != 3 { return false; }
            }
            if r.bad { return false; }
        }
        if r.bad || r.pos != r.end { return false; }
        r.end = shim.end;
    }
    return true;
}

fn group_methods(src: const u8[:], t: const LiftTable&, index: i64, methods: LinkName[>..]&) -> bool {
    let group = t.groups[index];
    let args = t.names[group.start..group.start+group.count];
    if group.shim >= 0 { return shim_methods(src,t.shims[group.shim],args,methods); }
    methods.append(args);
    return true;
}

fn linked_export(src: const u8[:], m: const WasmModule&, item: LinkName, kind: u8) -> i64 {
    let name = item.name;
    return mod_find_export(m,src[name.start..name.start+name.len],kind);
}

fn bind_method(m: WasmModule&, exports: WasmExport[>..]&, name: const u8[:], index: i64, kind: u8) -> bool {
    if index < 0 { return false; }
    for exp in exports { if mod_str(m,exp.name_span) == name { return false; } }
    let key = mod_push_str(m,name);
    exports.push(WasmExport { name_span: key, kind: kind, index: index });
    return true;
}

fn decode_lifted(src: const u8[:], iface: const u8[:], modules: const ReactorModule[:], m: WasmModule&) -> bool {
    var t = LiftTable {};
    if !read_lifts(src,iface,modules.len,t) { return false; }
    var methods: LinkName[>..] = [];
    if !group_methods(src,t,t.selected,methods) || methods.len == 0 { return false; }
    // Test discovery returns overlays. The compiler builds them in the
    // same reactor so session resources keep their original ownership.
    let first_compiler = methods.len;
    if iface == "pen:plugin/tests@0.4.0" && t.compiler_group >= 0 {
        if !group_methods(src,t,t.compiler_group,methods) { return false; }
    }

    // Restrict calls to the selected methods and their ABI helpers.
    var owner: i64 = -1;
    var allocator: i64 = -1;
    var exports: WasmExport[>..] = [];
    for method,i in methods {
        let lift = t.lifts[method.index];
        if lift.func < 0 || lift.func >= t.functions.len || lift.memory < 0 || lift.memory >= t.memories.len ||
           lift.realloc >= t.functions.len || lift.post >= t.functions.len { return false; }
        let func = t.functions[lift.func];
        let mem = t.memories[lift.memory];
        if func.index < 0 || func.index != mem.index { return false; }
        if owner < 0 {
            owner = func.index;
            let index = t.core[owner];
            if index < 0 { return false; }
            let core = modules[index];
            if !decode_wasm_module(src[core.first..core.end],m) { return false; }
            if !bind_method(m,exports,"memory",0,2) { return false; }
        }
        if owner != func.index || linked_export(src,m,mem,2) != 0 { return false; }
        let label = method.name;
        let method_name = src[label.start..label.start+label.len];
        if lift.realloc >= 0 {
            let alloc = t.functions[lift.realloc];
            if alloc.index != owner { return false; }
            let index = linked_export(src,m,alloc,0);
            if allocator < 0 {
                allocator = index;
                if !bind_method(m,exports,"cabi_realloc",allocator,0) { return false; }
            } else if allocator != index { return false; }
        } else if method_name != "[method]session.watched" && method_name != "[method]session.close" {
            return false;
        }
        let api = if i < first_compiler { iface } else { "pen:plugin/compiler@0.4.0" };
        let name = str(api,"#",method_name);
        if !bind_method(m,exports,name,linked_export(src,m,func,0),0) { return false; }
        if lift.post >= 0 {
            let post = t.functions[lift.post];
            if post.index != owner || !bind_method(m,exports,str("cabi_post_",name),linked_export(src,m,post,0),0) { return false; }
        }
    }
    // Preserve the reactor initializer and resource destructor. Neither
    // appears among the lifted methods of an exported interface.
    for exp in m.exports {
        let key = mod_str(m,exp.name_span);
        if exp.kind == 0 && (key == "cm32p2_initialize" || key == "pen:plugin/compiler@0.4.0#[dtor]session" ||
            key == "cm32p2|pen:plugin/compiler@0.4|session_dtor") { exports.push(exp); }
    }
    m.exports.clear();
    m.exports.append(exports);
    return true;
}
