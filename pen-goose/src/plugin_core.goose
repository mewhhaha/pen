// The WIT reactor uses Pen's host bindings. Its private core dependencies
// run together in a wtime Store and receive only explicit instance arguments.
// Only numeric Wasm values cross between the two stores.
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
    exports: wrt::FuncHandle[>..] = [],
}

var private_pool = wdec::Module {};
var private_engine = wrt::Engine {pool:private_pool,..};
var private_store = wrt::Store {};
var private_modules = PrivateModules {};

fn core_error(reason: const u8[:]) -> bool {
    write_stderr(str("plugin: private core module: ",reason,"\n"));
    return false;
}

fn private_name(src: const u8[:], name: StrSpan) -> StrSpan {
    let at = private_modules.names.len;
    private_modules.names.append(src[name.start..name.start+name.len]);
    return StrSpan {at,name.len};
}

fn compile_provider(bytes: const u8[:], first: i64) -> bool {
    if private_modules.providers.len == 0 {
        var config = wtype::config_default();
        config.limits.max_memory_pages = MAX_MEM_PAGES as u64;
        config.limits.max_memory_bytes = (MAX_MEM_PAGES as u64)<<16;
        config.limits.max_store_memory_bytes = config.limits.max_memory_bytes;
        let err = wrt::engine_init(private_engine,config);
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
    }
    let id,err = wrt::engine_compile_module(private_engine,bytes);
    if !wtype::err_is_ok(err) { return core_error(err.msg); }
    private_modules.providers.push(CoreProvider {
        module_id:id,first:first,count:private_modules.arguments.len-first });
    return true;
}

fn core_signature(types: const u8[:], actual: const wtype::ValType[:]) -> bool {
    if types.len != actual.len { return false; }
    for t,i in types {
        let k = actual[i].kind;
        if (t == VT_I32 && k == wtype::ValKind.I32) || (t == VT_I64 && k == wtype::ValKind.I64) ||
           (t == VT_F32 && k == wtype::ValKind.F32) || (t == VT_F64 && k == wtype::ValKind.F64) ||
           (t == VT_V128 && k == wtype::ValKind.V128) { continue; }
        return false;
    }
    return true;
}

fn core_budget(deadline: i64) -> bool {
    let remaining = deadline-clock_ns();
    if remaining <= 0 { return core_error("deadline exceeded"); }
    wrt::set_execution_limits(private_store,wrt::ExecutionLimits {timeout_ns:remaining});
    return true;
}

fn start_providers(m: const WasmModule&, deadline: i64) -> bool {
    if m.provider_count == 0 { return true; }
    // Test discovery, compilation and live edits share decoded modules.
    // Tear down the previous store before starting a fresh session.
    wrt::rollback_instance(private_store,wrt::InstantiationCheckpoint {});
    wrt::store_init(private_store,private_engine);
    if !core_budget(deadline) { return false; }
    for i in m.provider_start..m.provider_start+m.provider_count {
        let provider = private_modules.providers[i];
        private_store.links.clear();
        private_store.link_bytes.clear();
        for arg in private_modules.arguments[provider.first..provider.first+provider.count] {
            let from = private_modules.providers[arg.source].instance;
            let name = arg.name;
            let group = private_modules.names[name.start..name.start+name.len];
            if arg.field.start < 0 {
                wrt::store_register_instance(private_store,from,group);
            } else {
                let key = arg.original;
                let val,found = wrt::store_instance_export(private_store,from,private_modules.names[key.start..key.start+key.len]);
                if !found || val.kind != wtype::ExternalKind.Func { return core_error("missing private function"); }
                let field = arg.field;
                wrt::store_define_link(private_store,group,private_modules.names[field.start..field.start+field.len],val);
            }
        }
        let id,err = wrt::instantiate_module(private_engine,private_store,provider.module_id);
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
        private_modules.providers[i].instance = id;
    }
    private_modules.exports.clear();
    var ty = wrt::ExternalType {};
    for imp in m.imports {
        if imp.provider < 0 { private_modules.exports.push(wrt::FuncHandle {}); continue; }
        let id = private_modules.providers[imp.provider].instance;
        let h,err = wrt::store_export_handle(private_store,id,mod_str(m,imp.name_span));
        if !wtype::err_is_ok(err) { return core_error(err.msg); }
        let check = wrt::store_external_type(private_engine,private_store,h,ty);
        if !wtype::err_is_ok(check) { return core_error(check.msg); }
        let sig = m.types[imp.type_idx];
        if ty.kind != wtype::ExternalKind.Func ||
           !core_signature(m.type_pool[sig.param_start..sig.param_start+sig.param_len],ty.params) ||
           !core_signature(m.type_pool[sig.res_start..sig.res_start+sig.res_len],ty.results) {
            return core_error("incompatible function type");
        }
        private_modules.exports.push(wrt::func_handle(private_store,h.addr));
    }
    return true;
}

fn call_provider(vm: WasmVm&, m: const WasmModule&, index: i64) -> bool {
    if !core_budget(vm.deadline_ns) { return false; }
    let sig = m.types[m.imports[index].type_idx];
    var args: wtype::Value[>..] = [];
    var at: i64 = 0;
    for t in m.type_pool[sig.param_start..sig.param_start+sig.param_len] {
        let bits = vm.yield_args[at];
        at += 1;
        if t == VT_I32 { args.push(wtype::val_u32(bits as! u32)); }
        else if t == VT_I64 { args.push(wtype::val_u64(bits)); }
        else if t == VT_F32 { args.push(wtype::val_f32_bits(bits as! u32)); }
        else if t == VT_F64 { args.push(wtype::val_f64_bits(bits)); }
        else if t == VT_V128 { args.push(wtype::val_v128(bits,vm.yield_args[at])); at += 1; }
        else { return false; }
    }
    let out = wrt::invoke_handle(private_engine,private_store,private_modules.exports[index],args);
    if !wtype::err_is_ok(out.err) { return core_error(out.err.msg); }
    if out.kind != wrt::OutcomeKind.Returned || out.results_len != sig.res_len { return core_error("call did not return"); }
    for v in private_store.last_results[out.results_start..out.results_start+out.results_len] {
        vm_push(vm,v.lo);
        if v.kind == wtype::ValKind.V128 { vm_push(vm,v.hi); }
    }
    return true;
}
