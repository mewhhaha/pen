// Bind the pinned wtime Preview 2 types. Pen supplies the implementations
// so no terminal, environment, filesystem descriptor or network is inherited.
// Only pen:plugin/files and pen:plugin/process consult the checkout grants.
import std;
import os;
import plugin_child;
import plugin_wasi;
import wasi.context;
import wasi.preview2;
import wasi.fs_types;
import wasi.net_types;
import component.linker;
import component.resource;
import component.indirect;
import component.error;

const GRAPH_CWD: u32 = 1001;
const GRAPH_IO_DROP: u32 = 1002;

fn graph_wasi_services(l: wcomp::ComponentLinker&, io: wwasi::Preview2&, bytes: i64) -> bool {
    let unit: i64[0] = [];
    let errors = wcomp::linker_instance(l,0,"wasi:io/error@0.2.0");
    let streams = wcomp::linker_instance(l,0,"wasi:io/streams@0.2.0");
    io.error_id = wcomp::fresh_resource_type_id();
    io.own_error = wcomp::handle_type(l,io.error_id,true);
    let error = wcomp::handle_type(l,io.error_id,false);
    for group in [errors,streams] {
        if wcomp::linker_resource(l,group,"error",io.error_id).kind != wcomp::ComponentErrorKind.None { return false; }
    }
    if wcomp::linker_func(l,errors,"[method]error.to-debug-string",[error],wcomp::STRING,
                          wwasi::P2_ERROR_DEBUG).kind != wcomp::ComponentErrorKind.None { return false; }
    io.stream_error = graph_type(l,0x71,[io.own_error,0],["last-operation-failed","closed"]);
    wcomp::bind_member(l,streams,"stream-error",3,io.stream_error);
    io.bytes_ty = bytes;
    io.unit_result = wwasi::result_type(l,0,0);
    io.write_result = wwasi::result_type(l,0,io.stream_error);
    io.output = wcomp::fresh_resource_type_id();
    io.own_output = wcomp::handle_type(l,io.output,true);
    let output = wcomp::handle_type(l,io.output,false);
    let stdout = wcomp::linker_instance(l,0,"wasi:cli/stdout@0.2.0");
    let stderr = wcomp::linker_instance(l,0,"wasi:cli/stderr@0.2.0");
    for group in [stdout,stderr,streams] {
        if wcomp::linker_resource(l,group,"output-stream",io.output).kind != wcomp::ComponentErrorKind.None { return false; }
    }
    if wcomp::linker_func(l,stdout,"get-stdout",unit,io.own_output,wwasi::P2_STDOUT).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,stderr,"get-stderr",unit,io.own_output,wwasi::P2_STDERR).kind != wcomp::ComponentErrorKind.None ||
       wcomp::linker_func(l,streams,"[method]output-stream.blocking-write-and-flush",[output,bytes],
                          io.write_result,wwasi::P2_WRITE_FLUSH).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_poll(l,io,streams).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_stdio(l,io,streams,bytes,io.stream_error).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_filesystem(l,io).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_sockets(l,io).kind != wcomp::ComponentErrorKind.None ||
       wwasi::add_exit(l,io).kind != wcomp::ComponentErrorKind.None { return false; }
    let env = wcomp::linker_instance(l,0,"wasi:cli/environment@0.2.0");
    io.cli.cwd = wwasi::unary_type(l,0x6b,wcomp::STRING);
    for &binding in l.resources {
        if binding.id == io.input || binding.id == io.output || binding.id == io.pollable || binding.id == io.net.network {
            binding.destructor = wcomp::ResourceDestructor {kind:wcomp::DestructorKind.Host,id:GRAPH_IO_DROP,..};
        }
    }
    return wcomp::linker_func(l,env,"initial-cwd",unit,io.cli.cwd,GRAPH_CWD).kind == wcomp::ComponentErrorKind.None;
}

