// The selected codegen component can import host services. Its children
// can exchange typed functions, resources and data through canonical lifts
// and lowers. Give the complete graph to wtime so that those calls keep
// their original instance state, memory ownership and post-return hooks.
import std;
import plugin_abi;
import plugin_core;
import types.error;
import generator;
import binary;
import wasi.random;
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

struct GeneratorGraph {
    host: wcomp::ComponentLinker&,
    guest: GuestTypes = GuestTypes {},
    files: FileTypes = FileTypes {},
    date: i64 = 0,
    bytes: i64 = 0,
    seed: i64 = 0,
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

// Generator imports use explicit host bindings and the same checkout
// read grants as compiler sessions.
const GRAPH_NOW: u32 = 1;
const GRAPH_RESOLUTION: u32 = 2;
const GRAPH_WALL: u32 = 3;
const GRAPH_WALL_RESOLUTION: u32 = 4;
const GRAPH_LOG: u32 = 5;

const GRAPH_GUEST: u32 = 6;
const GRAPH_READ: u32 = 7;
const GRAPH_DIRECTORY: u32 = 8;
const GRAPH_CANONICAL: u32 = 9;
const GRAPH_EXISTS: u32 = 10;
const GRAPH_IS_FILE: u32 = 11;

struct FileTypes {
    names: i64 = 0,
    data: i64 = 0,
    directory: i64 = 0,
    path: i64 = 0,
}

fn sorted_plugin_names(lines: const u8[:], names: StrSpan[>..]&) {
    var start: i64 = 0;
    for i in lines.len+1 {
        if i < lines.len && lines[i] != '\n' { continue; }
        if i > start { names.push(StrSpan { start,i-start }); }
        start = i+1;
    }
    sort(names) { x,y => compare(lines[x.start..x.start+x.len],lines[y.start..y.start+y.len]) < 0 };
}

struct GuestTypes {
    info: i64 = 0,
    optional: i64 = 0,
    trapped: i64 = 0,
    failure: i64 = 0,
    words: i64 = 0,
    result: i64 = 0,
}

fn graph_type(l: wcomp::ComponentLinker&, tag: u8, fields: const i64[:], names: const u8[:][:]) -> i64 {
    let first = l.fields.len;
    for ty,i in fields {
        let name = wcomp::save_name(l,if names.len > 0 { names[i] } else { "" });
        l.fields.push(wcomp::TypeField {name:name,ty:ty});
    }
    return wcomp::intern_type(l,wcomp::RuntimeType {tag:tag,first:first,end:l.fields.len,..});
}

// WIT guest types are local to the linker. The variant and record field
// names participate in signature checking before any guest executes.
fn graph_guest_type(l: wcomp::ComponentLinker&, bytes: i64, t: GuestTypes&) -> bool {
    let group = wcomp::linker_instance(l,0,"pen:plugin/guest@0.4.0");
    let s = wcomp::STRING;
    let u = wcomp::U32;
    let none: const u8[:][0] = [];
    t.info = graph_type(l,0x72,[s,s,u,u,u],["kind","message","unit","start","end"]);
    t.optional = graph_type(l,0x6b,[t.info],none);
    t.trapped = graph_type(l,0x6f,[s,t.optional],none);
    t.failure = graph_type(l,0x71,[s,t.trapped,0],["invalid","trapped","timeout"]);
    t.words = graph_type(l,0x70,[u],none);
    t.result = graph_type(l,0x6a,[t.words,t.failure],none);
    wcomp::bind_member(l,group,"trap-info",3,t.info);
    wcomp::bind_member(l,group,"call-error",3,t.failure);
    let status = wcomp::linker_func(l,group,"run-u32-packet",[bytes,s,t.words],t.result,GRAPH_GUEST);
    return status.kind == wcomp::ComponentErrorKind.None;
}

fn guest_value(word: u32) -> wcomp::ComponentVal {
    return wcomp::ComponentVal {ty:wcomp::U32,bits:word as u64,..};
}

fn guest_failure(inst: wcomp::ComponentInstance&, t: const GuestTypes&, value: const GeneratorResult&) -> wcomp::ComponentVal {
    var payload = wcomp::ComponentVal {};
    if value.error_kind == 0 { payload = generator_input(inst,value.data); }
    if value.error_kind == 1 {
        var info = wcomp::ComponentVal {ty:t.optional,..};
        if value.kind.len != 0 {
            let record = wcomp::ComponentVal {ty:t.info,length:5,first:inst.children.len,..};
            let kind = generator_input(inst,value.kind);
            let message = generator_input(inst,value.message);
            inst.children.append([kind,message,guest_value(value.unit),guest_value(value.start),guest_value(value.end)]);
            info = wcomp::variant_value(inst,t.optional,1,record);
        }
        let text = generator_input(inst,value.data);
        payload = wcomp::ComponentVal {ty:t.trapped,length:2,first:inst.children.len,..};
        inst.children.append([text,info]);
    }
    // The timeout case has no payload in pen-plugin.wit.
    let failure = if value.error_kind == 2 { wcomp::ComponentVal {ty:t.failure,bits:2,..} }
                  else { wcomp::variant_value(inst,t.failure,value.error_kind as u64,payload) };
    return wcomp::variant_value(inst,t.result,1,failure);
}

fn graph_guest(inst: wcomp::ComponentInstance&, t: const GuestTypes&, deadline: i64,
               args: const wcomp::ComponentVal[:]) -> wcomp::ComponentVal {
    var input: u8[>..] = [];
    var value = GeneratorResult {};
    if args[2].length > GENERATOR_WORD_LIMIT {
        value.data.append("Stage-0 input exceeds packet limit");
        return guest_failure(inst,t,value);
    }
    // Preserve all 32 bits. The guest only sees a copy and its returned
    // words are lifted into this invocation's component arena.
    for i in args[2].length {
        binary::write_u32le(input,inst.children[args[2].first+i].bits as! u32);
    }
    generator_call(wcomp::byte_contents(inst,args[0]),wcomp::byte_contents(inst,args[1]),input,deadline,value);
    if value.error_kind >= 0 { return guest_failure(inst,t,value); }
    let words = wcomp::ComponentVal {ty:t.words,length:value.data.len/4,first:inst.children.len,..};
    for i in words.length { inst.children.push(guest_value(binary::u32le(value.data,4*i))); }
    return wcomp::variant_value(inst,t.result,0,words);
}

fn graph_files(l: wcomp::ComponentLinker&, bytes: i64, t: FileTypes&) -> bool {
    let group = wcomp::linker_instance(l,0,"pen:plugin/files@0.4.0");
    let s = wcomp::STRING;
    let none: const u8[:][0] = [];
    t.names = graph_type(l,0x70,[s],none);
    t.data = graph_type(l,0x6a,[bytes,s],none);
    t.directory = graph_type(l,0x6a,[t.names,s],none);
    t.path = graph_type(l,0x6a,[s,s],none);
    return wcomp::linker_func(l,group,"read",[s],t.data,GRAPH_READ).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"read-directory",[s],t.directory,GRAPH_DIRECTORY).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"canonical",[s],t.path,GRAPH_CANONICAL).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"exists",[s],wcomp::BOOL,GRAPH_EXISTS).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"is-file",[s],wcomp::BOOL,GRAPH_IS_FILE).kind == wcomp::ComponentErrorKind.None;
}

