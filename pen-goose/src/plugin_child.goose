// Component Model bindings for pen:plugin/process. The resource rep is
// the launcher's child ID. Only a WIT handle crosses into plugin memory.
import std;
import os;
import assets;
import launcher;
import plugin_process;
import component.instance;
import component.resource;
import component.error;
import component.linker;
import component.indirect;

fn generator_input(inst: wcomp::ComponentInstance&, value: const u8[:]) -> wcomp::ComponentVal {
    let start = inst.bytes.len;
    inst.bytes.append(value);
    return wcomp::ComponentVal {ty:wcomp::STRING,bits:start as u64,length:value.len,..};
}

fn graph_type(l: wcomp::ComponentLinker&, tag: u8, fields: const i64[:], names: const u8[:][:]) -> i64 {
    let first = l.fields.len;
    for ty,i in fields {
        let name = wcomp::save_name(l,if names.len > 0 { names[i] } else { "" });
        l.fields.push(wcomp::TypeField {name:name,ty:ty});
    }
    return wcomp::intern_type(l,wcomp::RuntimeType {tag:tag,first:first,end:l.fields.len,..});
}

const GRAPH_SPAWN: u32 = 1012;
const GRAPH_CACHE: u32 = 1013;
const GRAPH_WRITE: u32 = 1014;
const GRAPH_CLOSE: u32 = 1015;
const GRAPH_RECEIVE: u32 = 1016;
const GRAPH_TAIL: u32 = 1017;
const GRAPH_WAIT: u32 = 1018;
const GRAPH_KILL: u32 = 1019;
const GRAPH_DROP: u32 = 1020;

struct ChildTypes {
    child: u32 = 0,
    own: i64 = 0,
    spawn: i64 = 0,
    bytes: i64 = 0,
    write: i64 = 0,
    read_error: i64 = 0,
    read: i64 = 0,
    wait: i64 = 0,
}

fn graph_process(l: wcomp::ComponentLinker&, bytes: i64, t: ChildTypes&) -> bool {
    let group = wcomp::linker_instance(l,0,"pen:plugin/process@0.4.0");
    let s = wcomp::STRING;
    let u = wcomp::U32;
    let none: const u8[:][0] = [];
    let unit: i64[0] = [];
    t.child = wcomp::fresh_resource_type_id();
    let drop = wcomp::ResourceDestructor {kind:wcomp::DestructorKind.Host,id:GRAPH_DROP,..};
    if wcomp::linker_resource(l,group,"child",t.child,drop).kind != wcomp::ComponentErrorKind.None { return false; }
    t.own = wcomp::handle_type(l,t.child,true);
    let borrow = wcomp::handle_type(l,t.child,false);
    let timeout = graph_type(l,0x6b,[u],none);
    let strings = graph_type(l,0x70,[s],none);
    let pair = graph_type(l,0x6f,[s,s],none);
    let vars = graph_type(l,0x70,[pair],none);
    t.spawn = graph_type(l,0x6a,[t.own,s],none);
    t.bytes = bytes;
    t.write = graph_type(l,0x6a,[0,s],none);
    t.read_error = graph_type(l,0x71,[0,0,s],["closed","timeout","other"]);
    t.read = graph_type(l,0x6a,[bytes,t.read_error],none);
    t.wait = graph_type(l,0x6b,[wcomp::S32],none);
    wcomp::bind_member(l,group,"read-error",3,t.read_error);
    return wcomp::linker_func(l,group,"spawn",[s,strings,vars],t.spawn,GRAPH_SPAWN).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"cache-directory",unit,s,GRAPH_CACHE).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.write",[borrow,bytes],t.write,GRAPH_WRITE).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.close-input",[borrow],0,GRAPH_CLOSE).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.read",[borrow,u,timeout],t.read,GRAPH_RECEIVE).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.error-tail",[borrow],s,GRAPH_TAIL).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.wait",[borrow,timeout],t.wait,GRAPH_WAIT).kind == wcomp::ComponentErrorKind.None &&
           wcomp::linker_func(l,group,"[method]child.kill",[borrow],0,GRAPH_KILL).kind == wcomp::ComponentErrorKind.None;
}

