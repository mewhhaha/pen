// The compiler runs outside the game loop. Each guest has its own request
// pipe. Replies share stdin with the device because the player issues one
// synchronous request at a time and always consumes the complete reply.
import std;
import binary;
import os;
import aot_wire;
import session_state;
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
    c.aot_fresh = true;
    return true;
}

fn aot_reply(c: PenSession&, response: f32[>..]&, stop: bool, err: u8[>..]&) -> bool {
    response.clear();
    if !read_exact(c.aot_bytes,4) { err.append("guest worker disconnected"); return false; }
    let size = binary::u32le(c.aot_bytes,0);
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
    if !write_file(c.aot_pipe,"copy 0\n") || !aot_reply(c,c.raw_resp,true,c.err) { return false; }
    c.aot_fresh = false;
    return true;
}

// Compile once without opening an instance. A benchmark times this load
// separately and reuses the result for every fresh session.
fn aot_compile(c: PenSession&, wasm: const u8[:], m: const WasmModule&) -> bool {
    return aot_compile_target(c,wasm,m,"");
}

fn aot_compile_target(c: PenSession&, wasm: const u8[:], m: const WasmModule&, cpu: const u8[:]) -> bool {
    if !aot_stage(c,wasm,m,c.err) { return false; }
    if !c.aot_fresh { return true; }
    if !write_file(c.aot_pipe,str("build 0 ",cpu,"\n")) || !aot_reply(c,c.raw_resp,true,c.err) {
        c.err.append(" guest compilation failed"); return false;
    }
    c.aot_fresh = false;
    return true;
}

fn aot_open(c: PenSession&, m: const WasmModule&, reset: i64, finish: i64,
            response: f32[>..]&, err: u8[>..]&) -> bool {
    var flags: i64 = 0;
    if m.abi_kind == ABI_SQUID { flags |= AOT_SQUID; }
    if m.abi_version == 3 { flags |= AOT_OWNERSHIP; }
    if finish >= 0 { flags |= AOT_FINISH; }
    if reset >= 0 {
        if mod_find_export(m,"pen:reset",0) == reset { flags |= AOT_PEN_RESET; }
        else { flags |= AOT_RESET; }
    }
    let mode = if c.aot_fresh { "compile" } else { "reuse" };
    if !write_file(c.aot_pipe,str(mode," ",flags,"\n")) {
        err.append("cannot start guest worker"); return false;
    }
    c.aot_fresh = false;
    return aot_reply(c,response,false,err);
}

fn aot_exchange(c: PenSession&, request: const f32[:], response: f32[>..]&, stop: bool, err: u8[>..]&) -> bool {
    c.aot_bytes.clear();
    binary::write_u32le(c.aot_bytes,request.len as! u32);
    c.aot_bytes.append(bytes_of(request));
    if !write_file(c.aot_pipe,c.aot_bytes) { err.append("guest worker write failed"); return false; }
    return aot_reply(c,response,stop,err);
}
