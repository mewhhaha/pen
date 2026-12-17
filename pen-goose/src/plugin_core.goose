// Link a component’s core instances in the pinned Goose wtime store.
// Only named canonical lowerings and resource intrinsics reach Pen.
import std;
import os;
import wasm_dec;
import wasm_vm;
import types.error;
import types.types;
import types.features;
import decode.module;
import runtime.store;
import runtime.exec;
import runtime.invoke;
import runtime.inspect;
import runtime.rollback;
import runtime.budget;

struct CoreArgument {
    name: StrSpan,
    source: i64,
    // A component may construct an instance from named exports of
    // different modules. A missing field passes the entire instance.
    field: StrSpan = StrSpan {-1,0},
    original: StrSpan = StrSpan {0,0},
    sort: u8 = 0,
    host: i64 = -1,
    callback: u32 = 0,
}

struct CoreCall {
    provider: i64,
    name: StrSpan,
    memory: i64,
    field: StrSpan,
    allocator: bool,
}

struct CoreBuffer {
    addr: u32,
    first: i64,
    end: i64,
}

struct CoreProvider {
    module_id: wrt::ModuleHandle,
    first: i64,
    count: i64,
    instance: i64 = -1,
}

root struct PrivateModules {
    names: u8[>..] = [],
    arguments: CoreArgument[>..] = [],
    providers: CoreProvider[>..] = [],
    calls: CoreCall[>..] = [],
    buffers: CoreBuffer[>..] = [],
}

var private_pool = wdec::Module {};
var private_engine = wrt::Engine {pool:private_pool,..};
var private_store = wrt::Store {};
var private_modules = PrivateModules {};
// A callback may run inside realloc while earlier arguments are still
// being assembled. Give imports separate scratch space from the caller.
var callback_vm = WasmVm {};

fn core_error(reason: const u8[:]) -> bool {
    write_stderr(str("plugin: private core module: ",reason,"\n"));
    return false;
}

fn private_name(src: const u8[:], name: StrSpan) -> StrSpan {
    let at = private_modules.names.len;
    private_modules.names.append(src[name.start..name.start+name.len]);
    return StrSpan {at,name.len};
}

fn plugin_config(base: wtype::Config) -> wtype::Config {
    var config = base;
    config.limits.max_memory_pages = MAX_MEM_PAGES as u64;
    config.limits.max_memory_bytes = (MAX_MEM_PAGES as u64)<<16;
    config.limits.max_store_memory_bytes = config.limits.max_memory_bytes;
    return config;
}

fn compile_provider(bytes: const u8[:], first: i64) -> bool {
    if private_modules.providers.len == 0 {
        let err = wrt::engine_init(private_engine,plugin_config(wtype::config_default()));
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
    }
    let id,err = wrt::engine_compile_module(private_engine,bytes);
    if !wtype::err_is_ok(err) { return core_error(err.msg); }
    private_modules.providers.push(CoreProvider {
        module_id:id,first:first,count:private_modules.arguments.len-first });
    return true;
}

fn core_budget(deadline: i64) -> bool {
    let remaining = deadline-clock_ns();
    if remaining <= 0 { return core_error("deadline exceeded"); }
    wrt::set_execution_limits(private_store,wrt::ExecutionLimits {timeout_ns:remaining});
    return true;
}

// A projected lower can only satisfy the import explicitly named in the
// instantiation argument. Keep the signature from the importing module.
fn link_host(provider: CoreProvider, index: i64, group: const u8[:]) -> bool {
    let arg = private_modules.arguments[index];
    let name = private_modules.names[arg.field.start..arg.field.start+arg.field.len];
    let id = provider.module_id.index;
    let module_info = private_engine.modules[id];
    for imp in private_engine.pool.imports[module_info.imports_start..module_info.imports_start+module_info.imports_len] {
        if wrt::eng_mod_slice(private_engine,id,imp.module_span) != group ||
           wrt::eng_mod_slice(private_engine,id,imp.name_span) != name { continue; }
        if imp.kind != wdec::ImportKindTag.Func { return core_error("expected a function import"); }
        let addr,err = wrt::store_create_module_host_func(private_engine,private_store,provider.module_id,
            imp.type_idx,1,index as u32);
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
        private_modules.arguments[index].callback = addr;
        wrt::store_define_link(private_store,group,name,wrt::ExternVal {kind:wtype::ExternalKind.Func,addr:addr});
        break;
    }
    return true;
}

fn canonical_address(source: i64, key: StrSpan) -> i64 {
    let memory,found = wrt::store_instance_export(private_store,private_modules.providers[source].instance,
        private_modules.names[key.start..key.start+key.len]);
    if !found || memory.kind != wtype::ExternalKind.Memory { return graph_error("missing canonical memory"); }
    let mt = private_store.mems[memory.addr].ty;
    if mt.index_type != wtype::IndexType.I32 || mt.shared || mt.page_size_log2 != 16 {
        return graph_error("expected wasm32 canonical memory");
    }
    return memory.addr as i64;
}