fn graph_file_call<Resolve>(graph: const GeneratorGraph&, inst: wcomp::ComponentInstance&, id: u32,
                            arg: wcomp::ComponentVal) -> wcomp::ComponentVal {
    var path: u8[>..] = [];
    let allowed = Resolve(wcomp::byte_contents(inst,arg),path);
    if id == GRAPH_EXISTS || id == GRAPH_IS_FILE {
        let ok = allowed && (id == GRAPH_EXISTS || file_exists(path));
        return wcomp::ComponentVal {ty:wcomp::BOOL,bits:if ok { 1 } else { 0 },..};
    }
    let t = graph.files;
    var data: u8[>..] = [];
    if allowed && id == GRAPH_READ && read_file(path,data) {
        let start = inst.bytes.len;
        inst.bytes.append(data);
        let value = wcomp::ComponentVal {ty:graph.bytes,bits:start as u64,length:data.len,..};
        return wcomp::variant_value(inst,t.data,0,value);
    }
    if allowed && id == GRAPH_CANONICAL {
        let value = generator_input(inst,path);
        return wcomp::variant_value(inst,t.path,0,value);
    }
    if allowed && id == GRAPH_DIRECTORY && list_dir(path,data) {
        var names: StrSpan[>..] = [];
        sorted_plugin_names(data,names);
        let list = wcomp::ComponentVal {ty:t.names,first:inst.children.len,length:names.len,..};
        for span in names {
            let item = generator_input(inst,data[span.start..span.start+span.len]);
            inst.children.push(item);
        }
        return wcomp::variant_value(inst,t.directory,0,list);
    }
    let ty = if id == GRAPH_READ { t.data } else if id == GRAPH_DIRECTORY { t.directory } else { t.path };
    let error = generator_input(inst,"path unavailable under plugin read grants");
    return wcomp::variant_value(inst,ty,1,error);
}

