// The compiler runs outside the game loop. Each guest has its own request
// pipe. Replies share stdin with the device because the player issues one
// synchronous request at a time and always consumes the complete reply.
import std;
import binary;
import os;
import aot_wire;
import session_state;
import asset_cache;
import sha256;
import wasm_dec;
import wasm_vm;
import window_wire;

// wtime's active-call allocator looks up wtime:allocate. Export the exact
// same function under that name in a private input to wtime-aot. Preserve
// all unrelated sections, including guest ABI and debugging information.
fn aot_module(wasm: const u8[:], m: const WasmModule&, out: u8[>..]&) -> bool {
    let name = "wtime:allocate";
    let allocator = if m.abi_kind == ABI_SQUID { mod_find_export(m,"squid:allocate",0) }
                    else { mod_find_export(m,"pen:allocate",0) };
    if allocator < 0 { return false; }
    for entry in m.exports {
        if mod_str(m,entry.name_span) == name {
            if entry.kind != 0 || entry.index != allocator { return false; }
            out.append(wasm);
            return true;
        }
    }
    var r = Rdr { pos: 8, end: wasm.len, bad: false };
    while r.pos < r.end {
        let start = r.pos;
        let section = r_u8(wasm,r);
        let size = r_uleb(wasm,r);
        if r.bad || size > (r.end-r.pos) as! u64 { return false; }
        let end = r.pos+(size as! i64);
        if section == 7 {
            let count = r_uleb(wasm,r);
            if r.bad || r.pos > end || count != m.exports.len as! u64 { return false; }
            var alias: u8[>..] = [];
            format_uleb(alias,name.len);
            alias.append(name);
            alias.push(0);
            format_uleb(alias,allocator);
            var prefix: u8[>..] = [];
            format_uleb(prefix,m.exports.len+1);
            out.append(wasm[..start+1]);
            format_uleb(out,prefix.len+end-r.pos+alias.len);
            out.append(prefix);
            out.append(wasm[r.pos..end]);
            out.append(alias);
            out.append(wasm[end..]);
            return true;
        }
        r.pos = end;
    }
    return false;
}