// Only the memory declared on this lower is visible to Pen. A reentrant
// allocator may grow it, so do not hold a borrowed slice across dispatch.
fn graph_host<Import>(vm: WasmVm&, m: const WasmModule&, kind: u32, id: u32) -> wrt::RunOutcome {
    if kind != 1 || id >= private_modules.arguments.len { return wrt::host_error("unknown callback"); }
    let arg = private_modules.arguments[id];
    let sig = private_store.funcs[arg.callback];
    let start = private_store.stack.len-sig.host_params_len;
    vm.sp = 0;
    vm.yield_func_idx = arg.host;
    vm.yield_args.clear();
    for a in private_store.stack[start..] {
        if a.kind != wtype::ValKind.I32 && a.kind != wtype::ValKind.I64 { return wrt::host_error("expected integer"); }
        vm.yield_args.push(a.lo);
    }
    private_store.stack.resize(start,wtype::Value {});
    vm.mem.clear();
    var addr: u32 = 0;
    if arg.source >= 0 {
        let target = canonical_address(arg.source,arg.original);
        if target < 0 { return wrt::host_error("invalid lower memory"); }
        addr = target as u32;
        snapshot_result(vm,addr,wrt::mem_byte_length(private_store,addr) as i64);
    }
    if !Import(vm,m) || vm.sp != sig.host_results_len { return wrt::host_error("failed plugin import"); }
    if arg.source >= 0 && !publish_response(vm,addr) { return wrt::host_error("invalid host response"); }
    for i in vm.sp {
        let ty = private_store.host_val_types[sig.host_results_start+i];
        if ty.kind == wtype::ValKind.I32 { private_store.stack.push(wtype::val_u32(vm.stack[i] as! u32)); }
        else if ty.kind == wtype::ValKind.I64 { private_store.stack.push(wtype::val_u64(vm.stack[i])); }
        else { return wrt::host_error("expected integer result"); }
    }
    return wrt::stack_result(wtype::err_ok());
}

fn publish_response(vm: const WasmVm&, addr: u32) -> bool {
    if vm.mem.len as u64 != wrt::mem_byte_length(private_store,addr) { return false; }
    // Preserve sparse zero pages. A small host reply should not
    // materialize every page of a plugin's linear memory.
    for b,i in vm.mem {
        let at = i as u64;
        if wrt::mem_read_u8(private_store,addr,at) != b { wrt::mem_write_u8(private_store,addr,at,b); }
    }
    return true;
}

fn start_providers<Import>(m: const WasmModule&, deadline: i64) -> bool {
    private_modules.buffers.clear();
    if m.provider_count == 0 { return true; }
    // Test discovery, compilation and live edits share decoded modules.
    // Tear down the previous store before starting a fresh session.
    wrt::rollback_instance(private_store,wrt::InstantiationCheckpoint {});
    wrt::store_init(private_store,private_engine);
    callback_vm.deadline_ns = deadline;
    if !core_budget(deadline) { return false; }
    for i in m.provider_start..m.provider_start+m.provider_count {
        let provider = private_modules.providers[i];
        private_store.links.clear();
        private_store.link_bytes.clear();
        for j in provider.first..provider.first+provider.count {
            let arg = private_modules.arguments[j];
            let name = arg.name;
            let group = private_modules.names[name.start..name.start+name.len];
            if arg.host >= 0 {
                if !link_host(provider,j,group) { return false; }
                continue;
            }
            let from = private_modules.providers[arg.source].instance;
            if arg.field.start < 0 {
                wrt::store_register_instance(private_store,from,group);
            } else {
                let key = arg.original;
                let val,found = wrt::store_instance_export(private_store,from,private_modules.names[key.start..key.start+key.len]);
                let kinds: wtype::ExternalKind[5] = [wtype::ExternalKind.Func,wtype::ExternalKind.Table,
                    wtype::ExternalKind.Memory,wtype::ExternalKind.Global,wtype::ExternalKind.Tag];
                if !found || val.kind != kinds[arg.sort] { return core_error("missing or incompatible projected export"); }
                let field = arg.field;
                wrt::store_define_link(private_store,group,private_modules.names[field.start..field.start+field.len],val);
            }
        }
        let id,err = wrt::instantiate_module_with_host(private_engine,private_store,provider.module_id) {
            kind,index => graph_host(callback_vm,m,kind,index,Import).err
        };
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
        private_modules.providers[i].instance = id;
    }
    return true;
}

fn graph_error(reason: const u8[:]) -> i64 {
    let _ = core_error(reason);
    return -1;
}

// Arguments are written by the host after realloc returns. Lists may
// contain strings allocated later, so publish them together on entry.
fn publish_arguments(vm: const WasmVm&, addr: u32) -> bool {
    for buf in private_modules.buffers {
        if buf.addr != addr { return core_error("canonical memory mismatch"); }
        let err = wrt::mem_write_slice(private_store,addr,buf.first as u64,vm.mem[buf.first..buf.end]);
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
    }
    private_modules.buffers.clear();
    return true;
}

