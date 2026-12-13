// Pen Guest Host: Session Protocol v2 over pen:guest/1 and Squid ABI 8,
// Mod host (frame(ptr) -> ptr), GDEVSAVE snapshot codec, and squid:tests runner.
import std;
import os;
import binary;
import session_state;
import aot_client;
import protocol;
import text_util;
import packets;
import wasm_dec;
import wasm_vm;

const HOST_CAP_TOKEN: u64 = 1;

// Reads [u32 len, f32_bits[0..len]] from guest linear memory.
fn guest_read_f32_array(vm: const WasmVm&, ptr_u: u64, out: f32[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    let addr = (ptr_u & 0xffff_ffff) as i64;
    if addr < 4 || (addr & 3) != 0 || addr + 4 > vm.mem.len {
        err.append("invalid_abi: guest array header out of bounds or unaligned");
        return false;
    }
    let count = mem_r32(vm.mem, addr) as i64;
    let byte_end = addr + 4 + count * 4;
    if count < 0 || byte_end > vm.mem.len {
        err.append("invalid_abi: guest array body out of bounds");
        return false;
    }
    // Goose array images use a byte count. Preserve all lane bits, including
    // negative zero, and take an owned copy before the guest resumes.
    var image: u8[>..] = [];
    format_uleb(image,count*4);
    image.append(vm.mem[addr+4..byte_end]);
    let lanes,valid = from_bytes<f32[]>(image);
    if !valid { err.append("invalid guest array"); return false; }
    out.append(lanes);
    return true;
}

// Allocates and writes [u32 len, f32_bits[0..len]] into guest linear memory.
fn guest_write_f32_array(
    vm: WasmVm&,
    m: const WasmModule&,
    alloc_func: i64,
    vals: const f32[:],
    err: u8[>..]&,
) -> u64, bool {
    let n = vals.len;
    let total_bytes = ((n + 1) * 4) as! u64;
    let args: u64[1] = [total_bytes];
    var res: u64[>..] = [];
    let st = vm_call_nested(vm, m, alloc_func, args, res);
    if st != VM_DONE || res.len < 1 {
        err.append("guest allocate trapped: ");
        err.append(vm.trap_msg);
        return 0, false;
    }
    let ptr_u = res[0] & 0xffff_ffff;
    let addr = ptr_u as i64;
    if addr < 4 || (addr & 3) != 0 || addr + (total_bytes as i64) > vm.mem.len {
        err.append("invalid_abi: guest allocate returned out-of-bounds pointer");
        return 0, false;
    }
    mem_w32(vm.mem, addr, n as! u32);
    copy_from(vm.mem[addr+4..addr+4+n*4],bytes_of(vals));
    return ptr_u, true;
}

fn session_extract_yield_packet(sess: PenSession&, vm: const WasmVm&, out: f32[>..]&) -> bool {
    if sess.abi_kind == ABI_PEN_GUEST_1 {
        if vm.yield_arg_count < 1 {
            sess.err.append("invalid_abi: pen:guest/1::exchange missing packet argument");
            return false;
        }
        return guest_read_f32_array(vm, vm.yield_args[0], out, sess.err);
    }
    // Squid ABI: (externref cap, i32 packet_ptr) -> i32
    if vm.yield_arg_count < 2 {
        sess.err.append("invalid_abi: squid host callback missing arguments");
        return false;
    }
    if vm.yield_args[0] != HOST_CAP_TOKEN {
        sess.err.append("stale_capability: host call capability token mismatch");
        return false;
    }
    return guest_read_f32_array(vm, vm.yield_args[1], out, sess.err);
}

fn decode_game(sess: PenSession&, m: WasmModule&, wasm_bytes: const u8[:]) -> bool {
    sess.alive = false;
    sess.err.clear();
    sess.schema = 0;
    sess.has_scenes = false;
    sess.published = true;

    if !decode_wasm_module(wasm_bytes, m) {
        sess.err.append("wasm decode failed: ");
        sess.err.append(m.err);
        return false;
    }
    return true;
}

fn session_start(sess: PenSession&, m: WasmModule&, vm: WasmVm&, wasm_bytes: const u8[:]) -> bool {
    if !decode_game(sess,m,wasm_bytes) { return false; }
    if sess.aot_slot > 0 && !aot_stage(sess,wasm_bytes,m,sess.err) { return false; }
    return session_open(sess, m, vm);
}

fn bind_game_exports(sess: PenSession&, m: const WasmModule&) -> bool {
    sess.abi_kind = m.abi_kind;
    sess.leave_func = -1;
    if sess.abi_kind == ABI_PEN_GUEST_1 {
        sess.main_func = mod_find_export(m, "pen:main", 0);
        sess.alloc_func = mod_find_export(m, "pen:allocate", 0);
        sess.reset_func = mod_find_export(m, "pen:reset", 0);
        if sess.alloc_func < 0 { sess.alloc_func = mod_find_export(m, "squid:allocate", 0); }
        if sess.reset_func < 0 { sess.reset_func = mod_find_export(m, "squid:reset", 0); }
        sess.finish_func = -1;
    } else if sess.abi_kind == ABI_SQUID {
        sess.main_func = mod_find_export(m, "main", 0);
        sess.alloc_func = mod_find_export(m, "squid:allocate", 0);
        if sess.alloc_func < 0 { sess.alloc_func = mod_find_export(m, "pen:allocate", 0); }
        sess.reset_func = mod_find_export(m, "squid:reset", 0);
        sess.finish_func = mod_find_export(m, "squid:finish_invocation", 0);
        if !hook_signature(m, sess.reset_func, true, true) {
            sess.err.append("invalid_abi: missing or invalid squid:reset");
            return false;
        }
    } else {
        sess.err.append("unsupported guest ABI (expected pen:guest/1 or squid:abi)");
        return false;
    }
    if sess.main_func < 0 || sess.main_func >= m.funcs.len || !hook_signature(m, sess.alloc_func, true, true) {
        sess.err.append("guest missing required main or allocate export");
        return false;
    }
    return true;
}

// Reuse the compiled module, with fresh globals and linear memory on restore.
fn session_open(sess: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
    if !bind_game_exports(sess,m) { return false; }
    if sess.aot_slot > 0 {
        if !aot_open(sess,m,sess.reset_func,sess.finish_func,sess.raw_resp,sess.err) { return false; }
    } else if !open_interpreter(sess,m,vm) { return false; }
    if accept_handshake(sess) { return true; }
    if sess.aot_slot > 0 {
        // A worker that reached the first exchange is waiting for a
        // command, even when the handshake itself is malformed.
        var stop: f32[2] = [0.0,0.0];
        let _ = aot_exchange(sess,stop,sess.raw_resp,true,sess.err);
    }
    return false;
}

fn accept_handshake(sess: PenSession&) -> bool {
    // Validate Session Protocol v2 handshake: [4670544.0, 2.0, schema, scenes]
    if sess.raw_resp.len != 4 ||
       sess.raw_resp[0] != HANDSHAKE_MAGIC ||
       sess.raw_resp[1] != PROGRAM_VERSION ||
       (sess.raw_resp[3] != 0.0 && sess.raw_resp[3] != 1.0) {
        sess.err.append("invalid game program handshake");
        return false;
    }
    let sc, ok_sc = validate_schema_f32(sess.raw_resp[2]);
    if !ok_sc {
        sess.err.append("invalid handshake state schema");
        return false;
    }
    sess.schema = sc;
    sess.has_scenes = sess.raw_resp[3] == 1.0;
    sess.published = true;
    sess.alive = true;
    return true;
}

fn open_interpreter(sess: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
    if !vm_instantiate(vm, m) {
        sess.err.append("guest instantiate failed: ");
        sess.err.append(vm.trap_msg);
        return false;
    }

    if m.abi_kind == ABI_SQUID && m.abi_version == 3 {
        sess.leave_func = mod_find_export(m, "squid:ownership_leave", 0);
        if !vm_hook(vm, m, mod_find_export(m, "squid:ownership_enter", 0), 0) {
            sess.err.append("guest ownership enter failed");
            return false;
        }
    }
    if !vm_hook(vm, m, sess.reset_func, 0) {
        sess.err.append("guest arena reset failed");
        return false;
    }
    // Launch main() up to its initial handshake host call.
    let f = m.funcs[sess.main_func];
    vm_ensure_stack(vm, f.local_slots + 64);
    if f.param_slots >= 1 {
        vm.stack[0] = HOST_CAP_TOKEN;
        for i in 1..f.local_slots { vm.stack[i] = 0; }
    } else {
        for i in f.local_slots { vm.stack[i] = 0; }
    }
    vm.sp = f.local_slots;
    vm.frames.push(VmFrame { func_idx: sess.main_func, pc: f.code_start, fp: 0 });

    let st = vm_run(vm, m, 0);
    if st != VM_YIELD_HOST {
        sess.err.append("guest did not yield handshake: ");
        sess.err.append(vm.trap_msg);
        return false;
    }
    if !session_extract_yield_packet(sess, vm, sess.raw_resp) {
        return false;
    }
    return true;
}

fn session_accept(sess: PenSession&) {
    sess.published = true;
}

// Sends one Session Protocol v2 operation and receives its response payload (without leading op lane).
// Sets published=false until the caller explicitly calls session_accept().
fn session_request(
    sess: PenSession&,
    m: const WasmModule&,
    vm: WasmVm&,
    op: i64,
    payload: const f32[:],
    out_lanes: f32[>..]&,
) -> bool {
    out_lanes.clear();
    sess.err.clear();
    if !sess.alive {
        sess.err.append("session is not active");
        return false;
    }
    sess.req_buf.clear();
    sess.req_buf.push(if sess.published { 1.0 } else { 0.0 });
    sess.req_buf.push(op as f32);
    sess.req_buf.append(payload);
    sess.published = false;

    if !session_exchange(sess, m, vm, op) { return false; }
    if op == OP_STOP { return true; }
    if sess.raw_resp.len == 1 && sess.raw_resp[0] == -1.0 {
        sess.err.append("game refused state or operation");
        return false;
    }
    if op != OP_FRAME && (sess.raw_resp.len-1 > MAX_STATE_FLOATS || !all_f32_finite(sess.raw_resp[1..])) {
        sess.err.append("invalid state returned by guest");
        return false;
    }
    out_lanes.append(sess.raw_resp[1..]);
    return true;
}

// The platform adapters pass complete protocol requests and receive the
// untouched response (including a refused-state packet) in raw_resp.
fn session_exchange(sess: PenSession&, m: const WasmModule&, vm: WasmVm&, op: i64) -> bool {
    if sess.aot_slot > 0 {
        if !aot_exchange(sess,sess.req_buf,sess.raw_resp,op == OP_STOP,sess.err) {
            sess.alive = false;
            return false;
        }
        if op == OP_STOP { sess.alive = false; return true; }
        return valid_response(sess,op);
    }
    return exchange_interpreted(sess,m,vm,op);
}

fn exchange_interpreted(sess: PenSession&, m: const WasmModule&, vm: WasmVm&, op: i64) -> bool {
    sess.raw_resp.clear();
    let ptr_u, wok = guest_write_f32_array(vm, m, sess.alloc_func, sess.req_buf, sess.err);
    if !wok {
        sess.alive = false;
        return false;
    }
    vm_push(vm, ptr_u);
    let st = vm_run(vm, m, 0);

    if op == OP_STOP {
        sess.alive = false;
        if st != VM_DONE {
            sess.err.append("guest did not exit cleanly on Stop: ");
            sess.err.append(vm.trap_msg);
            return false;
        }
        if !vm_hook(vm, m, sess.leave_func, 0) || !vm_hook(vm, m, sess.finish_func, 0) ||
           !vm_hook(vm, m, sess.reset_func, 0) ||
           (sess.leave_func >= 0 && (!vm_hook(vm, m, sess.leave_func, 2) || !vm_hook(vm, m, sess.reset_func, 0))) {
            sess.err.append("guest cleanup failed: ");
            sess.err.append(vm.trap_msg);
            return false;
        }
        return true;
    }

    if st != VM_YIELD_HOST {
        sess.alive = false;
        sess.err.append("guest trapped or exited during request: ");
        sess.err.append(vm.trap_msg);
        return false;
    }
    if !session_extract_yield_packet(sess, vm, sess.raw_resp) {
        sess.alive = false;
        return false;
    }
    return valid_response(sess,op);
}

fn valid_response(sess: PenSession&, op: i64) -> bool {
    if sess.raw_resp.len == 1 && sess.raw_resp[0] == -1.0 { return true; }
    if sess.raw_resp.len == 0 || sess.raw_resp[0] != (op as f32) {
        sess.err.append("game response operation does not match request");
        return false;
    }
    return true;
}

fn session_stop(sess: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
    if sess.alive {
        var empty: f32[>..] = [];
        var out: f32[>..] = [];
        return session_request(sess, m, vm, OP_STOP, empty, out);
    }
    return true;
}

// =========================================================================
// Mod Host (exports: frame(i32)->i32, pen:allocate(i32)->i32, memory)
// =========================================================================

root struct PenMod {
    frame_func: i64 = -1,
    alloc_func: i64 = -1,
    loaded: bool = false,
    err: u8[>..] = [],
    req_buf: f32[>..] = [],
    ans_buf: f32[>..] = [],
}

fn mod_load(pm: PenMod&, m: WasmModule&, vm: WasmVm&, wasm_bytes: const u8[:]) -> bool {
    pm.loaded = false;
    pm.err.clear();
    if !decode_wasm_module(wasm_bytes, m) {
        pm.err.append("mod decode failed: ");
        pm.err.append(m.err);
        return false;
    }
    if m.imports.len != 0 {
        pm.err.append("mod must have zero Wasm imports");
        return false;
    }
    pm.frame_func = mod_find_export(m, "frame", 0);
    pm.alloc_func = mod_find_export(m, "pen:allocate", 0);
    if pm.alloc_func < 0 { pm.alloc_func = mod_find_export(m, "squid:allocate", 0); }
    if pm.frame_func < 0 || pm.alloc_func < 0 {
        pm.err.append("mod must export frame and pen:allocate");
        return false;
    }
    if !vm_instantiate(vm, m) {
        pm.err.append("mod instantiate failed: ");
        pm.err.append(vm.trap_msg);
        return false;
    }
    pm.loaded = true;
    return true;
}

// Runs a mod on an encoded input frame packet, appending any events it adds.
fn mod_apply_frame(pm: PenMod&, m: const WasmModule&, vm: WasmVm&, frame_index: i64, input_packet: f32[>..]&) -> bool {
    if !pm.loaded || input_packet.len < FRAME_HEADER_FLOATS { return true; }
    let elapsed = input_packet[0];
    let width = input_packet[1];
    let height = input_packet[2];
    let ev_cnt = input_packet[3] as! i64;
    let ev_end = FRAME_HEADER_FLOATS + ev_cnt * EVENT_FLOATS;
    if ev_end > input_packet.len { return false; }

    pm.req_buf.clear();
    pm.req_buf.push(1.0); // mod protocol version 1
    pm.req_buf.push(frame_index as f32);
    pm.req_buf.push(elapsed);
    pm.req_buf.push(width);
    pm.req_buf.push(height);
    pm.req_buf.push(ev_cnt as f32);
    for i in FRAME_HEADER_FLOATS..ev_end {
        pm.req_buf.push(input_packet[i]);
    }
    let ptr_u, wok = guest_write_f32_array(vm, m, pm.alloc_func, pm.req_buf, pm.err);
    if !wok { return false; }
    let args: u64[1] = [ptr_u];
    var res: u64[>..] = [];
    let st = vm_call_nested(vm, m, pm.frame_func, args, res);
    if st != VM_DONE || res.len < 1 {
        pm.err.append("mod frame trapped: ");
        pm.err.append(vm.trap_msg);
        return false;
    }
    if !guest_read_f32_array(vm, res[0], pm.ans_buf, pm.err) {
        return false;
    }
    if pm.ans_buf.len < 2 || pm.ans_buf[0] != 1.0 {
        return false;
    }
    let added = pm.ans_buf[1] as! i64;
    if added <= 0 { return true; }
    if 2 + added * EVENT_FLOATS > pm.ans_buf.len { return false; }

    // Preserve any trailing state lanes after events while inserting added events.
    var trailing_state: f32[>..] = [];
    for i in ev_end..input_packet.len {
        trailing_state.push(input_packet[i]);
    }
    input_packet.resize(ev_end, 0.0);
    for i in 2..(2 + added * EVENT_FLOATS) {
        input_packet.push(pm.ans_buf[i]);
    }
    for s in trailing_state {
        input_packet.push(s);
    }
    input_packet[3] = (ev_cnt + added) as f32;
    return true;
}

// =========================================================================
// GDEVSAVE snapshot codec (bit-exact with pen_runtime::snapshot)
// =========================================================================

fn encode_save_file(schema: i64, state: const f32[:], out: u8[>..]&) {
    out.clear();
    out.append("GDEVSAVE");
    out.push(1); out.push(0); out.push(0); out.push(0);
    let sc = schema as! u32;
    out.push((sc & 0xff) as! u8);
    out.push(((sc >> 8) & 0xff) as! u8);
    out.push(((sc >> 16) & 0xff) as! u8);
    out.push(((sc >> 24) & 0xff) as! u8);
    let ln = state.len as! u32;
    out.push((ln & 0xff) as! u8);
    out.push(((ln >> 8) & 0xff) as! u8);
    out.push(((ln >> 16) & 0xff) as! u8);
    out.push(((ln >> 24) & 0xff) as! u8);
    for v in state {
        let b = binary::bits_of_f32(v);
        out.push((b & 0xff) as! u8);
        out.push(((b >> 8) & 0xff) as! u8);
        out.push(((b >> 16) & 0xff) as! u8);
        out.push(((b >> 24) & 0xff) as! u8);
    }
}

fn decode_save_file(bytes: const u8[:], state_out: f32[>..]&, err_out: u8[>..]&) -> i64, bool {
    state_out.clear();
    if bytes.len < 20 || !str_eq(bytes[0..8], "GDEVSAVE") {
        err_out.append("invalid GDEVSAVE header");
        return 0, false;
    }
    let ver = mem_r32(bytes, 8);
    var off: i64 = 20;
    if ver == 2 {
        if bytes.len < 32 || mem_r32(bytes, 28) > 8 {
            err_out.append("invalid GDEVSAVE stamp");
            return 0, false;
        }
        off = 32 + (mem_r32(bytes, 28) as i64) * 8;
    } else if ver != 1 {
        err_out.append("unsupported GDEVSAVE version");
        return 0, false;
    }
    let schema = mem_r32(bytes, 12) as i64;
    let count = mem_r32(bytes, 16) as i64;
    if schema < 1 || schema > MAX_STATE_FLOATS || count < 0 || count > MAX_STATE_FLOATS || off + count * 4 != bytes.len {
        err_out.append("corrupt GDEVSAVE payload");
        return 0, false;
    }
    for _ in count {
        let f = binary::f32_of_bits(mem_r32(bytes, off));
        if !is_finite_f32(f) {
            err_out.append("GDEVSAVE contains nonfinite float");
            return 0, false;
        }
        state_out.push(f);
        off += 4;
    }
    return schema, true;
}

// =========================================================================
// Guest test runner (squid:tests custom section)
// =========================================================================

fn report_count(mem: const u8[:], pos: i64&, end: i64) -> i64 {
    if pos >= end { return -1; }
    let value = binary::f32_of_bits(mem_r32(mem,pos));
    pos += 4;
    let n, ok = whole_nonneg(value);
    return if ok && n <= 16777216 { n } else { -1 };
}

// Validate both report formats while the guest still owns the array.
// Never interpret a nonzero pointer as a passing Boolean.
fn test_report(mem: const u8[:], ptr: i64, tag: u8, detail: u8[>..]&) -> bool {
    if ptr%4 != 0 || ptr+4 > mem.len { return false; }
    let len = mem_r32(mem,ptr) as i64;
    var pos = ptr+4;
    let end = pos+4*len;
    if end > mem.len { return false; }
    if tag == VTYPE_ARRAY_U32 {
        if len < 4 || mem_r32(mem,pos) != 0x42545354 || mem_r32(mem,pos+4) != 1 { return false; }
        let failed = mem_r32(mem,pos+12) as i64;
        pos += 16;
        if failed > (len-4)/5 { return false; }
        for failure in failed {
            for field in 5 {
                if pos >= end { return false; }
                let n = mem_r32(mem,pos) as i64;
                pos += 4;
                if pos+4*n > end { return false; }
                if failure == 0 && field > 0 { detail.append(" "); }
                for _ in n {
                    let cp = mem_r32(mem,pos) as i64;
                    if cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff) { return false; }
                    if failure == 0 && detail.len < 4096 { push_utf8(detail,cp); }
                    pos += 4;
                }
            }
        }
        if failed > 0 { format(detail," (",failed," failed checks)"); }
        return failed == 0 && pos == end;
    }
    let checks = report_count(mem,pos,end);
    let failed = report_count(mem,pos,end);
    if failed < 0 || failed > checks || failed > (len-2)/3 { return false; }
    for failure in failed {
        let place = report_count(mem,pos,end);
        if place < 1 || place > checks { return false; }
        if failure == 0 { format(detail,failed," of ",checks," checks failed, first at ",place); }
        for field in 2 {
            let count = report_count(mem,pos,end);
            if count < 0 || pos+count*4 > end { return false; }
            if failure == 0 {
                detail.append(if field == 0 { " expected" } else { " got" });
                for i in min(count,16) { format(detail," ",binary::f32_of_bits(mem_r32(mem,pos+4*i))); }
            }
            pos += 4*count;
        }
    }
    return failed == 0 && pos == end;
}

