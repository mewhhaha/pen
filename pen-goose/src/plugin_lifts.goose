// Resolve Pen methods from the component's public instance, following
// synchronous canonical lifts to core functions and wasm32 memories.
import std;
import protocol;
import wasm_dec;
import wasm_vm;
import plugin_abi;
import plugin_core;

struct LinkName {
    name: StrSpan,
    index: i64,
    lower: i64 = -1,
    sort: u8 = 0,
    intrinsic: u8 = 0,
    resource: i64 = -1,
    forward: i64 = -1,
}

struct CoreGroup {
    module_id: i64,
    start: i64,
    count: i64,
    has_table: bool = false,
}

struct PluginLift {
    encoding: u8 = 0,
    interface_name: StrSpan = StrSpan {0,0},
    member: StrSpan = StrSpan {0,0},
    func: i64 = -1,
    memory: i64 = -1,
    realloc: i64 = -1,
    post: i64 = -1,
}

struct LiftGroup {
    import_name: StrSpan = StrSpan {0,0},
    shim: i64 = -1,
    start: i64 = 0,
    count: i64 = 0,
}

root struct LiftTable {
    core: CoreGroup[>..] = [],
    fields: LinkName[>..] = [],
    tables: LinkName[>..] = [],
    lowerings: PluginLift[>..] = [],
    functions: LinkName[>..] = [],
    memories: LinkName[>..] = [],
    globals: LinkName[>..] = [],
    tags: LinkName[>..] = [],
    lifts: PluginLift[>..] = [],
    shims: ReactorModule[>..] = [],
    groups: LiftGroup[>..] = [],
    names: LinkName[>..] = [],
    selected: i64 = -1,
    compiler_group: i64 = -1,
    types: ResourceType[>..] = [],
    session: i64 = -1,
    initializer: i64 = -1,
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

// Track component type indices separately from functions. An alias of an
// imported resource identifies its host interface. The Pen compiler owns
// the session type and can provide a destructor through a table shim.
struct ResourceType {
    group: i64 = -1,
    name: StrSpan = StrSpan {0,0},
    dtor: i64 = -1,
    local: bool = false,
}

fn skip_optional_value(src: const u8[:], r: Rdr&) -> bool {
    let present = r_u8(src,r);
    if present == 1 { let _ = link_index(src,r); }
    return present <= 1 && !r.bad;
}

// Skip value declarations before a local resource in the same section.
// A value type is either a one-byte primitive or a signed LEB type index.
fn skip_component_type(src: const u8[:], r: Rdr&, tag: u8) -> bool {
    if (tag >= 0x73 && tag <= 0x7f) || tag == 0x64 { return true; }
    if tag == 0x70 || tag == 0x6b || tag == 0x69 || tag == 0x68 {
        let _ = link_index(src,r);
    } else if tag == 0x6a {
        return skip_optional_value(src,r) && skip_optional_value(src,r);
    } else if tag == 0x40 || (tag >= 0x6d && tag <= 0x72) {
        for _ in link_count(src,r) {
            if tag != 0x6f { let _ = component_name(src,r); }
            if tag == 0x71 {
                if !skip_optional_value(src,r) || r_u8(src,r) != 0 { return false; }
            } else if tag != 0x6d && tag != 0x6e { let _ = link_index(src,r); }
        }
        if tag == 0x40 {
            let result = r_u8(src,r);
            if result == 0 { let _ = link_index(src,r); }
            else if result != 1 || r_u8(src,r) != 0 { return false; }
        }
    } else { return false; }
    return !r.bad;
}

fn link_types(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let count = link_count(src,r);
    var scan = true;
    for _ in count {
        var item = ResourceType {};
        if scan {
            let tag = r_u8(src,r);
            if tag == 0x3f {
                if r_u8(src,r) != VT_I32 { return false; }
                let destructor = r_u8(src,r);
                if destructor == 1 {
                    item.dtor = link_index(src,r);
                    if item.dtor >= t.functions.len { return false; }
                } else if destructor != 0 { return false; }
                item.local = true;
            } else if !skip_component_type(src,r,tag) {
                // Nested types introduce their own index spaces. Their
                // declarations are opaque to this single-reactor linker.
                scan = false;
            }
        }
        t.types.push(item);
    }
    r.pos = r.end;
    return !r.bad;
}

fn core_instance(src: const u8[:], r: Rdr&, t: LiftTable&, total: i64) -> bool {
    let kind = r_u8(src,r);
    var module_id: i64 = -1;
    if kind == 0 {
        module_id = link_index(src,r);
        if module_id >= total { return false; }
    } else if kind != 1 { return false; }
    let first = t.fields.len;
    var has_table = false;
    for _ in link_count(src,r) {
        let name = link_name(src,r);
        let sort = r_u8(src,r);
        let idx = link_index(src,r);
        if r.bad || (kind == 0 && (sort != 0x12 || idx >= t.core.len)) { return false; }
        if kind == 1 && sort == 0 && idx >= t.functions.len { return false; }
        if kind == 1 && sort == 1 {
            if idx >= t.tables.len { return false; }
            has_table = true;
        }
        if kind == 1 && ((sort == 2 && idx >= t.memories.len) || (sort == 3 && idx >= t.globals.len) ||
                         (sort == 4 && idx >= t.tags.len) || sort > 4) { return false; }
        t.fields.push(LinkName { name: name, index: idx, sort: sort });
    }
    t.core.push(CoreGroup { module_id: module_id, start: first, count: t.fields.len-first, has_table: has_table });
    return !r.bad;
}

fn method_index(src: const u8[:], methods: const LinkName[:], name: const u8[:]) -> i64 {
    var found: i64 = -1;
    for method in methods {
        let key = method.name;
        if name != src[key.start..key.start+key.len] { continue; }
        if found >= 0 { return -1; }
        found = method.index;
    }
    return found;
}

fn link_alias(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let sort = r_u8(src,r);
    if sort == 0 {
        let kind = r_u8(src,r);
        if r_u8(src,r) != 1 { return false; }
        let owner = link_index(src,r);
        let name = link_name(src,r);
        if r.bad || owner >= t.core.len { return false; }
        var alias = LinkName { name: name, index: owner };
        let group = t.core[owner];
        if group.module_id < 0 {
            // Alias through a synthetic instance, including re-exports
            // under a different name. Its fields refer to earlier aliases.
            var found = false;
            for field in t.fields[group.start..group.start+group.count] {
                let key = field.name;
                if src[key.start..key.start+key.len] != src[name.start..name.start+name.len] { continue; }
                if found || field.sort != kind { return false; }
                alias = core_binding(t,field);
                found = true;
            }
            if !found { return false; }
        }
        if kind == 0 { t.functions.push(alias); }
        else if kind == 1 { t.tables.push(alias); }
        else if kind == 2 { t.memories.push(alias); }
        else if kind == 3 { t.globals.push(alias); }
        else if kind == 4 { t.tags.push(alias); }
        else { return false; }
        return true;
    }
    if r_u8(src,r) != 0 { return false; }
    let from = link_index(src,r);
    let name = link_name(src,r);
    if r.bad || from >= t.groups.len { return false; }
    if sort == 1 {
        let imported = t.groups[from].import_name;
        if imported.len != 0 {
            t.lifts.push(PluginLift { interface_name: imported, member: name });
        } else {
            // A local alias retains the lift's memory, encoding, allocator
            // and post-return even if the group gives it a different name.
            var group: LinkName[>..] = [];
            if !group_methods(src,t,from,group) { return false; }
            let index = method_index(src,group,src[name.start..name.start+name.len]);
            if index < 0 || index >= t.lifts.len { return false; }
            let lift = t.lifts[index];
            t.lifts.push(lift);
        }
    }
    if sort == 3 { t.types.push(ResourceType { group: from, name: name }); }
    return sort == 1 || sort == 3;
}

fn link_canonical(src: const u8[:], r: Rdr&, t: LiftTable&) -> bool {
    let kind = r_u8(src,r);
    // Canonical lowerings and resource operations add a core function.
    // They cannot themselves implement a public Pen export.
    if kind != 0 { t.functions.push(LinkName { name: StrSpan {0,0}, index: -1 }); }
    if kind >= 2 && kind <= 4 {
        let index = link_index(src,r);
        if index >= t.types.len { return false; }
        let fi = t.functions.len-1;
        t.functions[fi].intrinsic = kind;
        t.functions[fi].resource = index;
        // The compiler session is the only resource Pen plugins create.
        if kind == 2 {
            if !t.types[index].local || (t.session >= 0 && t.session != index) { return false; }
            t.session = index;
        }
        return !r.bad;
    }
    if kind > 1 || r_u8(src,r) != 0 { return false; }
    var lift = PluginLift { func: link_index(src,r) };
    var encoded = false;
    for _ in link_count(src,r) {
        let op = r_u8(src,r);
        if op <= 2 {
            if encoded { return false; }
            encoded = true;
            lift.encoding = op;
            continue;
        }
        if op == 3 && lift.memory < 0 { lift.memory = link_index(src,r); }
        else if op == 4 && lift.realloc < 0 { lift.realloc = link_index(src,r); }
        else if op == 5 && lift.post < 0 { lift.post = link_index(src,r); }
        else { return false; }
    }
    if kind == 0 {
        let _ = link_index(src,r);
        t.lifts.push(lift);
    } else {
        if lift.func >= t.lifts.len { return false; }
        t.functions[t.functions.len-1].lower = t.lowerings.len;
        t.lowerings.push(lift);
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

fn read_lifts(src: const u8[:], iface: const u8[:], compiler_name: const u8[:],
              total: i64, t: LiftTable&) -> bool {
    var r = Rdr { pos: 8, end: src.len, bad: false };
    while r.pos < src.len {
        let id = r_u8(src,r);
        let size = link_count(src,r);
        if r.bad { return false; }
        let end = r.pos+size;
        if id == 4 { t.shims.push(ReactorModule { first: r.pos, end: end }); }
        if id == 0 || id == 1 || id == 3 || id == 4 { r.pos = end; continue; }
        r.end = end;
        if id == 7 {
            if !link_types(src,r,t) { return false; }
            r.end = src.len;
            continue;
        }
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
                let name = link_name(src,r);
                let sort = r_u8(src,r);
                if !link_type(src,r,sort) { return false; }
                if sort == 3 { t.types.push(ResourceType {}); }
                if sort == 5 { t.groups.push(LiftGroup { import_name: name }); }
                if sort == 1 { t.lifts.push(PluginLift {}); }
            } else if id == 11 {
                let name,index,instance = component_instance_export(src,r);
                if !instance || index >= t.groups.len as u64 { return false; }
                if name == compiler_name {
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
                    let found = method_index(src,args,src[name.start..name.start+name.len]);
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

fn core_field(src: const u8[:], t: const LiftTable&, group: CoreGroup, key: const u8[:], table: bool) -> i64 {
    for entry in t.fields[group.start..group.start+group.count] {
        let name = entry.name;
        let sort = if group.module_id >= 0 { 0x12 } else if table { 1 } else { 0 };
        if entry.sort == sort && src[name.start..name.start+name.len] == key { return entry.index; }
    }
    return -1;
}

// wit-component delays imports that need the reactor memory until that
// memory exists. A shim forwards its arguments through a fixed table slot.
// A second module initializes the table with the actual lowered functions.
fn forwarding_slot(shim: const WasmModule&, index: i64) -> i64 {
    if index < 0 || index >= shim.funcs.len { return -1; }
    let f = shim.funcs[index];
    let ty = shim.types[f.type_idx];
    var pc = f.code_start;
    if f.is_import || f.code_end-pc != 2*ty.param_len+7 { return -1; }
    for i in ty.param_len {
        if shim.code[pc] != 0x20 || shim.code[pc+1] as i64 != i { return -1; }
        pc += 2;
    }
    if shim.code[pc] != 0x41 || shim.code[pc+2] != 0x11 || shim.code[pc+4] != 0 ||
       shim.code[pc+5] != OP_SYN_RET || !vm_types_equal(shim,f.type_idx,shim.code[pc+3] as i64) { return -1; }
    return shim.code[pc+1] as i64;
}

fn same_core_signature(a: const WasmModule&, x: i64, b: const WasmModule&, y: i64) -> bool {
    if x < 0 || x >= a.types.len || y < 0 || y >= b.types.len { return false; }
    let p = a.types[x];
    let q = b.types[y];
    return a.type_pool[p.param_start..p.param_start+p.param_len] == b.type_pool[q.param_start..q.param_start+q.param_len] &&
           a.type_pool[p.res_start..p.res_start+p.res_len] == b.type_pool[q.res_start..q.res_start+q.res_len];
}

fn bind_table(src: const u8[:], modules: const ReactorModule[:], t: LiftTable&, instance: i64,
              owner: i64, reactor: const WasmModule&) -> bool {
    let group = t.core[instance];
    let target = modules[group.module_id];
    var fix = WasmModule {};
    if !decode_wasm_module(src[target.first..target.end],fix) { return false; }
    // A direct module argument does not necessarily supply a table.
    // Imports that still lack a lowering are checked in bind_lowerings.
    if fix.tables.len == 0 { return true; }
    if fix.tables.len != 1 ||
       fix.funcs.len != fix.num_import_funcs || fix.elem_segs.len != 1 { return false; }
    let segment = fix.elem_segs[0];
    if !segment.active || segment.table_idx != 0 || segment.offset != 0 { return false; }
    var table_owner: i64 = -1;
    var table_name: u8[>..] = [];
    var args: i64[>..] = [];
    for imp in fix.imports {
        let source = core_field(src,t,group,mod_str(fix,imp.mod_span),false);
        if source < 0 || imp.kind > 1 { return false; }
        let key = mod_str(fix,imp.name_span);
        // Standard32's fixup starts an imported function from the
        // reactor after wiring the table. Defer that exact function to
        // start_reactor, once per new instance, before any method runs.
        if imp.kind == 0 && fix.has_start && args.len == fix.start_func {
            if source != owner || t.initializer >= 0 { return false; }
            let init = mod_find_export(reactor,key,0);
            if !hook_signature(reactor,init,false,false) { return false; }
            t.initializer = init;
            args.push(-1);
            continue;
        }
        if imp.kind == 1 && t.core[source].module_id >= 0 {
            // The shim instance can supply its exported table directly,
            // without a separate alias and a synthetic core instance.
            table_owner = source;
            table_name.append(key);
            continue;
        }
        let idx = core_field(src,t,t.core[source],key,imp.kind == 1);
        if idx < 0 { return false; }
        if imp.kind == 1 {
            let ref_table = t.tables[idx];
            table_owner = ref_table.index;
            table_name.append(src[ref_table.name.start..ref_table.name.start+ref_table.name.len]);
        } else { args.push(idx); }
    }
    if table_owner < 0 || (fix.has_start && fix.start_func >= args.len) { return false; }
    let module_id = t.core[table_owner].module_id;
    if module_id < 0 { return false; }
    let origin = modules[module_id];
    var shim = WasmModule {};
    if !decode_wasm_module(src[origin.first..origin.end],shim) || shim.has_start || shim.tables.len != 1 ||
       shim.imports.len != 0 || shim.elem_segs.len != 0 || mod_find_export(shim,table_name,1) != 0 ||
       shim.tables[0].min < segment.vals_len { return false; }
    for i in t.functions.len {
        let alias = t.functions[i];
        if alias.index != table_owner { continue; }
        let index = linked_export(src,shim,alias,0);
        let slot = forwarding_slot(shim,index);
        if slot < 0 || slot >= segment.vals_len || alias.lower >= 0 { return false; }
        let ref_func = fix.elem_vals[segment.vals_start+slot];
        if ref_func == 0 || ref_func > args.len as u64 { return false; }
        let fi = (ref_func as i64)-1;
        if args[fi] < 0 || !same_core_signature(shim,shim.funcs[index].type_idx,fix,fix.funcs[fi].type_idx) { return false; }
        let lower = t.functions[args[fi]].lower;
        t.functions[i].lower = lower;
        t.functions[i].forward = args[fi];
    }
    return true;
}

fn resolve_tables(src: const u8[:], modules: const ReactorModule[:], t: LiftTable&,
                  owner: i64, reactor: const WasmModule&) -> bool {
    for group,i in t.core {
        if group.module_id < 0 { continue; }
        for arg in t.fields[group.start..group.start+group.count] {
            let from = t.core[arg.index];
            if from.has_table || from.module_id >= 0 {
                if !bind_table(src,modules,t,i,owner,reactor) { return false; }
                break;
            }
        }
    }
    return true;
}

fn bind_resource(src: const u8[:], t: const LiftTable&, binding: LinkName, m: WasmModule&, i: i64) -> bool {
    if binding.resource < 0 || binding.resource >= t.types.len { return false; }
    let ty = t.types[binding.resource];
    var ns = StrSpan {0,0};
    var name = StrSpan {0,0};
    if ty.local {
        if binding.resource != t.session || t.compiler_group < 0 { return false; }
        ns = mod_push_str(m,"[export]pen:plugin/compiler@0.4.0");
        if binding.intrinsic == 2 { name = mod_push_str(m,"[resource-new]session"); }
        if binding.intrinsic == 3 { name = mod_push_str(m,"[resource-drop]session"); }
        if binding.intrinsic == 4 { name = mod_push_str(m,"[resource-rep]session"); }
    } else {
        if ty.group < 0 || binding.intrinsic != 3 { return false; }
        let iface = t.groups[ty.group].import_name;
        if iface.len == 0 { return false; }
        ns = mod_push_str(m,src[iface.start..iface.start+iface.len]);
        name = mod_push_str(m,str("[resource-drop]",src[ty.name.start..ty.name.start+ty.name.len]));
    }
    m.imports[i].mod_span = ns;
    m.imports[i].name_span = name;
    return name.len > 0;
}

fn bind_destructor(src: const u8[:], t: const LiftTable&, owner: i64, m: WasmModule&, exports: WasmExport[>..]&) -> bool {
    if t.session < 0 { return true; }
    let idx = t.types[t.session].dtor;
    if idx < 0 { return true; }
    let dtor = t.functions[idx];
    let actual = if dtor.forward >= 0 { t.functions[dtor.forward] } else { dtor };
    if actual.index != owner { return false; }
    return bind_method(m,exports,"pen:plugin/compiler@0.4.0#[dtor]session",linked_export(src,m,actual,0),0);
}

// A core module can use private names on both sides of the import dot.
// Follow its instantiation arguments and the inline instance's function
// exports back to the component import that the canonical ABI lowered.
fn bind_lowerings(src: const u8[:], t: const LiftTable&, owner: i64, m: WasmModule&) -> bool {
    for i in m.imports.len {
        let imp = m.imports[i];
        let group = core_field(src,t,t.core[owner],mod_str(m,imp.mod_span),false);
        if group < 0 { return false; }
        if t.core[group].module_id >= 0 { return false; }
        let func = core_field(src,t,t.core[group],mod_str(m,imp.name_span),false);
        if func < 0 { return false; }
        let binding = t.functions[func];
        // Resource intrinsics have no canonical lower instruction.
        if binding.lower < 0 {
            if !bind_resource(src,t,binding,m,i) { return false; }
            continue;
        }
        let lower = t.lowerings[binding.lower];
        if lower.post >= 0 { return false; }
        if lower.memory >= 0 {
            if lower.memory >= t.memories.len { return false; }
            let mem = t.memories[lower.memory];
            if mem.index != owner || linked_export(src,m,mem,2) != 0 { return false; }
        }
        var allocator: i64 = -1;
        if lower.realloc >= 0 {
            if lower.realloc >= t.functions.len { return false; }
            let alloc = t.functions[lower.realloc];
            allocator = linked_export(src,m,alloc,0);
            if alloc.index != owner || !hook_allocator(m,allocator) { return false; }
        }
        let ns = t.lifts[lower.func].interface_name;
        let key = t.lifts[lower.func].member;
        if ns.len == 0 || key.len == 0 { return false; }
        let module_name = mod_push_str(m,src[ns.start..ns.start+ns.len]);
        let member = mod_push_str(m,src[key.start..key.start+key.len]);
        m.imports[i].mod_span = module_name;
        m.imports[i].name_span = member;
        m.imports[i].lowered = true;
        m.imports[i].canonical = CanonicalOptions {lower.encoding,allocator};
    }
    return true;
}

fn core_binding(t: const LiftTable&, field: LinkName) -> LinkName {
    if field.sort == 1 { return t.tables[field.index]; }
    if field.sort == 2 { return t.memories[field.index]; }
    if field.sort == 3 { return t.globals[field.index]; }
    if field.sort == 4 { return t.tags[field.index]; }
    return t.functions[field.index];
}

// Bind the public name before any wrapper renaming. A lower may use
// a different memory and allocator from the method that calls it.
fn graph_lower(src: const u8[:], t: const LiftTable&, ids: const i64[:], m: WasmModule&,
               binding: LinkName, name: StrSpan, field: StrSpan) -> bool {
    let i = m.imports.len;
    var arg = CoreArgument { name:name,source:-1,field:private_name(src,field),host:i };
    let empty = StrSpan {0,0};
    m.imports.push(WasmImport {mod_span:empty,name_span:empty,kind:0,type_idx:0});
    if binding.intrinsic != 0 {
        if !bind_resource(src,t,binding,m,i) { return false; }
    } else {
        if binding.lower < 0 { return false; }
        let lower = t.lowerings[binding.lower];
        if lower.func < 0 || lower.func >= t.lifts.len || lower.post >= 0 ||
           lower.memory >= t.memories.len || lower.realloc >= t.functions.len ||
           (lower.memory < 0 && lower.realloc >= 0) { return false; }
        let ns = t.lifts[lower.func].interface_name;
        let key = t.lifts[lower.func].member;
        if ns.len == 0 || key.len == 0 { return false; }
        let module_name = mod_push_str(m,src[ns.start..ns.start+ns.len]);
        let member = mod_push_str(m,src[key.start..key.start+key.len]);
        m.imports[i].mod_span = module_name;
        m.imports[i].name_span = member;
        m.imports[i].lowered = true;
        m.imports[i].canonical.encoding = lower.encoding;
        if lower.memory >= 0 {
            let mem = t.memories[lower.memory];
            if mem.index < 0 || ids[mem.index] < 0 { return false; }
            arg.source = ids[mem.index];
            arg.original = private_name(src,mem.name);
            if lower.realloc >= 0 {
                let from = t.functions[lower.realloc].index;
                if from < 0 || ids[from] < 0 { return false; }
                let alloc = graph_function(src,ids,t.functions[lower.realloc],mem,true,m);
                m.imports[i].canonical.realloc = alloc;
            }
        }
    }
    private_modules.arguments.push(arg);
    return true;
}

fn compile_instances(src: const u8[:], modules: const ReactorModule[:], t: const LiftTable&,
                     ids: i64[>..]&, m: WasmModule&) -> bool {
    // Instantiate in declaration order. Even an instance with no
    // public functions can initialize another module’s imported table.
    ids.resize(t.core.len,-1);
    let first = private_modules.providers.len;
    for group,i in t.core {
        if group.module_id < 0 { continue; }
        let start = private_modules.arguments.len;
        for arg in t.fields[group.start..group.start+group.count] {
            let name = private_name(src,arg.name);
            let source = t.core[arg.index];
            if source.module_id >= 0 {
                private_modules.arguments.push(CoreArgument {name:name,source:ids[arg.index]});
                continue;
            }
            for field in t.fields[source.start..source.start+source.count] {
                let binding = core_binding(t,field);
                if binding.index < 0 {
                    if !graph_lower(src,t,ids,m,binding,name,field.name) { return false; }
                    continue;
                }
                if ids[binding.index] < 0 { return false; }
                private_modules.arguments.push(CoreArgument {
                    name:name,source:ids[binding.index],field:private_name(src,field.name),
                    original:private_name(src,binding.name),sort:field.sort });
            }
        }
        let span = modules[group.module_id];
        ids[i] = private_modules.providers.len;
        if !compile_provider(src[span.first..span.end],start) { return false; }
    }
    m.provider_start = first;
    m.provider_count = private_modules.providers.len-first;
    return true;
}

// A lifted function, its realloc, and its memory can all be exported
// by different instances. Their indices are local to the component.
fn graph_function(src: const u8[:], ids: const i64[:], func: LinkName, mem: LinkName,
                  allocator: bool, m: const WasmModule&) -> i64 {
    let index = private_modules.calls.len-m.graph_start;
    private_modules.calls.push(CoreCall {
        provider:ids[func.index],name:private_name(src,func.name),
        memory:ids[mem.index],field:private_name(src,mem.name),allocator:allocator });
    return index;
}

fn decode_lifted(data: const u8[:], base: i64, end: i64, route: const ForwardMethod[:],
                 iface: const u8[:], local: const u8[:], compiler_name: const u8[:],
                 modules: const ReactorModule[:], m: WasmModule&) -> bool {
    let src = data[base..end];
    var t = LiftTable {};
    if !read_lifts(src,local,compiler_name,modules.len,t) { return false; }
    var inner: LinkName[>..] = [];
    if !group_methods(src,t,t.selected,inner) || inner.len == 0 { return false; }
    var methods: LinkName[>..] = [];
    if route.len == 0 {
        for method in inner {
            let label = StrSpan {base+method.name.start,method.name.len};
            methods.push(LinkName { name:label, index:method.index });
        }
    } else {
        for item in route {
            let key = item.inner;
            let index = method_index(src,inner,data[key.start..key.start+key.len]);
            if index < 0 { return false; }
            methods.push(LinkName { name:item.outer, index:index });
        }
    }

    // Keep an importing reactor and the objects it shares with its
    // providers in one store. Never emulate imports by copying objects.
    let first = t.lifts[methods[0].index];
    if first.func < 0 || first.func >= t.functions.len { return false; }
    let owner = t.functions[first.func].index;
    if owner < 0 || t.core[owner].module_id < 0 { return false; }
    let core = modules[t.core[owner].module_id];
    if !decode_wasm_module(src[core.first..core.end],m) { return false; }
    var graph = m.has_start;
    for imp in m.imports { if imp.kind != 0 { graph = true; } }
    var ids: i64[>..] = [];
    for method in methods {
        let lift = t.lifts[method.index];
        if lift.func < 0 || lift.func >= t.functions.len || lift.memory < 0 || lift.memory >= t.memories.len ||
           lift.realloc >= t.functions.len || lift.post >= t.functions.len { return false; }
        let mem = t.memories[lift.memory];
        if mem.index < 0 || t.core[mem.index].module_id < 0 { return false; }
        if mem.index != owner { graph = true; }
        let hooks: i64[3] = [lift.func,lift.realloc,lift.post];
        for hook in hooks {
            if hook < 0 { continue; }
            let index = t.functions[hook].index;
            if index < 0 || t.core[index].module_id < 0 { return false; }
            if index != owner { graph = true; }
        }
    }
    // A conventional wit-component shim only forwards host calls.
    // Keep that case on the faster single-reactor VM. If its imports
    // require another instance, link the original modules together.
    if !graph {
        graph = !resolve_tables(src,modules,t,owner,m) || !bind_lowerings(src,t,owner,m);
    }
    if graph {
        clear_module(m);
        m.graph_start = private_modules.calls.len;
        // wtime resolves the imports and runs each core start exactly once.
        m.has_mem = true;
        if !compile_instances(src,modules,t,ids,m) { return false; }
    }

    var exports: WasmExport[>..] = [];
    if !bind_method(m,exports,"memory",0,2) { return false; }
    for method in methods {
        let lift = t.lifts[method.index];
        let func = t.functions[lift.func];
        let mem = t.memories[lift.memory];
        if !graph && linked_export(src,m,mem,2) != 0 { return false; }
        let label = method.name;
        let method_name = data[label.start..label.start+label.len];
        var allocator: i64 = -1;
        if lift.realloc >= 0 {
            let alloc = t.functions[lift.realloc];
            if graph {
                allocator = graph_function(src,ids,alloc,mem,true,m);
            } else {
                allocator = linked_export(src,m,alloc,0);
                if !hook_allocator(m,allocator) { return false; }
            }
        } else if method_name != "[method]session.watched" && method_name != "[method]session.close" {
            return false;
        }
        let name = str(iface,"#",method_name);
        let target = if graph { graph_function(src,ids,func,mem,false,m) } else { linked_export(src,m,func,0) };
        if !bind_method(m,exports,name,target,0) { return false; }
        exports[exports.len-1].canonical = CanonicalOptions {lift.encoding,allocator};
        if lift.post >= 0 {
            let post = t.functions[lift.post];
            let after = if graph { graph_function(src,ids,post,mem,false,m) } else { linked_export(src,m,post,0) };
            if !bind_method(m,exports,str("cabi_post_",name),after,0) { return false; }
        }
    }
    if graph {
        if iface == "pen:plugin/compiler@0.4.0" && t.session >= 0 && t.types[t.session].dtor >= 0 {
            let dtor = t.functions[t.types[t.session].dtor];
            if dtor.index < 0 || ids[dtor.index] < 0 { return false; }
            let drop_id = graph_function(src,ids,dtor,t.memories[first.memory],false,m);
            if !bind_method(m,exports,"pen:plugin/compiler@0.4.0#[dtor]session",drop_id,0) { return false; }
        }
        m.graph_count = private_modules.calls.len-m.graph_start;
    } else {
        if iface == "pen:plugin/compiler@0.4.0" && !bind_destructor(src,t,owner,m,exports) { return false; }
        if t.initializer >= 0 && !bind_method(m,exports,"cm32p2_initialize",t.initializer,0) { return false; }
    }
    m.exports.clear();
    m.exports.append(exports);
    return true;
}
