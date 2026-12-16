// A compiler plugin supplies a zero-import guest and a U32 packet.
// Each invocation has a fresh instance, including memory and globals.
import std;
import json;
import os;
import wasm_vm;
import wasm_dec;
import protocol;

const GENERATOR_WORD_LIMIT: i64 = 33554432;

// Cache up to 64 generators in this CLI process. Keep owned source bytes
// for exact identity even when a plugin overwrites the same input buffer.
// Function descriptors and bytecode use module-relative offsets. Restoring
// their slices into a new module needs no relocation or borrowed guest view.
struct GeneratorCode {
    source: StrSpan,
    functions: StrSpan,
    code: StrSpan,
    sites: StrSpan,
}

root struct GeneratorCache {
    active: i64 = -1,
    entries: GeneratorCode[>..] = [],
    source: u8[>..] = [],
    functions: WasmFunc[>..] = [],
    code: u32[>..] = [],
    sites: WasmSite[>..] = [],
}

var generator_cache = GeneratorCache {};
var generator_module = WasmModule {};

fn generator_decode(src: const u8[:], m: WasmModule&, cache: GeneratorCache&) -> bool {
    for entry,i in cache.entries {
        let s = entry.source;
        if s.len == src.len && cache.source[s.start..s.start+s.len] == src {
            if cache.active == i { return true; }
            let f = entry.functions;
            let c = entry.code;
            cache.active = -1;
            if !decode_with_code(src,m,cache.functions[f.start..f.start+f.len],cache.code[c.start..c.start+c.len]) { return false; }
            let sites = entry.sites;
            m.sites.append(cache.sites[sites.start..sites.start+sites.len]);
            cache.active = i;
            return true;
        }
    }
    cache.active = -1;
    if !decode_wasm_module(src,m) { return false; }
    if m.abi_kind != ABI_SQUID || m.abi_version != 8 || m.imports.len > 0 || m.code.len == 0 { return true; }
    // A large generator remains usable without evicting the smaller set.
    let budget: i64 = 64*1024*1024;
    // Estimate retained storage using ten 64-bit slots per function.
    let per_function: i64 = 80;
    let size = src.len+m.code.len*4+m.sites.len*8+m.funcs.len*per_function;
    if size > budget { return true; }
    if cache.entries.len >= 64 || cache.source.len+cache.code.len*4+cache.sites.len*8+cache.functions.len*per_function+size > budget {
        cache.entries.clear();
        cache.source.clear();
        cache.functions.clear();
        cache.code.clear();
        cache.sites.clear();
    }
    cache.active = cache.entries.len;
    cache.entries.push(GeneratorCode {
        source: StrSpan {cache.source.len,src.len},
        functions: StrSpan {cache.functions.len,m.funcs.len},
        code: StrSpan {cache.code.len,m.code.len},
        sites: StrSpan {cache.sites.len,m.sites.len},
    });
    cache.source.append(src);
    cache.functions.append(m.funcs);
    cache.code.append(m.code);
    cache.sites.append(m.sites);
    return true;
}

root struct GeneratorResult {
    // -1 is success. Nonnegative values are the WIT call-error cases.
    error_kind: i64 = 0,
    data: u8[>..] = [],
    kind: u8[>..] = [],
    message: u8[>..] = [],
    unit: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
}

fn generator_trap(vm: const WasmVm&, m: const WasmModule&, out: GeneratorResult&) {
    if starts_with(vm.trap_msg,"execution deadline exceeded") {
        out.error_kind = 2;
        return;
    }
    out.error_kind = 1;
    if vm.mem.len >= TRAP_SITE_OFFSET+4 {
        let id = mem_r32(vm.mem,TRAP_SITE_OFFSET) as i64;
        if id > 0 && id <= m.traps.len {
            let site = m.traps[id-1];
            out.message.append(mod_str(m,site.msg_span));
            out.unit = site.unit;
            out.start = site.start;
            out.end = site.end;
            if site.kind == 1 {
                out.kind.append("panic");
                out.data.append("panic");
                if out.message.len > 0 { out.data.append(": "); json::format_string(out.data,out.message); }
            } else if site.kind == 2 {
                out.kind.append("bounds");
                out.data.append("index out of bounds");
            } else {
                out.kind.append("unreachable");
                out.data.append("unreachable");
            }
            return;
        }
    }
    out.data.append(vm.trap_msg);
}

