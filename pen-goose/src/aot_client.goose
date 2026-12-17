// The compiler runs outside the game loop. Each guest has its own request
// pipe. Replies share stdin with the device so a pending guest response
// must be consumed before collecting a submission or uploading assets.
import std;
import binary;
import os;
import aot_wire;
import trace_module;
import system_trace;
import session_state;
import asset_cache;
import sha256;
import wasm_dec;
import aot_symbols;
import wasm_symbols;
import wasm_vm;
import window_wire;

// wtime's active-call allocator looks up wtime:allocate. Export the exact
// same function under that name in a private input to wtime-aot. Preserve
// all unrelated sections, including guest ABI and debugging information.
fn aot_module(wasm: const u8[:], m: const WasmModule&, out: u8[>..]&) -> bool {
    let name = "wtime:allocate";
    let allocator = arena_allocator(m);
    if allocator < 0 { return false; }
    if mod_find_export(m,name,0) == allocator { out.append(wasm); return true; }
    var r = Rdr { pos: 8, end: wasm.len, bad: false };
    while r.pos < r.end {
        let start = r.pos;
        let section = r_u8(wasm,r);
        let size = r_uleb(wasm,r);
        if r.bad || size > (r.end-r.pos) as! u64 { return false; }
        let end = r.pos+(size as! i64);
        if section == 7 {
            let count = r_uleb(wasm,r);
            if r.bad || r.pos > end || count > (end-r.pos) as u64 { return false; }
            // Preserve any exports added by the private debug pass. Only
            // replace the allocator alias, even if a game already used it.
            var entries: u8[>..] = [];
            var total: i64 = 1;
            r.end = end;
            for _ in count as! i64 {
                let at = r.pos;
                let n = r_uleb(wasm,r);
                if r.bad || n > (end-r.pos) as u64 { return false; }
                let key = wasm[r.pos..r.pos+(n as! i64)];
                r.pos += n as! i64;
                let _ = r_u8(wasm,r);
                let _ = r_uleb(wasm,r);
                if r.bad { return false; }
                if key == name { continue; }
                entries.append(wasm[at..r.pos]);
                total += 1;
            }
            if r.pos != end { return false; }
            format_uleb(entries,name.len);
            entries.append(name);
            entries.push(0);
            format_uleb(entries,allocator);
            var prefix: u8[>..] = [];
            format_uleb(prefix,total);
            out.append(wasm[..start+1]);
            format_uleb(out,prefix.len+entries.len);
            out.append(prefix);
            out.append(entries);
            out.append(wasm[end..]);
            return true;
        }
        r.pos = end;
    }
    return false;
}

// Ask the idle slot to hash the exact file its compiler or loader will
// consume. Keep each digest bound to its input, even if a cache entry
// gets copied over a different key.
fn aot_digest(c: PenSession&, name: const u8[:], key: const u8[:], digest: u8[>..]&) -> bool {
    var hash: u8[>..] = [];
    if !write_file(c.aot_pipe,str("hash ",name,"\n")) || !read_exact(hash,64) || hash[0] == ' ' {
        return false;
    }
    hash.append(key);
    let sum = sha256_bytes(hash);
    append_sha256_hex(digest,sum);
    return true;
}

fn aot_cached(c: PenSession&, dir: const u8[:]) -> bool {
    var compiler: u8[>..] = [];
    var key: u8[>..] = [];
    var base: u8[>..] = [];
    if !platform_cache_root(base) || !write_file(c.aot_pipe,"identity 0\n") ||
       !read_exact(compiler,64) || compiler[0] == ' ' ||
       !aot_digest(c,"game.wasm",compiler,key) { return false; }
    format(c.aot_entry,base,"/wasm/guest-v1/",key);
    // Copy before verifying. Replacing a shared entry cannot change the
    // file we checked or disturb a worker that already mapped it.
    var library: u8[>..] = [];
    if !read_file(c.aot_entry,library) || library.len <= 64 { return false; }
    let end = library.len-64;
    var check: u8[>..] = [];
    return write_file_atomic(str(dir,"/",c.aot_slot,"/guest.so"),library[..end]) &&
           aot_digest(c,"guest.so",c.aot_entry,check) && check[..] == library[end..];
}

