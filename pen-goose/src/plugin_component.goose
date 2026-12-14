// The selected codegen component needs no imports from Pen. Its children
// can exchange typed functions, resources and data through canonical lifts
// and lowers. Give the complete graph to wtime so that those calls keep
// their original instance state, memory ownership and post-return hooks.
import std;
import os;
import protocol;
import text_util;
import types.features;
import decode.module;
import runtime.store;
import runtime.budget;
import component.instance;
import component.resource;
import component.error;
import component.linker;
import component.canonical;
import component.indirect;

struct ClosedGenerator {
    component: StrSpan = StrSpan {0,0},
    iface: StrSpan = StrSpan {0,0},
    method: StrSpan = StrSpan {0,0},
}

const MAX_PLUGIN_FILES: i64 = 4096;

fn plugin_error(msg: const u8[:]) -> bool {
    write_stderr("plugin: "); write_stderr(msg); write_stderr("\n");
    return false;
}

struct Generated {
    path: StrSpan,
    data: StrSpan,
    remove: bool,
}

// Both reactor and component paths copy and validate the entire change set
// before writing any file. The result arena belongs to this invocation.
fn add_generated(pool: u8[>..]&, files: Generated[>..]&, name: const u8[:], contents: const u8[:], remove: bool) -> bool {
    if !safe_relative(name) { return plugin_error("invalid generated file path"); }
    for f in files {
        if pool[f.path.start..f.path.start+f.path.len] == name { return plugin_error("duplicate generated file"); }
    }
    if pool.len + name.len + contents.len > 67108864 { return plugin_error("invalid generated contents"); }
    let path = StrSpan {pool.len,name.len};
    pool.append(name);
    let data = StrSpan {pool.len,contents.len};
    pool.append(contents);
    files.push(Generated {path:path,data:data,remove:remove});
    return true;
}

fn output_field(link: const wcomp::ComponentLinker&, ty: i64, tag: u8, count: i64, index: i64, name: const u8[:]) -> i64 {
    if ty < 128 || ty-128 >= link.types.len { return -1; }
    let record = link.types[ty-128];
    if record.tag != tag || record.end-record.first != count { return -1; }
    let f = link.fields[record.first+index];
    if link.names[f.name.start..f.name.end] != name { return -1; }
    return f.ty;
}

// Check result<generation,string>, including the field names, before
// indexing any lifted list or record. Numeric type IDs are instance-local.
fn generation_type(link: const wcomp::ComponentLinker&, result: i64) -> bool {
    if output_field(link,result,0x6a,2,1,"") != wcomp::STRING { return false; }
    let generation = output_field(link,result,0x6a,2,0,"");
    let files = output_field(link,generation,0x72,2,0,"files");
    let remove = output_field(link,generation,0x72,2,1,"remove");
    let file = output_field(link,files,0x70,1,0,"");
    return output_field(link,remove,0x70,1,0,"") == wcomp::STRING &&
           output_field(link,file,0x72,2,0,"path") == wcomp::STRING &&
           output_field(link,file,0x72,2,1,"contents") == wcomp::STRING;
}

fn generator_input(inst: wcomp::ComponentInstance&, value: const u8[:]) -> wcomp::ComponentVal {
    let start = inst.bytes.len;
    inst.bytes.append(value);
    return wcomp::ComponentVal {ty:wcomp::STRING,bits:start as u64,length:value.len,..};
}

fn closed_generate(src: const u8[:], selected: ClosedGenerator, schema: const u8[:], extensions: const u8[:],
                   settings: const u8[:], timeout: i64, pool: u8[>..]&, files: Generated[>..]&) -> bool {
    let part = selected.component;
    let iface = if selected.iface.len == 0 { "pen:plugin/codegen@0.4.0" }
                else { src[selected.iface.start..selected.iface.start+selected.iface.len] };
    let method = if selected.method.len == 0 { "generate" }
                 else { src[selected.method.start..selected.method.start+selected.method.len] };
    var modules = wdec::Module {};
    var engine = wrt::Engine {pool:modules,..};
    let _ = wrt::engine_init(engine,wtype::config_all_phase3());
    var store = wrt::Store {};
    wrt::store_init(store,engine);
    let deadline = clock_ns()+timeout*1000000000;
    wrt::set_execution_limits(store,wrt::ExecutionLimits {timeout_ns:timeout*1000000000});
    var bindings = wcomp::ComponentLinker {};
    var resources = wcomp::ResourceTable {};
    var inst = wcomp::ComponentInstance {bindings:bindings,resources:resources,..};
    var host = wcomp::ComponentLinker {};
    let loaded = wcomp::instantiate_component(engine,store,host,src[part.start..part.start+part.len],inst) { event, params, out =>
        wcomp::link_error("unexpected generator import")
    };
    if loaded.kind != wcomp::ComponentErrorKind.None { return plugin_error(loaded.message); }
    let id,err = wcomp::get_func(inst,method,iface);
    if err.kind != wcomp::ComponentErrorKind.None { return plugin_error(err.message); }
    let signature = inst.bindings.funcs[id].signature;
    let ty = inst.bindings.types[signature-128];
    if ty.tag != 0x40 || ty.end-ty.first != 3 || !generation_type(inst.bindings,ty.result) {
        return plugin_error("invalid codegen signature");
    }
    for i in ty.first..ty.end {
        if inst.bindings.fields[i].ty != wcomp::STRING { return plugin_error("invalid codegen parameter"); }
    }
    let args = [generator_input(inst,schema),generator_input(inst,extensions),generator_input(inst,settings)];
    let remaining = deadline-clock_ns();
    if remaining <= 0 { return plugin_error("deadline exceeded"); }
    wrt::set_execution_limits(store,wrt::ExecutionLimits {timeout_ns:remaining});
    var result = wcomp::ComponentVal {};
    let called = wcomp::call_interface(engine,store,inst,iface,method,args,result) { event, params, out =>
        wcomp::link_error("unexpected generator import")
    };
    if called.kind != wcomp::ComponentErrorKind.None { return plugin_error(called.message); }
    if clock_ns() >= deadline { return plugin_error("deadline exceeded"); }
    let value = inst.children[result.first];
    if result.bits != 0 { return plugin_error(wcomp::byte_contents(inst,value)); }
    for k in 2 {
        let list = inst.children[value.first+k];
        if list.length > MAX_PLUGIN_FILES { return plugin_error("too many generated files"); }
        for i in list.length {
            let item = inst.children[list.first+i];
            if k == 0 {
                let name = wcomp::byte_contents(inst,inst.children[item.first]);
                let data = wcomp::byte_contents(inst,inst.children[item.first+1]);
                if !add_generated(pool,files,name,data,false) { return false; }
            } else if !add_generated(pool,files,wcomp::byte_contents(inst,item),"",true) { return false; }
        }
    }
    return true;
}