fn valid_test(m: const WasmModule&, name: const u8[:], result: u8, detail: u8[>..]&) -> bool {
    let idx = mod_find_export(m,name,0);
    // Squid encodes Unit in a single i32 lane with canonical value zero.
    let squid = m.abi_kind == ABI_SQUID;
    if idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import ||
        m.funcs[idx].param_slots != (if squid { 1 } else { 0 }) {
        detail.append("missing export or wrong parameter");
        return false;
    }
    if !hook_signature(m,idx,squid,squid || result != VTYPE_UNIT) {
        detail.append("wrong result signature");
        return false;
    }
    return true;
}

fn guest_test(vm: WasmVm&, m: const WasmModule&, name: const u8[:], kind: i64,
              result: u8, timeout: i64, detail: u8[>..]&) -> bool {
    let idx = mod_find_export(m,name,0);
    let squid = m.abi_kind == ABI_SQUID;
    vm.deadline_ns = clock_ns()+timeout*1000000000;
    if !vm_instantiate(vm,m) {
        detail.append("guest initialization failed ");
        detail.append(vm.trap_msg);
        return false;
    }
    if m.abi_version == 3 && !vm_hook(vm,m,mod_find_export(m,"squid:ownership_enter",0),0) { return false; }
    if !vm_hook(vm,m,mod_find_export(m,"squid:reset",0),0) { detail.append("reset failed"); return false; }
    var empty: u64[>..] = [];
    var values: u64[>..] = [];
    if squid { empty.push(0); }
    let status = vm_call_nested(vm,m,idx,empty,values);
    if status != VM_DONE {
        if status == VM_TRAP && kind > 0 && !starts_with(vm.trap_msg,"execution deadline exceeded") &&
           (kind == 1 || starts_with(vm.trap_msg,"unreachable")) { return true; }
        detail.append(vm.trap_msg);
        if status == VM_YIELD_HOST { detail.append("unexpected host call"); }
        return false;
    }
    if kind > 0 { detail.append("expected trap, returned normally"); return false; }
    var ok = result == VTYPE_UNIT && (!squid || (values.len == 1 && values[0] == 0));
    if result == VTYPE_BOOL {
        ok = values.len == 1 && values[0] == 1;
        if !ok { detail.append("returned false or invalid Bool"); }
    } else if result == VTYPE_ARRAY_U32 || result == VTYPE_ARRAY_F32 {
        ok = values.len == 1 && test_report(vm.mem,u32v(values[0]) as i64,result,detail);
        if !ok && detail.len == 0 { detail.append("malformed check report"); }
    }
    if !vm_hook(vm,m,mod_find_export(m,"squid:finish_invocation",0),0) ||
       (m.abi_version == 3 && !vm_hook(vm,m,mod_find_export(m,"squid:ownership_leave",0),0)) {
        detail.append("invocation cleanup failed");
        return false;
    }
    return ok;
}