fn generator_services(graph: GeneratorGraph&, src: const u8[:], route: const ForwardRoute&) -> bool {
    let l = &graph.host;
    let unit: i64[0] = [];
    let clock = wcomp::linker_instance(l,0,"wasi:clocks/monotonic-clock@0.2.0");
    wcomp::bind_member(l,clock,"instant",3,wcomp::U64);
    wcomp::bind_member(l,clock,"duration",3,wcomp::U64);
    let wall = wcomp::linker_instance(l,0,"wasi:clocks/wall-clock@0.2.0");
    graph.date = graph_type(l,0x72,[wcomp::U64,wcomp::U32],["seconds","nanoseconds"]);
    wcomp::bind_member(l,wall,"datetime",3,graph.date);
    let log_group = wcomp::linker_instance(l,0,"pen:plugin/log@0.4.0");
    let level = graph_type(l,0x6d,[0,0],["info","error"]);
    wcomp::bind_member(l,log_group,"level",3,level);
    let none: const u8[:][0] = [];
    graph.bytes = graph_type(l,0x70,[wcomp::U8],none);
    if !graph_files(l,graph.bytes,graph.files) || !graph_guest_type(l,graph.bytes,graph.guest) { return false; }
    if wcomp::linker_func(l,clock,"now",unit,wcomp::U64,GRAPH_NOW).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,clock,"resolution",unit,wcomp::U64,GRAPH_RESOLUTION).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,wall,"now",unit,graph.date,GRAPH_WALL).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,wall,"resolution",unit,graph.date,GRAPH_WALL_RESOLUTION).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,log_group,"write",[level,wcomp::STRING],0,GRAPH_LOG).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_random(l,graph.bytes,graph.seed).kind != wcomp::ComponentErrorKind.None { return false; }
    if graph.component.start == 0 { return true; }

    // A wrapper may rename or project host interfaces. Hide the original
    // names so that a child can only link its explicit arguments.
    let original = wcomp::new_bag(l);
    for &member in l.members {
        if member.group == 0 { member.group = original; }
    }
    for arg in route.args {
        let span = arg.host;
        let name = src[span.start..span.start+span.len];
        let index = wcomp::binding_index(l,original,name,5);
        if index < 0 { return false; }
        var group = l.members[index].index;
        if arg.method_count > 0 {
            let from = group;
            group = wcomp::new_bag(l);
            for f in route.groups[arg.method_start..arg.method_start+arg.method_count] {
                let key = src[f.inner.start..f.inner.start+f.inner.len];
                let member = wcomp::binding_index(l,from,key,1,false);
                if member < 0 { return false; }
                wcomp::bind_member(l,group,src[f.outer.start..f.outer.start+f.outer.len],1,l.members[member].index);
            }
        }
        wcomp::bind_member(l,0,src[arg.first..arg.end],5,group);
    }
    return true;
}