// Only development launchers offer workers. Keep access to the process
// environment out of the embeddable session's Wasm decoder.
fn offered_worker(slot: i64) -> i64 {
    var worker: u8[>..] = [];
    if slot > 0 && env("PEN_GUEST_AOT",worker) && worker.len != 0 { return slot; }
    return 0;
}

// The CLI can start its workers after reading the guest metadata.
// Its environment still holds the path it received before that request.
fn guest_directory(dir: u8[>..]&) -> bool {
    return (env("PEN_GUEST_AOT",dir) || env("PEN_GUEST_OFFER",dir)) && dir.len != 0;
}

fn aot_stage(c: PenSession&, wasm: const u8[:], m: const WasmModule&, err: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !guest_directory(dir) {
        err.append("build the guest worker or use an --aot package");
        return false;
    }
    if !game_exchange_import(m) {
        err.append("invalid_abi: expected numeric game exchange imports"); return false;
    }
    c.aot_pipe.clear();
    format(c.aot_pipe,dir,"/",c.aot_slot,"/requests");
    c.aot_entry.clear();
    let stamp = str(dir,"/module.sha256");
    if file_exists(stamp) {
        if trace_metered(c) {
            err.append("allocation tracing needs a development build of the guest");
            return false;
        }
        var digest: u8[>..] = [];
        var expected: u8[>..] = [];
        let sha = sha256_bytes(wasm);
        append_sha256_hex(digest,sha);
        if !read_file(stamp,expected) || digest[..] != expected[..] {
            err.append("packaged AOT library does not match game.wasm");
            return false;
        }
        c.aot_fresh = false;
        return true;
    }
    var module_bytes: u8[>..] = [];
    var mapped: u8[>..] = [];
    let debug = debug_module(wasm,m,mapped);
    if !aot_module(if debug { mapped[..] } else { wasm },m,module_bytes) {
        err.append("invalid_abi: cannot bind guest allocator"); return false;
    }
    var traced: u8[>..] = [];
    if trace_metered(c) {
        if !trace_module(module_bytes,m,traced,if debug { AOT_DEBUG_GLOBALS } else { 0 }) {
            err.append("system tracing needs a guest with squid:allocation and unused trace counter names");
            return false;
        }
    }
    let staged = if traced.len > 0 { traced[..] } else { module_bytes[..] };
    if !write_file(str(dir,"/",c.aot_slot,"/game.wasm"),staged) {
        err.append("cannot stage Wasm for wtime-aot"); return false;
    }
    // Tiny guests (including the Rust example) compile faster than the
    // cost of identifying the native toolchain and verifying a cache hit.
    c.aot_fresh = !(c.aot_cache && staged.len >= 128*1024 && aot_cached(c,dir));
    return true;
}

fn aot_ack(c: PenSession&) -> bool {
    c.raw_resp.clear();
    if !read_exact(c.aot_bytes,4) { c.err.append("guest worker disconnected"); return false; }
    if binary::u32le(c.aot_bytes,0) != 0 { c.err.append("guest worker failed"); return false; }
    return true;
}