// Optional ahead-of-time test execution. Export the same validated, filtered
// cases as the interpreter uses, without keeping the compiler alive during tests.
var test_plan_dir: u8[>..] = [];
var test_plan_native: bool = false;
var staged_modules: i64 = 0;

fn stage_test(plan: u8[>..]&, m: const WasmModule&, name: const u8[:], kind: i64,
              result: u8, timeout: i64) -> bool {
    if name.len == 0 || name.len > 65535 || contains(name,0) { return false; }
    var flags: i64 = 0;
    if m.abi_version == 3 { flags += 1; }
    if mod_find_export(m,"squid:reset",0) >= 0 { flags += 2; }
    if m.has_invocation_finish { flags += 4; }
    plan.append(name); plan.push(0);
    format(plan,kind," ",result as i64," ",flags," ",timeout,"\n");
    return true;
}

// A module worker decodes the original bytes once in an isolated runtime.
// Its only output file is a numeric tally in the private job directory.
fn run_interpreted_module() -> i64 {
    if arg_count() != 6 { return 2; }
    var prefix: u8[>..] = []; arg(2,prefix);
    var filter: u8[>..] = []; arg(3,filter);
    var kind: u8[>..] = []; arg(4,kind);
    var limit: u8[>..] = []; arg(5,limit);
    let seconds,ok = parse_int(limit);
    var module: u8[>..] = [];
    if !ok || seconds < 1 || seconds > 86400 || !read_file("guest.wasm",module) { return 2; }
    let passed,failed,ran = run_module_tests(module,prefix,filter,kind[..] == "1",seconds);
    if !ran || !write_file("tally",str(passed," ",failed,"\n")) { return 1; }
    return 0;
}