fn generator_host<Resolve>(graph: const GeneratorGraph&, store: wrt::Store&, inst: wcomp::ComponentInstance&,
                  deadline: i64, event: wcomp::ComponentHostCall, args: const wcomp::ComponentVal[:],
                  out: wcomp::ComponentVal&) -> wcomp::ComponentError {
    let id = event.id;
    if id == GRAPH_NOW || id == GRAPH_RESOLUTION {
        out.ty = wcomp::U64;
        out.bits = if id == GRAPH_NOW { clock_ns() as u64 } else { 1 };
    } else if id == GRAPH_WALL || id == GRAPH_WALL_RESOLUTION {
        let ns: u64 = if id == GRAPH_WALL { time_ns() as u64 } else { 1 };
        out.ty = graph.date;
        out.first = inst.children.len;
        out.length = 2;
        inst.children.push(wcomp::ComponentVal {ty:wcomp::U64,bits:ns/1000000000,..});
        inst.children.push(wcomp::ComponentVal {ty:wcomp::U32,bits:ns%1000000000,..});
    } else if id >= GRAPH_READ && id <= GRAPH_IS_FILE {
        out = graph_file_call<Resolve>(graph,inst,id,args[0]);
    } else if id == GRAPH_GUEST {
        out = graph_guest(inst,graph.guest,deadline,args);
    } else if id == GRAPH_LOG {
        write_stderr(wcomp::byte_contents(inst,args[1]));
        write_stderr("\n");
    } else if id >= wwasi::P2_RANDOM_BYTES && id <= wwasi::P2_INSECURE_SEED {
        return wwasi::p2_random(store,inst,graph.bytes,graph.seed,id,args,out);
    } else { return wcomp::link_error("unsupported generator import"); }
    return wcomp::ComponentError {};
}

fn graph_generate<Resolve>(src: const u8[:], selected: const GeneratorGraph&, schema: const u8[:], extensions: const u8[:],
                   settings: const u8[:], timeout: i64, pool: u8[>..]&, files: Generated[>..]&) -> bool {
    let part = selected.component;
    let iface = if selected.iface.len == 0 { "pen:plugin/codegen@0.4.0" }
                else { src[selected.iface.start..selected.iface.start+selected.iface.len] };
    let method = if selected.method.len == 0 { "generate" }
                 else { src[selected.method.start..selected.method.start+selected.method.len] };
    var modules = wdec::Module {};
    var engine = wrt::Engine {pool:modules,..};
    let init = wrt::engine_init(engine,plugin_config(wtype::config_all_phase3()));
    if !wtype::err_is_ok(init) { return plugin_error(init.msg); }
    var store = wrt::Store {};
    wrt::store_init(store,engine);
    let deadline = clock_ns()+timeout*1000000000;
    wrt::set_execution_limits(store,wrt::ExecutionLimits {timeout_ns:timeout*1000000000});
    var bindings = wcomp::ComponentLinker {};
    var resources = wcomp::ResourceTable {};
    var inst = wcomp::ComponentInstance {bindings:bindings,resources:resources,..};
    let loaded = wcomp::instantiate_component(engine,store,selected.host,src[part.start..part.start+part.len],inst) { event, params, out =>
        generator_host<Resolve>(selected,store,inst,deadline,event,params,out)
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
        generator_host<Resolve>(selected,store,inst,deadline,event,params,out)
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
