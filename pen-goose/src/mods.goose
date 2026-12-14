// Frame mods have no callbacks. Every mod receives its own copy of the
// original input, subject to its manifest. Only the host combines replies.
import std;
import os;
import binary;
import json;
import math_ext;
import guest;
import wasm_vm;
import wasm_dec;
import packets;
import protocol;
import window_wire;

const MOD_MAX_EVENTS: i64 = 64;
const MOD_MAX_REPLY: i64 = 2+MOD_MAX_EVENTS*EVENT_FLOATS;
const MOD_INIT: u32 = 0x80000000;
const MOD_DEADLINE: i64 = 100000000;

struct ModEntry {
    name: StrSpan,
    observe: bool = false,
    input: bool = false,
    stopped: bool = false,
}

struct ModExports {
    frame: i64 = -1,
    alloc: i64 = -1,
    reset: i64 = -1,
    enter: i64 = -1,
    leave: i64 = -1,
    finish: i64 = -1,
}

root struct Mods {
    names: u8[>..] = [],
    entries: ModEntry[>..] = [],
    pipes: u8[>..] = [],
    primary: ModExports = ModExports {},
    tick: i64 = 0,
    request: f32[>..] = [],
    answer: f32[>..] = [],
    added: f32[>..] = [],
    err: u8[>..] = [],
}

fn mod_manifest(mods: Mods&, item: ModEntry&, dir: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/mod.json"),raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    guard root else { return false; }
    let node = json::member(root,"name");
    guard node else { return false; }
    let name,ok = json::as_string(node);
    if !ok || name.len == 0 || name.len > 64 { return false; }
    for c in name {
        if c < 128 && !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'z') &&
           !(c >= 'A' && c <= 'Z') && c != '-' && c != '_' && c != ' ' { return false; }
    }
    mods.names.append(name);
    let caps = json::member(root,"capabilities");
    if caps && json_is_arr(caps) {
        var cur = caps.first;
        while cur {
            let cap,valid = json::as_string(cur);
            if !valid { return false; }
            if cap == "observe" { item.observe = true; }
            else if cap == "input" { item.input = true; }
            else { write_stderr(str("unknown mod capability ",cap,"\n")); return false; }
            cur .= cur.next;
        }
    }
    return true;
}

fn mod_load(f: ModExports&, m: WasmModule&, vm: WasmVm&, wasm: const u8[:], err: u8[>..]&) -> bool {
    if !decode_wasm_module(wasm,m) { err.append(m.err); return false; }
    if m.imports.len != 0 { err.append("mods cannot import host functions"); return false; }
    if !m.has_mem || m.mem_min > 1024 { err.append("mod needs memory within 64 MiB"); return false; }
    m.mem_max = min(m.mem_max,1024);
    f = ModExports {};
    f.frame = mod_find_export(m,"frame",0);
    if m.abi_kind == ABI_SQUID {
        var valid = false;
        for sig in m.signatures {
            if sig.callback_in != 0 || sig.callback_out != 0 || sig.parameter == VTYPE_CALLBACK {
                err.append("a mod takes no host callbacks"); return false;
            }
            if mod_str(m,sig.name) == "frame" {
                valid = sig.parameter == VTYPE_ARRAY_F32 && sig.result == VTYPE_ARRAY_F32;
            }
        }
        if !valid { err.append("a mod must export frame: Array F32 -> Array F32"); return false; }
        f.alloc = mod_find_export(m,"squid:allocate",0);
        f.reset = mod_find_export(m,"squid:reset",0);
        f.finish = mod_find_export(m,"squid:finish_invocation",0);
        if m.abi_version == 3 {
            f.enter = mod_find_export(m,"squid:ownership_enter",0);
            f.leave = mod_find_export(m,"squid:ownership_leave",0);
        }
        if mod_find_export(m,"squid:memory",2) != 0 || !hook_signature(m,f.reset,true,true) {
            err.append("missing mod memory or reset hook"); return false;
        }
    } else if m.abi_kind == ABI_MOD {
        f.alloc = mod_find_export(m,"pen:allocate",0);
        f.reset = mod_find_export(m,"pen:reset",0);
        if f.reset >= 0 && !hook_signature(m,f.reset,true,true) { err.append("invalid pen:reset"); return false; }
    }
    if !hook_signature(m,f.frame,true,true) || !hook_signature(m,f.alloc,true,true) {
        err.append("missing or invalid mod frame or allocator"); return false;
    }
    vm.deadline_ns = clock_ns()+MOD_DEADLINE;
    if !vm_instantiate(vm,m) { err.append(vm.trap_msg); return false; }
    return true;
}