fn generator_call(wasm: const u8[:], name: const u8[:], input: const u8[:],
                  deadline: i64, out: GeneratorResult&) {
    if input.len/4 > GENERATOR_WORD_LIMIT { out.data.append("Stage-0 input exceeds packet limit"); return; }
    if clock_ns() >= deadline { out.error_kind = 2; return; }
    if !generator_decode(wasm,generator_module,generator_cache) { out.data.append(generator_module.err); return; }
    generator_invoke(generator_module,name,input,deadline,out);
}

fn generator_invoke(m: WasmModule&, name: const u8[:], input: const u8[:],
                    deadline: i64, out: GeneratorResult&) {
    if m.abi_kind != ABI_SQUID || m.abi_version != 8 {
        out.data.append("Stage-0 guest does not use Squid ABI 8"); return;
    }
    if m.imports.len > 0 {
        out.data.append("Stage-0 guest requires Wasm host import"); return;
    }
    for t,i in m.tables {
        if t.min < 0 || t.min > 1048576 { out.data.append("Stage-0 table exceeds limit"); return; }
        m.tables[i].max = min(t.max,1048576);
    }
    let entry = mod_find_export(m,name,0);
    let alloc = mod_find_export(m,"squid:allocate",0);
    let reset = mod_find_export(m,"squid:reset",0);
    var valid = false;
    for sig in m.signatures {
        if name == mod_str(m,sig.name) {
            valid = sig.parameter == VTYPE_ARRAY_U32 && sig.result == VTYPE_ARRAY_U32;
        }
    }
    if !valid || !hook_signature(m,entry,true,true) {
        out.data.append("Stage-0 export must take and return Array U32"); return;
    }
    if !m.has_mem || mod_find_export(m,"squid:memory",2) != 0 ||
       !hook_signature(m,alloc,true,true) || !hook_signature(m,reset,true,true) {
        out.data.append("invalid Stage-0 memory, allocator or reset"); return;
    }
    if clock_ns() >= deadline { out.error_kind = 2; return; }
    var vm = WasmVm {};
    vm.deadline_ns = deadline;
    // A short generator starts with 32 KiB and grows on demand.
    if !vm_instantiate(vm,m,4096) { generator_trap(vm,m,out); return; }
    let args: u64[1] = [(input.len+4) as u64];
    var result: u64[>..] = [];
    if !vm_hook(vm,m,reset,0) || vm_call_nested(vm,m,alloc,args,result) != VM_DONE {
        generator_trap(vm,m,out); return;
    }
    let p = u32v(result[0]) as i64;
    if p == 0 || p%4 != 0 || p+4+input.len > vm.mem.len {
        out.data.append("invalid Stage-0 input array"); return;
    }
    mem_w32(vm.mem,p,(input.len/4) as u32);
    copy_from(vm.mem[p+4..p+4+input.len],input);
    let packet: u64[1] = [p as u64];
    if vm_call_nested(vm,m,entry,packet,result) != VM_DONE {
        generator_trap(vm,m,out); return;
    }
    let q = u32v(result[0]) as i64;
    if q == 0 || q%4 != 0 || q+4 > vm.mem.len {
        out.data.append("invalid Stage-0 output array"); return;
    }
    let count = mem_r32(vm.mem,q) as i64;
    if count > GENERATOR_WORD_LIMIT || q+4+count*4 > vm.mem.len {
        out.data.append("invalid Stage-0 output length"); return;
    }
    out.data.append(vm.mem[q+4..q+4+count*4]);
    out.error_kind = -1;
}