// The canonical result decoder needs an owned snapshot until post-return.
// wtime can migrate memory zero from flat storage to sparse pages on grow.
fn snapshot_result(vm: WasmVm&, addr: u32, length: i64) {
    vm.mem.clear();
    if addr == 0 && private_store.mems[addr].is_flat0 {
        vm.mem.append(bytes_of(private_store.fast_mem0[..length/4]));
        return;
    }
    for page in length/wrt::MEM_CHUNK_SIZE {
        let start = wrt::mem_find_chunk(private_store,addr,page as u64);
        if start < 0 { vm.mem.resize(vm.mem.len+wrt::MEM_CHUNK_SIZE,0); }
        else { vm.mem.append(private_store.mem_chunks[start..start+wrt::MEM_CHUNK_SIZE]); }
    }
}

fn prepare_graph_call(entry: CoreCall, name: const u8[:], args: const u64[:], results: i64,
                      params: wtype::Value[>..]&) -> i64 {
    let func = entry.name;
    let h,err = wrt::store_export_handle(private_store,private_modules.providers[entry.provider].instance,
        private_modules.names[func.start..func.start+func.len]);
    if !wtype::err_is_ok(err) { return graph_error(err.msg); }
    var ty = wrt::ExternalType {};
    let check = wrt::store_external_type(private_engine,private_store,h,ty);
    if !wtype::err_is_ok(check) { return graph_error(check.msg); }
    if ty.kind != wtype::ExternalKind.Func || ty.params.len != args.len || ty.results.len != results ||
       (entry.allocator && (args.len != 4 || results != 1)) { return graph_error(str("wrong signature for ",name)); }
    for a,i in args {
        if ty.params[i].kind != wtype::ValKind.I32 { return graph_error("expected i32 argument"); }
        params.push(wtype::val_u32(a as! u32));
    }
    for r in ty.results { if r.kind != wtype::ValKind.I32 { return graph_error("expected i32 result"); } }
    return h.addr as i64;
}

// An imported list is lowered during an active invocation. Keep the
// caller's deadline, publish earlier writes and reacquire memory after
// the synchronous allocator returns (it can grow the memory).
fn graph_realloc(vm: WasmVm&, m: const WasmModule&, index: i64, args: const u64[:]) -> i64 {
    if index < 0 || index >= m.graph_count { return -1; }
    let entry = private_modules.calls[m.graph_start+index];
    if !entry.allocator { return -1; }
    let target = canonical_address(entry.memory,entry.field);
    if target < 0 { return -1; }
    let addr = target as u32;
    if !publish_response(vm,addr) { return -1; }
    var params: wtype::Value[>..] = [];
    let function = prepare_graph_call(entry,"import realloc",args,1,params);
    if function < 0 { return -1; }
    let handle = wrt::func_handle(private_store,function as u32);
    let out = wrt::invoke_handle(private_engine,private_store,handle,params);
    if !wtype::err_is_ok(out.err) { return graph_error(out.err.msg); }
    if out.kind != wrt::OutcomeKind.Returned || out.results_len != 1 { return -1; }
    let value = (private_store.last_results[out.results_start].lo as! u32) as i64;
    snapshot_result(vm,addr,wrt::mem_byte_length(private_store,addr) as i64);
    return value;
}

fn invoke_graph<Import>(vm: WasmVm&, m: const WasmModule&, index: i64, name: const u8[:],
                args: const u64[:], results: i64) -> i64 {
    if index < 0 || index >= m.graph_count { return graph_error(str("missing export ",name)); }
    let entry = private_modules.calls[m.graph_start+index];
    let target = canonical_address(entry.memory,entry.field);
    if target < 0 { return -1; }
    let addr = target as u32;
    var params: wtype::Value[>..] = [];
    let function = prepare_graph_call(entry,name,args,results,params);
    if function < 0 { return -1; }
    if !entry.allocator && !publish_arguments(vm,addr) { return -1; }
    if !core_budget(vm.deadline_ns) { return -1; }
    let handle = wrt::func_handle(private_store,function as u32);
    callback_vm.deadline_ns = vm.deadline_ns;
    let out = wrt::invoke_handle_with_outcome(private_engine,private_store,handle,params) {
        kind,id => graph_host(callback_vm,m,kind,id,Import)
    };
    if !wtype::err_is_ok(out.err) { return graph_error(str(name," trapped: ",out.err.msg)); }
    if out.kind != wrt::OutcomeKind.Returned || out.results_len != results { return graph_error("call did not return"); }
    if results == 0 { return 0; }
    let value = (private_store.last_results[out.results_start].lo as! u32) as i64;
    let length = wrt::mem_byte_length(private_store,addr) as i64;
    if entry.allocator {
        if value > length || args[3] > (length-value) as u64 { return graph_error("allocation out of bounds"); }
        let end = value+(args[3] as i64);
        if vm.mem.len < end { vm.mem.resize(end,0); }
        private_modules.buffers.push(CoreBuffer {addr,value,end});
    } else {
        snapshot_result(vm,addr,length);
    }
    return value;
}