fn mod_invoke(f: const ModExports&, m: const WasmModule&, vm: WasmVm&, request: const f32[:],
              answer: f32[>..]&, err: u8[>..]&) -> bool {
    vm.deadline_ns = clock_ns()+MOD_DEADLINE;
    vm.next_poll = vm.steps+1;
    if !vm_hook(vm,m,f.enter,0) || !vm_hook(vm,m,f.reset,0) { return false; }
    let ptr,ok = guest_write_f32_array(vm,m,f.alloc,request,err);
    if !ok { return false; }
    var result: u64[>..] = [];
    let args: u64[1] = [ptr];
    if vm_call_nested(vm,m,f.frame,args,result) != VM_DONE || result.len != 1 {
        err.append(vm.trap_msg); return false;
    }
    let addr = (result[0]&0xffffffff) as i64;
    if addr+4 > vm.mem.len || mem_r32(vm.mem,addr) > MOD_MAX_REPLY {
        err.append("invalid mod response length"); return false;
    }
    if !guest_read_f32_array(vm,result[0],answer,err) { return false; }
    if !vm_hook(vm,m,f.leave,0) || !vm_hook(vm,m,f.finish,0) || !vm_hook(vm,m,f.reset,0) ||
       (f.leave >= 0 && (!vm_hook(vm,m,f.leave,2) || !vm_hook(vm,m,f.reset,0))) {
        err.append("mod cleanup failed"); return false;
    }
    return true;
}

// Additional modules live in independent copies of this same Goose VM.
// A length with the high bit set starts a fresh module (also for the next
// benchmark run). All other messages carry only little-endian f32 lanes.
fn mod_worker() -> i64 {
    var f = ModExports {};
    var m = WasmModule {};
    var vm = WasmVm {};
    var bytes: u8[>..] = [];
    var err: u8[>..] = [];
    var answer: f32[>..] = [];
    var live = false;
    while read_exact(bytes,4) {
        let header = binary::u32le(bytes,0);
        let size = (header&0x7fffffff) as i64;
        if size == 0 || !read_exact(bytes,size) { return 1; }
        err.clear();
        if (header&MOD_INIT) != 0 {
            live = mod_load(f,m,vm,bytes,err);
            if live { send_word(1); continue; }
        } else if live {
            var image: u8[>..] = [];
            format_uleb(image,size);
            image.append(bytes);
            let request,ok = from_bytes<f32[]>(image);
            if ok && mod_invoke(f,m,vm,request,answer,err) {
                send_word((answer.len+1) as u32);
                if answer.len > 0 { write_stdout(bytes_of(answer[..])); flush_stdout(); }
                continue;
            }
            live = false;
        }
        if err.len > 0 { write_stderr(str("mod worker: ",err,"\n")); }
        send_word(0);
    }
    return 0;
}

fn mod_exchange(mods: Mods&, slot: i64, data: const u8[:], init: bool) -> bool {
    var bytes: u8[>..] = [];
    binary::write_u32le(bytes,(data.len as u32) | (if init { MOD_INIT } else { 0 }));
    bytes.append(data);
    let pipe = str(mods.pipes,"/",slot);
    if !write_file(pipe,bytes) || !read_exact(bytes,4) { mods.err.append("mod worker unavailable"); return false; }
    let count = (binary::u32le(bytes,0) as i64)-1;
    if count < 0 || count > MOD_MAX_REPLY { mods.err.append("mod worker failed"); return false; }
    if init { return count == 0; }
    if !read_exact(bytes,count*4) { return false; }
    mods.answer.clear();
    for i in count { mods.answer.push(binary::f32_of_bits(binary::u32le(bytes,i*4))); }
    return true;
}