fn aot_reply(c: PenSession&, m: const WasmModule&, vm: WasmVm&, response: f32[>..]&,
             stop: bool, begin: bool, err: u8[>..]&) -> bool {
    response.clear();
    if !read_exact(c.aot_bytes,4) { err.append("guest worker disconnected"); return false; }
    var size = binary::u32le(c.aot_bytes,0);
    while size == AOT_RESUMED || size == AOT_YIELDED {
        if !trace_metered(c) || !read_exact(c.aot_bytes,16) {
            err.append("invalid guest trace counts"); return false;
        }
        vm.trace_bytes = binary::u64le(c.aot_bytes,0) as! i64;
        vm.trace_allocations = binary::u64le(c.aot_bytes,8) as! i64;
        if size == AOT_RESUMED && begin && c.trace_stack.len != 0 { system_resume(c,vm); }
        if !read_exact(c.aot_bytes,4) { err.append("guest worker disconnected"); return false; }
        size = binary::u32le(c.aot_bytes,0);
    }
    if size == AOT_UNSUPPORTED_CPU {
        if !read_exact(c.aot_bytes,4) || binary::u32le(c.aot_bytes,0) != AOT_FAILED {
            err.append("invalid guest worker CPU reply"); return false;
        }
        err.append("this game requires CPU features unavailable on this machine. Rebuild with a compatible --cpu preset");
        return false;
    }
    if size == AOT_DEADLINE {
        c.timed_out = true;
        err.append("execution deadline exceeded");
        return false;
    }
    if size == AOT_BACKTRACE {
        if !read_exact(c.aot_bytes,8) { err.append("truncated guest backtrace"); return false; }
        let site = binary::u32le(c.aot_bytes,0);
        let count = binary::u32le(c.aot_bytes,4) as i64;
        if count > AOT_FRAME_COUNT+1 || !read_exact(c.aot_bytes,count*8+4) ||
           binary::u32le(c.aot_bytes,count*8) != AOT_FAILED {
            err.append("invalid guest backtrace"); return false;
        }
        err.append("guest worker failed");
        describe_trap(err,m,site);
        if !debug_eligible(m) { return false; }
        var frames: GuestSite[>..] = [];
        for i in count {
            let function = binary::u32le(c.aot_bytes,i*8) as i64;
            let offset = binary::u32le(c.aot_bytes,i*8+4) as i64;
            if function < m.funcs.len { frames.push(GuestSite {function,offset}); }
        }
        guest_backtrace(err,m,frames);
        return false;
    }
    if size == AOT_TRAP_SITE {
        // Consume the entire failure, including the launcher status, so a
        // rejected live replacement cannot poison the next device reply.
        if !read_exact(c.aot_bytes,8) || binary::u32le(c.aot_bytes,4) != AOT_FAILED {
            err.append("invalid guest worker trap reply"); return false;
        }
        err.append("guest worker failed");
        describe_trap(err,m,binary::u32le(c.aot_bytes,0));
        return false;
    }
    if size == AOT_FAILED {
        if stop { err.append("guest cleanup failed: "); }
        err.append("guest worker failed");
        return false;
    }
    let n = size as i64;
    if stop && n == 0 { return true; }
    if stop || n == 0 || 4+n*4 > MAX_MEM_PAGES*65536 {
        err.append("invalid_abi: invalid guest worker reply"); return false;
    }
    // Read the body straight into a Goose array image. Its ULEB prefix
    // counts bytes, while the worker's u32 header counts f32 lanes.
    c.aot_bytes.clear();
    format_uleb(c.aot_bytes,n*4);
    if !read_until_size(c.aot_bytes,c.aot_bytes.len+n*4) {
        err.append("guest worker disconnected"); return false;
    }
    let lanes,valid = from_bytes<f32[]>(c.aot_bytes);
    if !valid { err.append("invalid guest array"); return false; }
    response.append(lanes);
    return true;
}

// Ask the idle slot to reuse the other slot's compiled module. Its new
// guest still has independent memory, globals and invocation state.
fn aot_copy_module(c: PenSession&) -> bool {
    if c.aot_slot == 0 { return true; }
    var dir: u8[>..] = [];
    if !guest_directory(dir) { return false; }
    c.aot_pipe.clear();
    format(c.aot_pipe,dir,"/",c.aot_slot,"/requests");
    if !write_file(c.aot_pipe,"copy 0\n") || !aot_ack(c) { return false; }
    c.aot_fresh = false;
    return true;
}

// Compile once without opening an instance. A benchmark times this load
// separately and reuses the result for every fresh session.
fn aot_compile(c: PenSession&, wasm: const u8[:], m: const WasmModule&) -> bool {
    return aot_compile_target(c,wasm,m,"","0");
}

fn aot_compile_target(c: PenSession&, wasm: const u8[:], m: const WasmModule&, cpu: const u8[:], backend: const u8[:]) -> bool {
    if !aot_stage(c,wasm,m,c.err) { return false; }
    return aot_build(c,cpu,backend);
}

fn aot_build(c: PenSession&, cpu: const u8[:], backend: const u8[:]) -> bool {
    if !c.aot_fresh { return true; }
    if !write_file(c.aot_pipe,str("build ",backend," ",cpu,"\n")) || !aot_ack(c) {
        c.err.append(" guest compilation failed"); return false;
    }
    c.aot_fresh = false;
    return true;
}

