// WASI Preview 2 calls available to compiler, test and codegen reactors.
// No inherited environment, input, filesystem or process access. Both
// output streams feed the log, never the launcher's binary control pipe.
import os;
import std;
import binary;
import wasm_vm;
import wasm_dec;
import plugin_abi;

const LOG_LINE: i64 = 65536;
const WASI_IN: i64 = 1;
const WASI_OUT: i64 = 2;
const WASI_ERR: i64 = 3;
const WASI_POLL: i64 = 4;
struct WasiHandle {
    kind: i64,
    wake: i64,
}
root struct PluginWasi {
    handles: WasiHandle[>..] = [],
    free: i64[>..] = [],
    output: u8[>..] = [],
    error: u8[>..] = [],
    seed1: u64 = 0,
    seed2: u64 = 0,
    seeded: bool = false,
}
var wasi = PluginWasi {};

fn reset_wasi() {
    wasi.handles.clear();
    wasi.free.clear();
    wasi.output.clear();
    wasi.error.clear();
    wasi.seeded = false;
}

fn wasi_handle(vm: WasmVm&, kind: i64, wake: i64 = 0) -> bool {
    let record = WasiHandle { kind: kind, wake: wake };
    var slot = wasi.handles.len;
    if wasi.free.len != 0 {
        slot = wasi.free[wasi.free.len-1];
        wasi.free.resize(wasi.free.len-1,0);
        wasi.handles[slot] = record;
    } else {
        if slot >= 65536 { return false; }
        wasi.handles.push(record);
    }
    vm_push(vm,(slot+1) as u64);
    return true;
}

fn wasi_index(id: u64) -> i64 {
    let i = (u32v(id) as i64)-1;
    if i < 0 || i >= wasi.handles.len || wasi.handles[i].kind == 0 { return -1; }
    return i;
}

fn wasi_line(line: u8[>..]&, bytes: const u8[:]) {
    for b in bytes {
        if b != '\n' { line.push(b); }
        if b == '\n' || line.len == LOG_LINE {
            var end = line.len;
            while end > 0 && line[end-1] == '\r' { end -= 1; }
            write_stderr(line[..end]);
            write_stderr("\n");
            line.clear();
        }
    }
}

fn wasi_stream(vm: WasmVm&, name: const u8[:], a: const u64[:]) -> bool {
    if a.len == 0 { return false; }
    let slot = wasi_index(a[0]);
    if slot < 0 { return false; }
    let stream = wasi.handles[slot].kind;
    let input = stream == WASI_IN;
    if !input && stream != WASI_OUT && stream != WASI_ERR { return false; }
    if a.len == 1 {
        if (input && name == "[method]input-stream.subscribe") ||
           (!input && name == "[method]output-stream.subscribe") { return wasi_handle(vm,WASI_POLL); }
        if (input && (name == "[resource-drop]input-stream" || name == "input-stream_drop")) ||
           (!input && (name == "[resource-drop]output-stream" || name == "output-stream_drop")) {
            wasi.handles[slot].kind = 0;
            wasi.free.push(slot);
            return true;
        }
        return false;
    }
    let at = u32v(a[a.len-1]) as i64;
    if at+12 > vm.mem.len { return false; }
    if input {
        if a.len != 3 || (name != "[method]input-stream.read" && name != "[method]input-stream.blocking-read") { return false; }
        vm.mem[at] = 1;
        vm.mem[at+4] = 1; // err(stream-error.closed)
        return true;
    }
    if a.len == 2 && name == "[method]output-stream.check-write" && at+16 <= vm.mem.len {
        mem_w64(vm.mem,at+8,LOG_LINE as u64);
    } else if a.len == 4 && (name == "[method]output-stream.write" || name == "[method]output-stream.blocking-write-and-flush") {
        let start = u32v(a[1]) as i64;
        let end = start+(u32v(a[2]) as i64);
        if end > vm.mem.len { return false; }
        if stream == WASI_OUT { wasi_line(wasi.output,vm.mem[start..end]); }
        else { wasi_line(wasi.error,vm.mem[start..end]); }
    } else if a.len != 2 || (name != "[method]output-stream.flush" && name != "[method]output-stream.blocking-flush") {
        return false;
    }
    vm.mem[at] = 0;
    return true;
}

fn wasi_wait(vm: const WasmVm&, target: i64) -> bool {
    loop {
        let now = clock_ns();
        if vm.deadline_ns > 0 && now >= vm.deadline_ns {
            write_stderr("plugin: execution deadline exceeded\n");
            return false;
        }
        if target <= now { return true; }
        let end = if vm.deadline_ns > 0 { min(target,vm.deadline_ns) } else { target };
        sleep_ms(min((end-now-1)/1000000+1,1000));
    }
}