fn mods_load(mods: Mods&, m: WasmModule&, vm: WasmVm&, paths: const u8[:]) -> bool {
    if paths.len == 0 { return true; }
    var wasm: u8[>..] = [];
    for dir in split(paths,0) {
        if dir.len == 0 { continue; }
        var item = ModEntry { name: StrSpan {mods.names.len,0} };
        wasm.clear();
        if is_dir(dir) {
            if !mod_manifest(mods,item,dir) {
                write_stderr(str("invalid mod.json in ",dir,"\n")); return false;
            }
            if !read_file(str(dir,"/mod.wasm"),wasm) { write_stderr(str("cannot read ",dir,"/mod.wasm\n")); return false; }
        } else {
            // A bare module, as built by examples/rust-guest, is an
            // explicit opt-in to both input capabilities.
            item.input = true;
            item.observe = true;
            mods.names.append(dir);
            if !read_file(dir,wasm) { write_stderr(str("cannot read mod ",dir,"\n")); return false; }
        }
        item.name.len = mods.names.len-item.name.start;
        let slot = mods.entries.len;
        if slot == 1 && (!env("PEN_MOD_PIPES",mods.pipes) || mods.pipes.len == 0) {
            write_stderr("multiple mods require the development launcher\n"); return false;
        }
        let loaded = if slot == 0 { mod_load(mods.primary,m,vm,wasm,mods.err) }
                     else { mod_exchange(mods,slot,wasm,true) };
        let name = mods.names[item.name.start..];
        if !loaded { write_stderr(str("cannot load mod ",name,": ",mods.err,"\n")); return false; }
        write_stderr(str("mod ",name," loaded, may ",if item.observe { "observe" } else { "" },
                         if item.observe && item.input { " and " } else { "" },if item.input { "input" } else { "" },"\n"));
        mods.entries.push(item);
    }
    return true;
}

fn mod_granted(may_add: bool, a: const f32[:], err: u8[>..]&) -> bool {
    if a.len < 2 || a[0] != 1.0 { err.append("invalid mod protocol"); return false; }
    let count,ok = whole_nonneg(a[1]);
    if !ok || count > MOD_MAX_EVENTS || a.len != 2+count*EVENT_FLOATS {
        err.append("invalid mod event count or length"); return false;
    }
    if count > 0 && !may_add { err.append("no input capability"); return false; }
    for i in count {
        let start = 2+i*EVENT_FLOATS;
        let event = a[start..start+EVENT_FLOATS];
        for v in event {
            if !is_finite_f32(v) { err.append("nonfinite mod event"); return false; }
        }
        let tag,whole = whole_nonneg(event[0]);
        if !whole || !((tag >= EV_KEY_DOWN && tag <= EV_WHEEL) || tag == EV_CONSOLE) {
            err.append("event reserved for the host"); return false;
        }
        let _,valid = whole_nonneg(event[1]);
        if tag <= EV_POINTER_UP && !valid { err.append("invalid key or button"); return false; }
    }
    return true;
}

fn mods_frame(mods: Mods&, m: const WasmModule&, vm: WasmVm&, input: f32[>..]&) {
    if mods.entries.len == 0 { return; }
    let count = input[3] as i64;
    let end = FRAME_HEADER_FLOATS+count*EVENT_FLOATS;
    mods.added.clear();
    for i in mods.entries.len {
        let item = mods.entries[i];
        if item.stopped { continue; }
        mods.request.clear();
        mods.request.push(1.0);
        mods.request.push(mods.tick as f32);
        mods.request.append(input[..3]);
        mods.request.push(if item.observe { input[3] } else { 0.0 });
        if item.observe { mods.request.append(input[FRAME_HEADER_FLOATS..end]); }
        mods.err.clear();
        let ok = if i == 0 { mod_invoke(mods.primary,m,vm,mods.request,mods.answer,mods.err) }
                 else { mod_exchange(mods,i,bytes_of(mods.request[..]),false) };
        if !ok || !mod_granted(item.input,mods.answer,mods.err) {
            mods.entries[i].stopped = true;
            let name = mods.names[item.name.start..item.name.start+item.name.len];
            write_stderr(str("mod ",name," stopped: ",mods.err,"\n"));
        } else { mods.added.append(mods.answer[2..]); }
    }
    mods.tick += 1;
    let n = mods.added.len/EVENT_FLOATS;
    if n == 0 { return; }
    if count+n > MAX_EVENTS { write_stderr("mods: splicing events exceeds MAX_EVENTS\n"); return; }
    var tail: f32[>..] = [];
    tail.append(input[end..]);
    input.resize(end,0.0);
    input.append(mods.added);
    input.append(tail);
    input[3] = (count+n) as f32;
}
