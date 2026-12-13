// Native packages reuse the game Wasm for an isolated worker VM. The
// guest can be AOT-compiled independently of this worker's clock policy.
import std;
import os;
import json;
import text_util;
import wasm_dec;
import wasm_vm;
import kernels;

const BATCH_DEADLINE_NS: i64 = 500000000;

fn worker_deadlines(dir: const u8[:]) -> bool, bool {
    let path = str(dir,"/game.json");
    if !file_exists(path) { return false,true; }
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false,false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    if !root || !json_is_obj(root) { return false,false; }
    let field = json::member(root,"worker_deadlines");
    if !field { return false,true; }
    return json::as_bool(field);
}

fn worker_error(reason: const u8[:]) -> i64 {
    write_stderr(str("check-workers: ",reason,"\n"));
    return 1;
}

// Use the production batch path to exercise the protocol's fixed-width
// qualification kernels. Never call a nonterminating probe unbounded.
fn worker_probe(host: KernelHost&, m: const WasmModule&, vm: WasmVm&, k: WasmKernelEntry, spin: bool) -> bool {
    host.ready.clear();
    host.ready_vals.clear();
    let input: u32[4] = [1,2,3,4];
    let count: u32 = if spin { 1 } else { 4 };
    kh_exec_batch(host,m,vm,1,k,k.binding_hash,0,count,-1,input[..count as i64]);
    if host.ready.len != 1 { return false; }
    if spin {
        return !host.worker_ready && !host.ready[0].is_batch_ok && host.ready_vals.len == 3 &&
               host.ready_vals[1] == KERR_TIMEOUT as f32;
    }
    let expected: f32[4] = [2.0,4.0,6.0,8.0];
    return host.ready[0].is_batch_ok && host.ready_vals.len == 17 && host.ready_vals[13..] == expected[..];
}

fn check_workers(root: const u8[:]) -> i64 {
    let child = str(root,"/game");
    let dir = if file_exists(str(root,"/game.wasm")) { root } else { child[..] };
    var bytes: u8[>..] = [];
    if !file_exists(str(dir,"/game.json")) || !read_file(str(dir,"/game.wasm"),bytes) {
        return worker_error("expected game.json and game.wasm in a Goose package");
    }
    let bounded,valid = worker_deadlines(dir);
    if !valid { return worker_error("invalid game.json or worker_deadlines"); }
    var m = WasmModule {};
    if !decode_wasm_module(bytes,m) { return worker_error(m.err); }
    var host = KernelHost {};
    kernel_init(host,m,true);
    var vm = WasmVm {};
    if m.kernels.len > 0 {
        if !hook_signature(m,host.alloc_func,true,true) || !hook_signature(m,host.reset_func,true,true) {
            return worker_error("missing or invalid allocator or reset hook");
        }
        if bounded { vm.deadline_ns = clock_ns()+BATCH_DEADLINE_NS; }
        if !vm_instantiate(vm,m) { return worker_error(vm.trap_msg); }
        host.worker_ready = true;
    }
    var twice: i64 = -1;
    var spin: i64 = -1;
    for k,i in m.kernels {
        let name = mod_str(m,k.name_span);
        if name == "double_fixed" { twice = i; }
        if name == "spin_forever" { spin = i; }
    }
    if twice >= 0 {
        host.batch_budget_ns = if bounded { BATCH_DEADLINE_NS } else { 0 };
        if !worker_probe(host,m,vm,m.kernels[twice],false) { return worker_error("double_fixed output mismatch"); }
    }
    if bounded && spin >= 0 {
        host.batch_budget_ns = 40000000;
        if !worker_probe(host,m,vm,m.kernels[spin],true) { return worker_error("spin_forever did not time out"); }
        host.batch_budget_ns = BATCH_DEADLINE_NS;
        if twice >= 0 && !worker_probe(host,m,vm,m.kernels[twice],false) {
            return worker_error("worker did not recover after the deadline");
        }
    }
    write_stderr(str("check-workers OK: worker_deadlines=",bounded,", kernels=",m.kernels.len,"\n"));
    return 0;
}