fn wasi_poll(vm: WasmVm&, m: const WasmModule&, name: const u8[:], a: const u64[:]) -> bool {
    if a.len == 1 {
        let slot = wasi_index(a[0]);
        if slot < 0 || wasi.handles[slot].kind != WASI_POLL { return false; }
        let wake = wasi.handles[slot].wake;
        if name == "[method]pollable.block" { return wasi_wait(vm,wake); }
        if name == "[method]pollable.ready" {
            vm_push(vm,if wake <= clock_ns() { 1 } else { 0 });
            return true;
        }
        if name == "[resource-drop]pollable" || name == "pollable_drop" {
            wasi.handles[slot].kind = 0;
            wasi.free.push(slot);
            return true;
        }
    }
    if name != "poll" || a.len != 3 { return false; }
    let p = u32v(a[0]) as i64;
    let n = u32v(a[1]) as i64;
    let at = u32v(a[2]) as i64;
    if n == 0 || n > 65536 || p+4*n > vm.mem.len || at+8 > vm.mem.len { return false; }
    var first: i64 = 9223372036854775807;
    var wake: i64[>..] = [];
    for i in n {
        let slot = wasi_index(mem_r32(vm.mem,p+4*i) as u64);
        if slot < 0 || wasi.handles[slot].kind != WASI_POLL { return false; }
        first = min(first,wasi.handles[slot].wake);
        wake.push(wasi.handles[slot].wake);
    }
    if !wasi_wait(vm,first) { return false; }
    let now = clock_ns();
    var ready: u8[>..] = [];
    for time,i in wake {
        if time <= now { binary::write_u32le(ready,i as u32); }
    }
    return return_bytes(vm,m,at,ready,4);
}

fn wasi_import(vm: WasmVm&, m: const WasmModule&, ns: const u8[:], name: const u8[:], a: const u64[:]) -> bool {
    var end: i64 = 0;
    while end < ns.len && ns[end] != '@' { end += 1; }
    if !starts_with(ns[end..],"@0.2.") { return false; }
    let iface = ns[..end];
    if iface == "wasi:io/streams" { return wasi_stream(vm,name,a); }
    if iface == "wasi:io/poll" { return wasi_poll(vm,m,name,a); }
    if a.len == 0 {
        if iface == "wasi:cli/stdin" && name == "get-stdin" { return wasi_handle(vm,WASI_IN); }
        if iface == "wasi:cli/stdout" && name == "get-stdout" { return wasi_handle(vm,WASI_OUT); }
        if iface == "wasi:cli/stderr" && name == "get-stderr" { return wasi_handle(vm,WASI_ERR); }
    }
    if iface == "wasi:clocks/monotonic-clock" {
        if name == "now" && a.len == 0 { vm_push(vm,clock_ns() as u64); return true; }
        if name == "resolution" && a.len == 0 { vm_push(vm,1); return true; }
        if a.len == 1 && (name == "subscribe-duration" || name == "subscribe-instant") {
            let from: i64 = if name == "subscribe-duration" { clock_ns() } else { 0 };
            let limit: i64 = 9223372036854775807-from;
            return wasi_handle(vm,WASI_POLL,from+(min(a[0],limit as u64) as i64));
        }
    }
    if iface == "wasi:random/random" || iface == "wasi:random/insecure" {
        let secure = iface == "wasi:random/random";
        let scalar = if secure { "get-random-u64" } else { "get-insecure-random-u64" };
        let list = if secure { "get-random-bytes" } else { "get-insecure-random-bytes" };
        if name == scalar && a.len == 0 {
            var word: u8[8] = [0;8];
            if !random_bytes(word) { return false; }
            vm_push(vm,binary::u64le(word,0));
            return true;
        }
        if name == list && a.len == 2 && a[0] <= 67108864 {
            let at = u32v(a[1]) as i64;
            if at+8 > vm.mem.len { return false; }
            var bytes: u8[>..] = [];
            bytes.resize(a[0] as i64,0);
            if bytes.len > 0 && !random_bytes(bytes) { return false; }
            return return_bytes(vm,m,at,bytes);
        }
        return false;
    }
    if a.len != 1 { return false; }
    let at = u32v(a[0]) as i64;
    if at+16 <= vm.mem.len {
        if iface == "wasi:clocks/wall-clock" && (name == "now" || name == "resolution") {
            let stamp: i64 = if name == "now" { time_ns() } else { 1 };
            mem_w64(vm.mem,at,(stamp/1000000000) as u64);
            mem_w32(vm.mem,at+8,(stamp%1000000000) as u32);
            return true;
        }
        if iface == "wasi:random/insecure-seed" && name == "insecure-seed" {
            if !wasi.seeded {
                wasi.seed1 = random_seed();
                wasi.seed2 = random_seed();
                wasi.seeded = true;
            }
            mem_w64(vm.mem,at,wasi.seed1);
            mem_w64(vm.mem,at+8,wasi.seed2);
            return true;
        }
    }
    if iface == "wasi:cli/environment" && (name == "get-environment" || name == "get-arguments") && at+8 <= vm.mem.len {
        mem_w64(vm.mem,at,0);
        return true;
    }
    if at < vm.mem.len && ((iface == "wasi:cli/environment" && name == "initial-cwd") ||
       (iface == "wasi:cli/terminal-stdin" && name == "get-terminal-stdin") ||
       (iface == "wasi:cli/terminal-stdout" && name == "get-terminal-stdout") ||
       (iface == "wasi:cli/terminal-stderr" && name == "get-terminal-stderr")) {
        vm.mem[at] = 0;
        return true;
    }
    return false;
}