fn save_test_module(wasm: const u8[:], plan: const u8[:], extension: const u8[:]) -> bool {
    staged_modules += 1;
    let base = str(test_plan_dir,"/",staged_modules);
    if !write_file(str(base,".wasm"),wasm) || !write_file(str(base,extension),plan) {
        write_stderr("cannot stage guest tests\n");
        return false;
    }
    return true;
}

fn run_module_tests(wasm_bytes: const u8[:], prefix: const u8[:], filter: const u8[:],
                    traps: bool, timeout: i64) -> i64, i64, bool {
    if test_plan_dir.len > 0 && !test_plan_native {
        if contains(prefix,0) || contains(filter,0) { return 0,0,false; }
        var task: u8[>..] = [];
        task.append(prefix); task.push(0);
        task.append(filter); task.push(0);
        format(task,if traps { 1 } else { 0 }," ",timeout,"\n");
        return 0,0,save_test_module(wasm_bytes,task,".vm");
    }
    var m = WasmModule {};
    if !decode_wasm_module(wasm_bytes,m) {
        write_stderr(str("failed to decode guest tests: ",m.err,"\n"));
        return 0,0,false;
    }
    var passed: i64 = 0;
    var failed: i64 = 0;
    var vm = WasmVm {};
    var plan: u8[>..] = [];
    var entries: WasmTestEntry[>..] = [];
    if !traps { for test in m.tests { entries.push(test); } }
    if prefix.len > 0 {
        for f in m.signatures {
            let name = mod_str(m,f.name);
            if !starts_with(name,prefix) || f.parameter != VTYPE_UNIT { continue; }
            var declared = false;
            for test in m.tests { if mod_str(m,test.export_span) == name { declared = true; } }
            if !declared {
                entries.push(WasmTestEntry {
                    kind: if traps { 2 } else { 0 }, export_span: f.name, display_span: f.name, file_span: f.name, line: 0,
                });
            }
        }
    }
    for test in entries {
        let name = mod_str(m,test.export_span);
        let display = if test.display_span.len == 0 { name } else { mod_str(m,test.display_span) };
        if filter.len != 0 && find(name,filter) < 0 && find(display,filter) < 0 { continue; }
        var result = VTYPE_BOOL;
        var found = m.abi_kind != ABI_SQUID;
        if found && hook_signature(m,mod_find_export(m,name,0),false,false) { result = VTYPE_UNIT; }
        for f in m.signatures {
            if mod_str(m,f.name) == name {
                result = f.result;
                found = f.parameter == VTYPE_UNIT;
                break;
            }
        }
        var detail: u8[>..] = [];
        if !found { detail.append("missing Unit signature"); }
        let valid = found && valid_test(m,name,result,detail);
        if valid && test_plan_dir.len > 0 {
            if !stage_test(plan,m,name,test.kind,result,timeout) { return 0,0,false; }
        } else if valid && guest_test(vm,m,name,test.kind,result,timeout,detail) {
            write_stderr(str("PASS ",display,"\n"));
            passed += 1;
        } else {
            write_stderr(str("FAIL ",display," (",detail,")\n"));
            failed += 1;
        }
    }
    if plan.len > 0 && !save_test_module(wasm_bytes,plan,".plan") { return 0,0,false; }
    return passed,failed,true;
}