fn graph_io_own(inst: wcomp::ComponentInstance&, out: wcomp::ComponentVal&, id: u32, own: i64,
                kind: i64, wake: i64 = 0, parent: i64 = -1) -> wcomp::ComponentError {
    let slot = wasi_allocate(kind,wake,parent);
    if slot < 0 { return wcomp::resource_error("too many WASI handles"); }
    let handle,e = wcomp::new_own(inst.resources,id,(slot+1) as u32);
    if e.kind != wcomp::ComponentErrorKind.None {
        let _ = wasi_release(slot);
        return e;
    }
    out.ty = own;
    out.bits = handle as u64;
    return wcomp::ComponentError {};
}

fn graph_io_slot(inst: wcomp::ComponentInstance&, id: u32, value: wcomp::ComponentVal) -> i64 {
    let rep,err = wcomp::rep(inst.resources,id,value.bits as u32);
    if err.kind != wcomp::ComponentErrorKind.None { return -1; }
    return wasi_index(rep);
}

fn graph_poll(io: const wwasi::Preview2&, inst: wcomp::ComponentInstance&, deadline: i64, op: u32,
              arg: wcomp::ComponentVal, out: wcomp::ComponentVal&) -> wcomp::ComponentError {
    if op != wwasi::P2_POLL {
        let slot = graph_io_slot(inst,io.pollable,arg);
        if slot < 0 { return wcomp::resource_error("invalid pollable"); }
        let wake = wasi.handles[slot].wake;
        if op == wwasi::P2_READY {
            out.ty = wcomp::BOOL;
            out.bits = if wake <= clock_ns() { 1 } else { 0 };
        } else if !wasi_wait(deadline,wake) { return wcomp::link_error("poll deadline exceeded"); }
        return wcomp::ComponentError {};
    }
    if arg.length == 0 || arg.length > 65536 { return wcomp::link_error("invalid poll list"); }
    var first: i64 = 9223372036854775807;
    var wakes: i64[>..] = [];
    for i in arg.length {
        let slot = graph_io_slot(inst,io.pollable,inst.children[arg.first+i]);
        if slot < 0 { return wcomp::resource_error("invalid pollable"); }
        let wake = wasi.handles[slot].wake;
        first = min(first,wake);
        wakes.push(wake);
    }
    if !wasi_wait(deadline,first) { return wcomp::link_error("poll deadline exceeded"); }
    let now = clock_ns();
    out.ty = io.indices;
    out.first = inst.children.len;
    for wake,i in wakes {
        if wake <= now { inst.children.push(wcomp::ComponentVal {ty:wcomp::U32,bits:i as u64,..}); }
    }
    out.length = inst.children.len-out.first;
    return wcomp::ComponentError {};
}