fn graph_spawn(t: const ChildTypes&, inst: wcomp::ComponentInstance&, a: const wcomp::ComponentVal[:],
               out: wcomp::ComponentVal&) -> wcomp::ComponentError {
    if a[1].length+a[2].length > 4096 { return wcomp::link_error("too many process arguments"); }
    var vars: u8[>..] = [];
    var args: u8[>..] = [];
    for i in a[2].length {
        let start = inst.children[a[2].first+i].first;
        let key = wcomp::byte_contents(inst,inst.children[start]);
        let value = wcomp::byte_contents(inst,inst.children[start+1]);
        if key.len == 0 || contains(key,0) || contains(key,'=') || contains(value,0) {
            return wcomp::link_error("invalid plugin environment");
        }
        vars.append(key); vars.push('='); vars.append(value); vars.push(0);
    }
    for i in a[1].length {
        let arg = wcomp::byte_contents(inst,inst.children[a[1].first+i]);
        if contains(arg,0) || vars.len+args.len+arg.len > 1048576 { return wcomp::link_error("invalid process argument"); }
        args.append(arg); args.push(0);
    }
    var err: u8[>..] = [];
    if !spawn_program(wcomp::byte_contents(inst,a[0]),vars,a[2].length,args,a[1].length,err) {
        return wcomp::link_error("process transport failed");
    }
    if err.len > 0 {
        let reason = generator_input(inst,err);
        out = wcomp::variant_value(inst,t.spawn,1,reason);
    } else {
        let handle,e = wcomp::new_own(inst.resources,t.child,compiler.children.len as u32);
        if e.kind != wcomp::ComponentErrorKind.None { return e; }
        let value = wcomp::ComponentVal {ty:t.own,bits:handle as u64,..};
        out = wcomp::variant_value(inst,t.spawn,0,value);
    }
    return wcomp::ComponentError {};
}

fn graph_child(t: const ChildTypes&, inst: wcomp::ComponentInstance&, deadline: i64, event: wcomp::ComponentHostCall,
               a: const wcomp::ComponentVal[:], out: wcomp::ComponentVal&) -> wcomp::ComponentError {
    let op = event.id;
    if op == GRAPH_CACHE {
        if !ensure_directory(compiler.cache) { return wcomp::link_error("cannot create plugin cache"); }
        out = generator_input(inst,compiler.cache);
        return wcomp::ComponentError {};
    }
    if op == GRAPH_SPAWN { return graph_spawn(t,inst,a,out); }
    var id = event.destructor.rep as i64;
    if op != GRAPH_DROP {
        let rep,e = wcomp::rep(inst.resources,t.child,a[0].bits as u32);
        if e.kind != wcomp::ComponentErrorKind.None { return e; }
        id = rep as i64;
    }
    if id <= 0 || id > compiler.children.len || !compiler.children[id-1].alive {
        return wcomp::resource_error("invalid child handle");
    }
    let remaining = max((deadline-clock_ns()+999999)/1000000,1);
    if op == GRAPH_DROP || op == GRAPH_CLOSE || op == GRAPH_KILL {
        child_signal(id,remaining,if op == GRAPH_DROP { "drop" } else if op == GRAPH_CLOSE { "close" } else { "kill" });
    } else if op == GRAPH_TAIL {
        var text: u8[>..] = [];
        if !child_tail(id,remaining,text) { return wcomp::link_error("child stderr unavailable"); }
        out = generator_input(inst,text);
    } else if op == GRAPH_WRITE {
        let status = child_send(id,remaining,wcomp::byte_contents(inst,a[1]));
        if status < 0 { return wcomp::link_error("child write failed"); }
        out.ty = t.write;
        if status != 0 {
            let reason = generator_input(inst,child_write_error(status));
            out = wcomp::variant_value(inst,t.write,1,reason);
        }
    } else {
        let timeout = a[a.len-1];
        let ms = if timeout.bits == 0 { remaining } else { min(remaining,inst.children[timeout.first].bits as i64) };
        if op == GRAPH_WAIT {
            child_request("wait",id,ms);
            let code = child_reply();
            if code < 0 { return wcomp::link_error("child wait failed"); }
            out.ty = t.wait;
            if code <= 255 {
                out = wcomp::variant_value(inst,t.wait,1,wcomp::ComponentVal {ty:wcomp::S32,bits:code as u64,..});
            }
        } else {
            var bytes: u8[>..] = [];
            let n = max(1,min(a[1].bits as i64,1048576));
            let size = child_receive(id,ms,n,bytes);
            if size < 0 { return wcomp::link_error("child read failed"); }
            if size == CHILD_TIMEOUT && ms >= remaining { return wcomp::link_error("compiler call exceeded deadline"); }
            if size == 0 || size == CHILD_TIMEOUT {
                let reason = wcomp::ComponentVal {ty:t.read_error,bits:if size == 0 { 0 } else { 1 },..};
                out = wcomp::variant_value(inst,t.read,1,reason);
            } else {
                let start = inst.bytes.len;
                inst.bytes.append(bytes);
                let value = wcomp::ComponentVal {ty:t.bytes,bits:start as u64,length:size,..};
                out = wcomp::variant_value(inst,t.read,0,value);
            }
        }
    }
    return wcomp::ComponentError {};
}
