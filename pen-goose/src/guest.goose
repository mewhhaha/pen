// Pen Guest Host: Session Protocol v2 over pen:guest/1 and Squid ABI 8,
// Mod host (frame(ptr) -> ptr), GDEVSAVE snapshot codec, and squid:tests runner.
import std;
import os;
import binary;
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
    if addr < 0 || (addr & 3) != 0 || addr + 4 > vm.mem.len {
        err.append("invalid_abi: guest array header out of bounds or unaligned");
        return false;
    }
    let count = mem_r32(vm.mem, addr) as i64;
    let byte_end = addr + 4 + count * 4;
    if count < 0 || byte_end > vm.mem.len {
        err.append("invalid_abi: guest array body out of bounds");
        return false;
    }
    var off = addr + 4;
    for _ in count {
        let bits = mem_r32(vm.mem, off);
        out.push(binary::f32_of_bits(bits));
        off += 4;
    }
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
    if addr < 0 || (addr & 3) != 0 || addr + (total_bytes as i64) > vm.mem.len {
        err.append("invalid_abi: guest allocate returned out-of-bounds pointer");
        return 0, false;
    }
    mem_w32(vm.mem, addr, n as! u32);
    var off = addr + 4;
    for v in vals {
        mem_w32(vm.mem, off, binary::bits_of_f32(v));
        off += 4;
    }
    return ptr_u, true;
}

root struct PenSession {
    alive: bool = false,
    abi_kind: i64 = ABI_NONE,
    main_func: i64 = -1,
    alloc_func: i64 = -1,
    reset_func: i64 = -1,
    finish_func: i64 = -1,
    leave_func: i64 = -1,
    schema: i64 = 0,
    has_scenes: bool = false,
    published: bool = true,
    err: u8[>..] = [],
    req_buf: f32[>..] = [],
    raw_resp: f32[>..] = [],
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

fn session_start(sess: PenSession&, m: WasmModule&, vm: WasmVm&, wasm_bytes: const u8[:]) -> bool {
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
    return session_open(sess, m, vm);
}

// Reuse the compiled module, with fresh globals and linear memory on restore.
fn session_open(sess: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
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
    for v in payload {
        sess.req_buf.push(v);
    }
    sess.published = false;

    if !session_exchange(sess, m, vm, op) { return false; }
    if op == OP_STOP { return true; }
    if sess.raw_resp.len == 1 && sess.raw_resp[0] == -1.0 {
        sess.err.append("game refused state or operation");
        return false;
    }
    for i in 1..sess.raw_resp.len {
        out_lanes.push(sess.raw_resp[i]);
    }
    return true;
}

// The platform adapters pass complete protocol requests and receive the
// untouched response (including a refused-state packet) in raw_resp.
fn session_exchange(sess: PenSession&, m: const WasmModule&, vm: WasmVm&, op: i64) -> bool {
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

fn run_guest_tests(wasm_bytes: const u8[:]) -> i64, i64, bool {
    var m = WasmModule {};
    if !decode_wasm_module(wasm_bytes, m) {
        write_stderr("error: failed to decode wasm: ");
        write_stderr(m.err);
        write_stderr("\n");
        return 0, 0, false;
    }
    if m.tests.len == 0 {
        print("0 guest tests declared in squid:tests");
        return 0, 0, true;
    }
    var passed: i64 = 0;
    var failed: i64 = 0;
    var vm = WasmVm {};
    var empty_args: u64[>..] = [];
    var res: u64[>..] = [];
    for t in m.tests {
        let exp_name = mod_str(m, t.export_span);
        let disp_name = mod_str(m, t.display_span);
        let fidx = mod_find_export(m, exp_name, 0);
        if fidx < 0 {
            print("FAIL ", disp_name, " (missing export ", exp_name, ")");
            failed += 1;
            continue;
        }
        if !vm_instantiate(vm, m) {
            print("FAIL ", disp_name, " (instantiate failed: ", vm.trap_msg, ")");
            failed += 1;
            continue;
        }
        let st = vm_call_nested(vm, m, fidx, empty_args, res);
        if t.kind == 0 {
            let ok_val = st == VM_DONE && (res.len == 0 || res[0] != 0 || m.funcs[fidx].res_slots == 0);
            if ok_val {
                print("PASS ", disp_name);
                passed += 1;
            } else {
                print("FAIL ", disp_name, " (", vm.trap_msg, ")");
                failed += 1;
            }
        } else {
            if st == VM_TRAP {
                print("PASS ", disp_name, " (trapped as expected)");
                passed += 1;
            } else {
                print("FAIL ", disp_name, " (expected trap, returned normally)");
                failed += 1;
            }
        }
    }
    return passed, failed, true;
}
