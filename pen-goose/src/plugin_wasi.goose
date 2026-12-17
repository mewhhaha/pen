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
const WASI_NETWORK: i64 = 5;
// Discriminants of wasi:sockets/network.error-code.
const WASI_NET_DENIED: u8 = 1;
const WASI_RESOLVE_FAILED: u8 = 20;
struct WasiHandle {
    kind: i64,
    wake: i64,
    parent: i64 = -1,
    subscriptions: i64 = 0,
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

fn wasi_allocate(kind: i64, wake: i64, parent: i64) -> i64 {
    let record = WasiHandle { kind, wake, parent };
    var slot = wasi.handles.len;
    if wasi.free.len != 0 {
        slot = wasi.free[wasi.free.len-1];
        wasi.free.resize(wasi.free.len-1,0);
        wasi.handles[slot] = record;
    } else {
        if slot >= 65536 { return -1; }
        wasi.handles.push(record);
    }
    if parent >= 0 { wasi.handles[parent].subscriptions += 1; }
    return slot;
}

fn wasi_release(slot: i64) -> bool {
    if slot < 0 || wasi.handles[slot].subscriptions != 0 { return false; }
    let parent = wasi.handles[slot].parent;
    if parent >= 0 { wasi.handles[parent].subscriptions -= 1; }
    wasi.handles[slot].kind = 0;
    wasi.free.push(slot);
    return true;
}

fn wasi_handle(vm: WasmVm&, kind: i64, wake: i64 = 0, parent: i64 = -1) -> bool {
    let slot = wasi_allocate(kind,wake,parent);
    if slot < 0 { return false; }
    vm_push(vm,(slot+1) as u64);
    return true;
}

fn wasi_index(id: u64) -> i64 {
    let i = (u32v(id) as i64)-1;
    if i < 0 || i >= wasi.handles.len || wasi.handles[i].kind == 0 { return -1; }
    return i;
}

fn wasi_line(line: u8[>..]&, bytes: const u8[:]) {
    // A newline in this write completes a line before the log limit
    // can split it. Only an unterminated tail needs the size check.
    var last: i64 = bytes.len;
    while last > 0 && bytes[last-1] != '\n' { last -= 1; }
    for b,i in bytes {
        if b != '\n' { line.push(b); }
        if b == '\n' || (i >= last && line.len >= LOG_LINE) {
            var end = line.len;
            while end > 0 && line[end-1] == '\r' { end -= 1; }
            // Match the native log's lossy UTF-8 conversion after
            // assembling the line. A character can span two writes.
            var message: u8[>..] = [];
            each_utf8(line[..end]) { push_utf8(message,it); }
            write_stderr(message);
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
           (!input && name == "[method]output-stream.subscribe") { return wasi_handle(vm,WASI_POLL,0,slot); }
        if (input && (name == "[resource-drop]input-stream" || name == "input-stream_drop")) ||
           (!input && (name == "[resource-drop]output-stream" || name == "output-stream_drop")) {
            return wasi_release(slot);
        }
        return false;
    }
    let at = u32v(a[a.len-1]) as i64;
    if at+12 > vm.mem.len { return false; }
    if input {
        if a.len != 3 { return false; }
        let skip = name == "[method]input-stream.skip" || name == "[method]input-stream.blocking-skip";
        if !skip && name != "[method]input-stream.read" && name != "[method]input-stream.blocking-read" { return false; }
        if skip && at+16 > vm.mem.len { return false; }
        // The u64 result of skip has stricter alignment than a byte list.
        vm.mem[at] = 1;
        vm.mem[at+(if skip { 8 } else { 4 })] = 1; // err(stream-error.closed)
        return true;
    }
    if a.len == 4 && (name == "[method]output-stream.splice" || name == "[method]output-stream.blocking-splice") {
        let source = wasi_index(a[1]);
        if source < 0 || wasi.handles[source].kind != WASI_IN || at+16 > vm.mem.len { return false; }
        // A zero-length splice succeeds without reading the closed input.
        if a[2] == 0 { vm.mem[at] = 0; mem_w64(vm.mem,at+8,0); }
        else { vm.mem[at] = 1; vm.mem[at+8] = 1; }
        return true;
    }
    if a.len == 2 && name == "[method]output-stream.check-write" && at+16 <= vm.mem.len {
        mem_w64(vm.mem,at+8,LOG_LINE as u64);
    } else if a.len == 4 && (name == "[method]output-stream.write" || name == "[method]output-stream.blocking-write-and-flush") {
        if name == "[method]output-stream.blocking-write-and-flush" && u32v(a[2]) > 4096 { return false; }
        let start = u32v(a[1]) as i64;
        let end = start+(u32v(a[2]) as i64);
        if end > vm.mem.len { return false; }
        if stream == WASI_OUT { wasi_line(wasi.output,vm.mem[start..end]); }
        else { wasi_line(wasi.error,vm.mem[start..end]); }
    } else if a.len == 3 && (name == "[method]output-stream.write-zeroes" ||
                            name == "[method]output-stream.blocking-write-zeroes-and-flush") {
        if a[1] > LOG_LINE as u64 || (name != "[method]output-stream.write-zeroes" && a[1] > 4096) { return false; }
        var zeros: u8[>..] = [];
        zeros.resize(a[1] as i64,0);
        if stream == WASI_OUT { wasi_line(wasi.output,zeros); }
        else { wasi_line(wasi.error,zeros); }
    } else if a.len != 2 || (name != "[method]output-stream.flush" && name != "[method]output-stream.blocking-flush") {
        return false;
    }
    vm.mem[at] = 0;
    return true;
}

fn wasi_wait(deadline: i64, target: i64) -> bool {
    loop {
        let now = clock_ns();
        if deadline > 0 && now >= deadline {
            write_stderr("plugin: execution deadline exceeded\n");
            return false;
        }
        if target <= now { return true; }
        let end = if deadline > 0 { min(target,deadline) } else { target };
        sleep_ms(min((end-now-1)/1000000+1,1000));
    }
}

fn wasi_poll(vm: WasmVm&, m: const WasmModule&, name: const u8[:], a: const u64[:]) -> bool {
    if a.len == 1 {
        let slot = wasi_index(a[0]);
        if slot < 0 || wasi.handles[slot].kind != WASI_POLL { return false; }
        let wake = wasi.handles[slot].wake;
        if name == "[method]pollable.block" { return wasi_wait(vm.deadline_ns,wake); }
        if name == "[method]pollable.ready" {
            vm_push(vm,if wake <= clock_ns() { 1 } else { 0 });
            return true;
        }
        if name == "[resource-drop]pollable" || name == "pollable_drop" {
            return wasi_release(slot);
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
    if !wasi_wait(vm.deadline_ns,first) { return false; }
    let now = clock_ns();
    var ready: u8[>..] = [];
    for time,i in wake {
        if time <= now { binary::write_u32le(ready,i as u32); }
    }
    return return_bytes(vm,m,at,ready,4);
}

// As in the restricted compiler context, a network resource carries
// no permissions. No socket or name lookup reaches the OS.
fn wasi_network(vm: WasmVm&, iface: const u8[:], name: const u8[:], a: const u64[:], encoding: u8) -> bool {
    if iface == "wasi:sockets/instance-network" && name == "instance-network" && a.len == 0 {
        return wasi_handle(vm,WASI_NETWORK);
    }
    if iface == "wasi:sockets/network" && a.len == 1 &&
       (name == "[resource-drop]network" || name == "network_drop") {
        let slot = wasi_index(a[0]);
        return slot >= 0 && wasi.handles[slot].kind == WASI_NETWORK && wasi_release(slot);
    }
    var code = WASI_NET_DENIED;
    if (iface == "wasi:sockets/tcp-create-socket" && name == "create-tcp-socket") ||
       (iface == "wasi:sockets/udp-create-socket" && name == "create-udp-socket") {
        if a.len != 2 || u32v(a[0]) > 1 { return false; }
    } else if iface == "wasi:sockets/ip-name-lookup" && name == "resolve-addresses" && a.len == 4 {
        let slot = wasi_index(a[0]);
        if slot < 0 || wasi.handles[slot].kind != WASI_NETWORK { return false; }
        let _,valid = read_string(vm.mem,u32v(a[1]) as i64,u32v(a[2]) as i64,encoding);
        if !valid { return false; }
        code = WASI_RESOLVE_FAILED;
    } else { return false; }
    // result<own<resource>, error-code> has a four-byte aligned payload.
    let at = u32v(a[a.len-1]) as i64;
    if at%4 != 0 || at+8 > vm.mem.len { return false; }
    vm.mem[at] = 1;
    vm.mem[at+4] = code;
    return true;
}

fn wasi_import(vm: WasmVm&, m: const WasmModule&, ns: const u8[:], name: const u8[:], a: const u64[:], encoding: u8) -> bool {
    var end: i64 = 0;
    while end < ns.len && ns[end] != '@' { end += 1; }
    if !starts_with(ns[end..],"@0.2.") { return false; }
    let iface = ns[..end];
    if starts_with(iface,"wasi:sockets/") { return wasi_network(vm,iface,name,a,encoding); }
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
    // WASI libc enumerates preopens even for a failed file lookup.
    // Only the Pen files interface carries checkout grants.
    if at+8 <= vm.mem.len && ((iface == "wasi:cli/environment" &&
       (name == "get-environment" || name == "get-arguments")) ||
       (iface == "wasi:filesystem/preopens" && name == "get-directories")) {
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