fn game_exchange_import(m: const WasmModule&) -> bool {
    if m.imports.len != 1 || m.num_import_funcs != 1 { return false; }
    let entry = m.imports[0];
    if entry.kind != 0 || entry.type_idx < 0 || entry.type_idx >= m.types.len { return false; }
    let module_name = mod_str(m,entry.mod_span);
    let name = mod_str(m,entry.name_span);
    let sig = m.types[entry.type_idx];
    if sig.res_len != 1 || m.type_pool[sig.res_start] != VT_I32 { return false; }
    if m.abi_kind == ABI_PEN_GUEST_1 {
        return module_name == "pen:guest/1" && name == "exchange" && sig.param_len == 1 &&
               m.type_pool[sig.param_start] == VT_I32;
    }
    return m.abi_kind == ABI_SQUID && module_name == "squid:host/1" && name == "call_array_f32_array_f32" &&
           sig.param_len == 2 && m.type_pool[sig.param_start] == VT_EXTERNREF && m.type_pool[sig.param_start+1] == VT_I32;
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

fn aot_stage(c: PenSession&, wasm: const u8[:], m: const WasmModule&, err: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !env("PEN_GUEST_AOT",dir) || dir.len == 0 {
        err.append("use the Linux pen launcher with --guest-aot built");
        return false;
    }
    if !game_exchange_import(m) {
        err.append("invalid_abi: expected one numeric game exchange import"); return false;
    }
    c.aot_pipe.clear();
    format(c.aot_pipe,dir,"/",c.aot_slot,"/requests");
    c.aot_entry.clear();
    let stamp = str(dir,"/module.sha256");
    if file_exists(stamp) {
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
    if !aot_module(wasm,m,module_bytes) {
        err.append("invalid_abi: cannot bind guest allocator"); return false;
    }
    if !write_file(str(dir,"/",c.aot_slot,"/game.wasm"),module_bytes) {
        err.append("cannot stage Wasm for wtime-aot"); return false;
    }
    // Tiny guests (including the Rust example) compile faster than the
    // cost of identifying the native toolchain and verifying a cache hit.
    c.aot_fresh = !(c.aot_cache && module_bytes.len >= 128*1024 && aot_cached(c,dir));
    return true;
}

fn aot_ack(c: PenSession&) -> bool {
    c.raw_resp.clear();
    if !read_exact(c.aot_bytes,4) { c.err.append("guest worker disconnected"); return false; }
    if binary::u32le(c.aot_bytes,0) != 0 { c.err.append("guest worker failed"); return false; }
    return true;
}

fn aot_reply(c: PenSession&, m: const WasmModule&, response: f32[>..]&, stop: bool, err: u8[>..]&) -> bool {
    response.clear();
    if !read_exact(c.aot_bytes,4) { err.append("guest worker disconnected"); return false; }
    let size = binary::u32le(c.aot_bytes,0);
    if size == AOT_DEADLINE {
        c.timed_out = true;
        err.append("execution deadline exceeded");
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
    if size == AOT_FAILED { err.append("guest worker failed"); return false; }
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
    if !env("PEN_GUEST_AOT",dir) || dir.len == 0 { return false; }
    c.aot_pipe.clear();
    format(c.aot_pipe,dir,"/",c.aot_slot,"/requests");
    if !write_file(c.aot_pipe,"copy 0\n") || !aot_ack(c) { return false; }
    c.aot_fresh = false;
    return true;
}

// Compile once without opening an instance. A benchmark times this load
// separately and reuses the result for every fresh session.
fn aot_compile(c: PenSession&, wasm: const u8[:], m: const WasmModule&) -> bool {
    return aot_compile_target(c,wasm,m,"",0);
}

fn aot_compile_target(c: PenSession&, wasm: const u8[:], m: const WasmModule&, cpu: const u8[:], machine: u16) -> bool {
    if !aot_stage(c,wasm,m,c.err) { return false; }
    return aot_build(c,cpu,machine);
}

fn aot_build(c: PenSession&, cpu: const u8[:], machine: u16) -> bool {
    if !c.aot_fresh { return true; }
    if !write_file(c.aot_pipe,str("build ",machine," ",cpu,"\n")) || !aot_ack(c) {
        c.err.append(" guest compilation failed"); return false;
    }
    c.aot_fresh = false;
    return true;
}

fn aot_open(c: PenSession&, m: const WasmModule&, reset: i64, finish: i64,
            digest: u8[>..]&, response: f32[>..]&, err: u8[>..]&) -> bool {
    var flags = c.turn_seconds << 8;
    if m.abi_kind == ABI_SQUID { flags |= AOT_SQUID; }
    if guest_trap_sites(m) { flags |= AOT_TRAPS; }
    if m.abi_version == 3 { flags |= AOT_OWNERSHIP; }
    if finish >= 0 { flags |= AOT_FINISH; }
    if reset >= 0 {
        if mod_find_export(m,"pen:reset",0) == reset { flags |= AOT_PEN_RESET; }
        else { flags |= AOT_RESET; }
    }
    let publish = c.aot_fresh && c.aot_entry.len > 0;
    if !aot_build(c,"",0) { return false; }
    if publish { let _ = aot_digest(c,"guest.so",c.aot_entry,digest); }
    if !write_file(c.aot_pipe,str("reuse ",flags,"\n")) {
        err.append("cannot start guest worker"); return false;
    }
    return aot_reply(c,m,response,false,err);
}

// Publish only after the guest's first exchange passed the protocol checks.
fn aot_publish(c: PenSession&, digest: const u8[:]) {
    var dir: u8[>..] = [];
    var library: u8[>..] = [];
    if env("PEN_GUEST_AOT",dir) && read_file(str(dir,"/",c.aot_slot,"/guest.so"),library) {
        library.append(digest);
        let _ = write_file_atomic(c.aot_entry,library);
    }
}

fn aot_exchange(c: PenSession&, m: const WasmModule&, request: const f32[:], response: f32[>..]&, stop: bool, err: u8[>..]&) -> bool {
    c.aot_bytes.clear();
    binary::write_u32le(c.aot_bytes,request.len as! u32);
    c.aot_bytes.append(bytes_of(request));
    if !write_file(c.aot_pipe,c.aot_bytes) { err.append("guest worker write failed"); return false; }
    return aot_reply(c,m,response,stop,err);
}
