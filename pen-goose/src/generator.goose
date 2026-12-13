// The compiler plugin supplies a zero-import guest and a U32 packet. Only
// copied bytes and diagnostic text survive this invocation.
import std;
import json;
import os;
import wasm_vm;
import wasm_dec;
import protocol;

const GENERATOR_WORD_LIMIT: i64 = 33554432;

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
    var m = WasmModule {};
    if !decode_wasm_module(wasm,m) { out.data.append(m.err); return; }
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
    if !vm_instantiate(vm,m) { generator_trap(vm,m,out); return; }
    if vm.mem.len >= TRAP_SITE_OFFSET+4 { mem_w32(vm.mem,TRAP_SITE_OFFSET,0); }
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
    if vm.mem.len >= TRAP_SITE_OFFSET+4 { mem_w32(vm.mem,TRAP_SITE_OFFSET,0); }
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