fn graph_wasi_call(io: const wwasi::Preview2&, inst: wcomp::ComponentInstance&, deadline: i64,
                   event: wcomp::ComponentHostCall, args: const wcomp::ComponentVal[:],
                   out: wcomp::ComponentVal&) -> wcomp::ComponentError {
    let op = event.id;
    if op == GRAPH_IO_DROP {
        if !wasi_release(wasi_index(event.destructor.rep)) { return wcomp::resource_error("invalid or still subscribed WASI resource"); }
    } else if op == wwasi::NET_INSTANCE {
        return graph_io_own(inst,out,io.net.network,io.net.results[0],WASI_NETWORK);
    } else if op == wwasi::TCP_CREATE || op == wwasi::UDP_CREATE || op == wwasi::NET_RESOLVE {
        if op == wwasi::NET_RESOLVE {
            let slot = graph_io_slot(inst,io.net.network,args[0]);
            if slot < 0 || wasi.handles[slot].kind != WASI_NETWORK { return wcomp::resource_error("invalid network"); }
        }
        let code = if op == wwasi::NET_RESOLVE { WASI_RESOLVE_FAILED } else { WASI_NET_DENIED };
        out = wcomp::variant_value(inst,io.net.results[op-wwasi::NET_INSTANCE],1,
                                   wcomp::ComponentVal {ty:io.net.err,bits:code as u64,..});
    } else if op == wwasi::P2_ENV { out.ty = io.environment; }
    else if op == wwasi::P2_ARGS { out.ty = io.arguments; }
    else if op == GRAPH_CWD { out.ty = io.cli.cwd; }
    else if op == wwasi::FS_DIRS { out.ty = io.fs_results[0]; }
    else if op == wwasi::P2_TERM_IN { out.ty = io.terminal_in; }
    else if op == wwasi::P2_TERM_OUT || op == wwasi::P2_TERM_ERR { out.ty = io.terminal_out; }
    else if op == wwasi::P2_STDIN { return graph_io_own(inst,out,io.input,io.own_input,WASI_IN); }
    else if op == wwasi::P2_STDOUT || op == wwasi::P2_STDERR {
        return graph_io_own(inst,out,io.output,io.own_output,if op == wwasi::P2_STDOUT { WASI_OUT } else { WASI_ERR });
    } else if op == wwasi::P2_TIMER || op == wwasi::P2_INSTANT {
        let start = if op == wwasi::P2_TIMER { clock_ns() } else { 0 };
        let duration = min(args[0].bits,(9223372036854775807-start) as u64);
        return graph_io_own(inst,out,io.pollable,io.own_poll,WASI_POLL,start+duration as i64);
    } else if op == wwasi::P2_POLL || op == wwasi::P2_BLOCK || op == wwasi::P2_READY {
        return graph_poll(io,inst,deadline,op,args[0],out);
    } else if op == wwasi::P2_IN_SUBSCRIBE || op == wwasi::P2_OUT_SUBSCRIBE {
        let slot = graph_io_slot(inst,if op == wwasi::P2_IN_SUBSCRIBE { io.input } else { io.output },args[0]);
        if slot < 0 { return wcomp::resource_error("invalid stream"); }
        return graph_io_own(inst,out,io.pollable,io.own_poll,WASI_POLL,0,slot);
    } else if (op >= wwasi::P2_READ && op <= wwasi::P2_BLOCK_SKIP) ||
              op == wwasi::P2_SPLICE || op == wwasi::P2_BLOCK_SPLICE {
        let bytes = op == wwasi::P2_READ || op == wwasi::P2_BLOCK_READ;
        let result = if bytes { io.read_result } else { io.check_result };
        if args.len == 3 && args[2].bits == 0 {
            out = wcomp::variant_value(inst,result,0,wcomp::ComponentVal {ty:wcomp::U64,..});
        } else {
            out = wcomp::variant_value(inst,result,1,wcomp::ComponentVal {ty:io.stream_error,bits:1,..});
        }
    } else if op == wwasi::P2_CHECK_WRITE {
        out = wcomp::variant_value(inst,io.check_result,0,wcomp::ComponentVal {ty:wcomp::U64,bits:LOG_LINE as u64,..});
    } else if op == wwasi::P2_FLUSH || op == wwasi::P2_ASYNC_FLUSH { out.ty = io.write_result; }
    else if op == wwasi::P2_WRITE || op == wwasi::P2_WRITE_FLUSH || op == wwasi::P2_ZEROES || op == wwasi::P2_ZEROES_FLUSH {
        let slot = graph_io_slot(inst,io.output,args[0]);
        if slot < 0 { return wcomp::resource_error("invalid output stream"); }
        let zeros = op == wwasi::P2_ZEROES || op == wwasi::P2_ZEROES_FLUSH;
        let size = if zeros { args[1].bits } else { args[1].length as u64 };
        let blocking = op == wwasi::P2_WRITE_FLUSH || op == wwasi::P2_ZEROES_FLUSH;
        if size > LOG_LINE as u64 || (blocking && size > 4096) { return wcomp::link_error("oversized stream write"); }
        var data: u8[>..] = [];
        if zeros { data.resize(size as i64,0); }
        let bytes = if zeros { data[..] } else { wcomp::byte_contents(inst,args[1]) };
        if wasi.handles[slot].kind == WASI_OUT { wasi_line(wasi.output,bytes); }
        else { wasi_line(wasi.error,bytes); }
        out.ty = io.write_result;
    } else { return wcomp::link_error("unsupported plugin service"); }
    return wcomp::ComponentError {};
}