fn aot_open(c: PenSession&, m: const WasmModule&, reset: i64, finish: i64,
            digest: u8[>..]&, vm: WasmVm&, err: u8[>..]&) -> bool {
    var flags = c.turn_seconds << 8;
    if m.abi_kind == ABI_SQUID { flags |= AOT_SQUID; }
    if c.systems.active { flags |= AOT_SYSTEMS; }
    if trace_metered(c) { flags |= AOT_METERED; }
    if guest_trap_sites(m) { flags |= AOT_TRAPS; }
    if m.abi_version == 3 { flags |= AOT_OWNERSHIP; }
    if finish >= 0 { flags |= AOT_FINISH; }
    if reset >= 0 {
        if mod_find_export(m,"pen:reset",0) == reset { flags |= AOT_PEN_RESET; }
        else { flags |= AOT_RESET; }
    }
    let publish = c.aot_fresh && c.aot_entry.len > 0;
    if !aot_build(c,"","0") { return false; }
    if publish { let _ = aot_digest(c,"guest.so",c.aot_entry,digest); }
    if !write_file(c.aot_pipe,str("reuse ",flags,"\n")) {
        err.append("cannot start guest worker"); return false;
    }
    return aot_receive(c,m,vm,false,false);
}

// Publish only after the guest's first exchange passed the protocol checks.
fn aot_publish(c: PenSession&, digest: const u8[:]) {
    var dir: u8[>..] = [];
    var library: u8[>..] = [];
    if guest_directory(dir) && read_file(str(dir,"/",c.aot_slot,"/guest.so"),library) {
        library.append(digest);
        let _ = write_file_atomic(c.aot_entry,library);
    }
}

fn aot_exchange(c: PenSession&, m: const WasmModule&, vm: WasmVm&, request: const f32[:], stop: bool) -> bool {
    return aot_send(c,request) && aot_receive(c,m,vm,stop,true);
}

// A single request can overlap in-memory GPU work. Its reply must be
// read before any upload, including a flush halfway through an asset.
struct AotFrame {
    session: PenSession&,
    code: WasmModule&,
    vm: WasmVm&,
    timed: bool,
    start: i64 = 0,
    waiting: bool = true,
    ready: bool = false,
}

fn aot_dispatch(frame: AotFrame&) -> bool {
    if frame.timed { frame.start = clock_ns(); }
    if !aot_send(frame.session,frame.session.req_buf) { return false; }
    frame.session.queued_frame = true;
    return true;
}

fn aot_drain(frame: AotFrame?) -> bool {
    guard frame else { return true; }
    if frame.waiting {
        frame.waiting = false;
        let received = aot_receive(frame.session,frame.code,frame.vm,false,true);
        frame.ready = received;
        if frame.start != 0 { frame.session.queued_ns = clock_ns()-frame.start; }
    }
    return frame.ready;
}

fn aot_send(c: PenSession&, request: const f32[:]) -> bool {
    c.aot_bytes.clear();
    binary::write_u32le(c.aot_bytes,request.len as! u32);
    c.aot_bytes.append(bytes_of(request));
    if !write_file(c.aot_pipe,c.aot_bytes) { c.err.append("guest worker write failed"); return false; }
    return true;
}

// Markers suspend the same invocation as ordinary guest responses.
// Acknowledge them with an empty array, never a simulation command.
fn aot_receive(c: PenSession&, m: const WasmModule&, vm: WasmVm&, stop: bool, begin: bool) -> bool {
    var starting = begin;
    loop {
        if !aot_reply(c,m,vm,c.raw_resp,stop,starting,c.err) { break; }
        if !c.systems.active { return true; }
        let now = clock_ns();
        if c.raw_resp.len == 0 || c.raw_resp[0] != SYSTEM_MAGIC {
            if system_finish(c,vm,now,false) { return true; }
        } else if system_marker(c,vm,now) {
            starting = c.raw_resp[1] == 1.0;
            if starting && !trace_metered(c) { system_resume(c,vm); }
            if !write_file(c.aot_pipe,bytes_of([0 as u32])) {
                c.err.append("guest trace acknowledgement failed"); break;
            }
            continue;
        }
        // Leave the worker slot ready for a replacement after a bad marker.
        var discard: u8[>..] = [];
        if write_file(c.aot_pipe,bytes_of([AOT_CANCEL])) {
            let _ = aot_reply(c,m,vm,c.raw_resp,true,false,discard);
        }
        break;
    }
    if c.systems.active { let _ = system_finish(c,vm,clock_ns(),true); }
    return false;
}
