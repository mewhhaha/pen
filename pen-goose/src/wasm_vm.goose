// Resumable WebAssembly bytecode VM in pure Goose.
// Executes modules decoded by wasm_dec.goose, supporting pen:guest/1, Squid ABI 8,
// mods, multi-value returns, externref tables, SIMD128, bulk memory, and squid:traps.
import std;
import json;
import os;
import math;
import binary;
import math_ext;
import wasm_dec;
import wasm_symbols;
import vm_profile;

const VM_OK: i64 = 0;
const VM_DONE: i64 = 1;
const VM_YIELD_HOST: i64 = 2;
const VM_TRAP: i64 = 3;

const TRAP_SITE_OFFSET: i64 = 772;
const MAX_CALL_FRAMES: i64 = 4096;
const MAX_MEM_PAGES: i64 = 4096;

root struct WasmVm {
    status: i64 = VM_OK,
    trap_msg: u8[>..] = [],
    stack: u64[>..] = [],
    sp: i64 = 0,
    frames: VmFrame[>..] = [],
    mem: u8[>..] = [],
    mem_pages: i64 = 0,
    mem_max: i64 = 65536,
    globals_lo: u64[>..] = [],
    globals_hi: u64[>..] = [],
    // Per-table dynamic storage (flattened via offset/len/cap; table_grow reallocs if needed)
    table_data: u64[>..] = [],
    table_off: i64[>..] = [],
    table_len: i64[>..] = [],
    table_max: i64[>..] = [],
    data_dropped: u8[>..] = [],
    elem_dropped: u8[>..] = [],
    // Host yield payload
    yield_func_idx: i64 = -1,
    yield_arg_count: i64 = 0,
    yield_args: u64[>..] = [],
    // Accounting
    steps: u64 = 0,
    // A session budget is renewed on entry to guest code. Other callers
    // can set one absolute deadline for the whole test or plugin session.
    turn_ns: i64 = 0,
    deadline_ns: i64 = 0,
    next_poll: u64 = 0,
    trace_allocator: i64 = -1,
    trace_bytes: i64 = 0,
    trace_allocations: i64 = 0,
    sampling: SampleClock = SampleClock {},
    profile: SampleCall[>..] = [],
}

// A trap site belongs to a single exported invocation. In particular,
// do not clear a suspended main call on each host callback, or touch
// ordinary pen:guest/1 memory at the same address.
fn guest_trap_sites(m: const WasmModule&) -> bool {
    return m.abi_kind == ABI_SQUID && m.traps.len > 0;
}

fn clear_trap_site(vm: WasmVm&,m: const WasmModule&) {
    if guest_trap_sites(m) && vm.mem.len >= TRAP_SITE_OFFSET+4 {
        mem_w32(vm.mem,TRAP_SITE_OFFSET,0);
    }
}

fn describe_trap(out: u8[>..]&,m: const WasmModule&,site: u32) {
    if site == 0 || site as i64 > m.traps.len || !guest_trap_sites(m) { return; }
    let entry = m.traps[(site as i64)-1];
    let message = mod_str(m,entry.msg_span);
    out.append(" [squid trap: ");
    if entry.kind == 1 {
        out.append("panic");
        if message.len != 0 { out.append(": "); json::format_string(out,message); }
    } else if entry.kind == 2 {
        out.append(if message.len == 0 { "index out of bounds" } else { message });
    } else {
        out.append("unreachable");
        if message.len != 0 { out.append(": "); out.append(message); }
    }
    out.push(']');
}

fn vm_trap(vm: WasmVm&, m: const WasmModule&, msg: const u8[:]) -> i64 {
    vm.status = VM_TRAP;
    vm.trap_msg.clear();
    vm.trap_msg.append(msg);
    if guest_trap_sites(m) && vm.mem.len >= TRAP_SITE_OFFSET+4 && msg != "execution deadline exceeded" {
        describe_trap(vm.trap_msg,m,mem_r32(vm.mem,TRAP_SITE_OFFSET));
    }
    var frames: GuestSite[>..] = [];
    for i in vm.frames.len {
        let frame = vm.frames[vm.frames.len-1-i];
        // The deadline can interrupt a run of non-trapping scalar ops.
        let offset = if i == 0 && msg == "execution deadline exceeded" { -1 }
                     else { site_offset(m,frame.func_idx,frame.pc) };
        frames.push(GuestSite {frame.func_idx,offset});
    }
    guest_backtrace(vm.trap_msg,m,frames);
    return VM_TRAP;
}

fn vm_ensure_stack(vm: WasmVm&, need: i64) {
    if need > vm.stack.len {
        var cap = vm.stack.len;
        if cap < 4096 { cap = 4096; }
        while cap < need { cap *= 2; }
        vm.stack.resize(cap,0);
    }
}

fn vm_push(vm: WasmVm&, v: u64) {
    if vm.sp >= vm.stack.len {
        vm_ensure_stack(vm, vm.sp + 64);
    }
    vm.stack[vm.sp] = v;
    vm.sp += 1;
}

fn vm_pop(vm: WasmVm&) -> u64 {
    vm.sp -= 1;
    return vm.stack[vm.sp];
}

fn vm_types_equal(m: const WasmModule&, a: i64, b: i64) -> bool {
    if a == b { return true; }
    if a < 0 || b < 0 || a >= m.types.len || b >= m.types.len { return false; }
    let ta = m.types[a];
    let tb = m.types[b];
    if ta.param_len != tb.param_len || ta.res_len != tb.res_len { return false; }
    for i in ta.param_len {
        if m.type_pool[ta.param_start + i] != m.type_pool[tb.param_start + i] { return false; }
    }
    for i in ta.res_len {
        if m.type_pool[ta.res_start + i] != m.type_pool[tb.res_start + i] { return false; }
    }
    return true;
}

// Memory read/write helpers (little-endian)
fn mem_r16(mem: const u8[:], a: i64) -> u32 {
    return (mem[a] as u32) | ((mem[a + 1] as u32) << 8);
}

fn mem_r32(mem: const u8[:], a: i64) -> u32 {
    return (mem[a] as u32) |
           ((mem[a + 1] as u32) << 8) |
           ((mem[a + 2] as u32) << 16) |
           ((mem[a + 3] as u32) << 24);
}

fn mem_r64(mem: const u8[:], a: i64) -> u64 {
    let lo = mem_r32(mem, a) as u64;
    let hi = mem_r32(mem, a + 4) as u64;
    return lo | (hi << 32);
}

fn mem_w16(mem: u8[>..]&, a: i64, v: u32) {
    mem[a] = (v & 0xff) as! u8;
    mem[a + 1] = ((v >> 8) & 0xff) as! u8;
}

fn mem_w32(mem: u8[>..]&, a: i64, v: u32) {
    mem[a] = (v & 0xff) as! u8;
    mem[a + 1] = ((v >> 8) & 0xff) as! u8;
    mem[a + 2] = ((v >> 16) & 0xff) as! u8;
    mem[a + 3] = ((v >> 24) & 0xff) as! u8;
}

fn mem_w64(mem: u8[>..]&, a: i64, v: u64) {
    mem_w32(mem, a, (v & 0xffff_ffff) as! u32);
    mem_w32(mem, a + 4, (v >> 32) as! u32);
}

// Bulk instructions check both ranges before entering these operations.
// copy_from proceeds forwards. Move backwards only when a later destination
// would overwrite source bytes that have not been read yet.
fn vm_move_bytes(bytes: u8[:], d: i64, s: i64, n: i64) {
    if n == 0 || d == s { return; }
    let source = bytes[s..s+n];
    var dest = bytes[d..d+n];
    if d <= s || d >= s+n {
        copy_from(dest,source);
    } else {
        for step in n {
            let i = n-1-step;
            dest[i] = source[i];
        }
    }
}

// Bulk-copy a zero page. A dynamic array resize with a fill value
// emits a scalar store loop, which is costly on large guest heaps.
const WASM_ZERO_PAGE: u8[65536] = [0; 65536];

fn mem_grow(vm: WasmVm&, delta: i64) -> i64 {
    let old = vm.mem_pages;
    if delta < 0 || delta > MAX_MEM_PAGES - old || old + delta > vm.mem_max {
        return -1;
    }
    for _ in delta { vm.mem.append(WASM_ZERO_PAGE); }
    vm.mem_pages = old + delta;
    return old;
}

// IEEE-754 helper operations
fn f32_from_u64(v: u64) -> f32 {
    return binary::f32_of_bits((v & 0xffff_ffff) as! u32);
}

fn u64_from_f32(v: f32) -> u64 {
    return binary::bits_of_f32(v) as u64;
}

fn f64_from_u64(v: u64) -> f64 {
    return binary::f64_of_bits(v);
}

fn u64_from_f64(v: f64) -> u64 {
    return binary::bits_of_f64(v);
}

fn wasm_nearest_f64(x: f64) -> f64 {
    // Arithmetic must quiet signaling NaNs, including on early returns.
    if x != x { return binary::f64_of_bits(0x7ff8_0000_0000_0000); }
    if !is_finite_f64(x) || x == 0.0 { return x; }
    if x < 0.0 && x >= -0.5 { return binary::f64_of_bits(0x8000_0000_0000_0000); }
    let fl = floor(x);
    let diff = x - fl;
    if diff < 0.5 { return fl; }
    if diff > 0.5 { return fl + 1.0; }
    // Tie: round to even
    let half = fl * 0.5;
    if floor(half) == half { return fl; }
    return fl + 1.0;
}

fn wasm_nearest_f32(x: f32) -> f32 {
    return wasm_nearest_f64(x as f64) as! f32;
}

fn wasm_min_f32(a: f32, b: f32) -> f32 {
    if a != a || b != b { return binary::f32_of_bits(0x7fc0_0000); }
    if a == 0.0 && b == 0.0 {
        if (binary::bits_of_f32(a) & 0x8000_0000) != 0 { return a; }
        return b;
    }
    if a < b { return a; }
    return b;
}

fn wasm_max_f32(a: f32, b: f32) -> f32 {
    if a != a || b != b { return binary::f32_of_bits(0x7fc0_0000); }
    if a == 0.0 && b == 0.0 {
        if (binary::bits_of_f32(a) & 0x8000_0000) == 0 { return a; }
        return b;
    }
    if a > b { return a; }
    return b;
}

fn wasm_min_f64(a: f64, b: f64) -> f64 {
    if a != a || b != b { return binary::f64_of_bits(0x7ff8_0000_0000_0000); }
    if a == 0.0 && b == 0.0 {
        if (binary::bits_of_f64(a) & 0x8000_0000_0000_0000) != 0 { return a; }
        return b;
    }
    if a < b { return a; }
    return b;
}

fn wasm_max_f64(a: f64, b: f64) -> f64 {
    if a != a || b != b { return binary::f64_of_bits(0x7ff8_0000_0000_0000); }
    if a == 0.0 && b == 0.0 {
        if (binary::bits_of_f64(a) & 0x8000_0000_0000_0000) == 0 { return a; }
        return b;
    }
    if a > b { return a; }
    return b;
}

fn s32(v: u64) -> i64 {
    return ((v as! u32) as! i32) as i64;
}

fn u32v(v: u64) -> u64 {
    return v & 0xffff_ffff;
}

// SIMD128 lane extraction/packing helpers
fn v128_get_u32(lo: u64, hi: u64, lane: i64) -> u32 {
    if lane == 0 { return (lo & 0xffff_ffff) as! u32; }
    if lane == 1 { return (lo >> 32) as! u32; }
    if lane == 2 { return (hi & 0xffff_ffff) as! u32; }
    return (hi >> 32) as! u32;
}

fn v128_pack_u32(l0: u32, l1: u32, l2: u32, l3: u32) -> u64, u64 {
    return (l0 as u64) | ((l1 as u64) << 32), (l2 as u64) | ((l3 as u64) << 32);
}

fn v128_get_u8(lo: u64, hi: u64, lane: i64) -> u8 {
    if lane < 8 {
        return ((lo >> ((lane * 8) as! u64)) & 0xff) as! u8;
    }
    return ((hi >> (((lane - 8) * 8) as! u64)) & 0xff) as! u8;
}

fn v128_set_u8(lo: u64, hi: u64, lane: i64, b: u8) -> u64, u64 {
    if lane < 8 {
        let sh = (lane * 8) as! u64;
        let mask = (0xff as u64) << sh;
        return (lo & (mask ^ 0xffff_ffff_ffff_ffff)) | ((b as u64) << sh), hi;
    }
    let sh = ((lane - 8) * 8) as! u64;
    let mask = (0xff as u64) << sh;
    return lo, (hi & (mask ^ 0xffff_ffff_ffff_ffff)) | ((b as u64) << sh);
}

fn v128_get_u16(lo: u64, hi: u64, lane: i64) -> u32 {
    if lane < 4 {
        return ((lo >> ((lane * 16) as! u64)) & 0xffff) as! u32;
    }
    return ((hi >> (((lane - 4) * 16) as! u64)) & 0xffff) as! u32;
}

fn v128_set_u16(lo: u64, hi: u64, lane: i64, v: u32) -> u64, u64 {
    if lane < 4 {
        let sh = (lane * 16) as! u64;
        let mask = (0xffff as u64) << sh;
        return (lo & (mask ^ 0xffff_ffff_ffff_ffff)) | (((v & 0xffff) as u64) << sh), hi;
    }
    let sh = ((lane - 4) * 16) as! u64;
    let mask = (0xffff as u64) << sh;
    return lo, (hi & (mask ^ 0xffff_ffff_ffff_ffff)) | (((v & 0xffff) as u64) << sh);
}

fn v128_set_u32(lo: u64, hi: u64, lane: i64, v: u32) -> u64, u64 {
    if lane == 0 { return (lo & 0xffff_ffff_0000_0000) | (v as u64), hi; }
    if lane == 1 { return (lo & 0x0000_0000_ffff_ffff) | ((v as u64) << 32), hi; }
    if lane == 2 { return lo, (hi & 0xffff_ffff_0000_0000) | (v as u64); }
    return lo, (hi & 0x0000_0000_ffff_ffff) | ((v as u64) << 32);
}

fn f32_trunc_sat_s(f: f32) -> u32 {
    if f != f { return 0; }
    if f >= 2147483648.0 { return 0x7fff_ffff; }
    if f <= -2147483648.0 { return 0x8000_0000; }
    return (trunc(f as f64) as! i32) as! u32;
}

fn f32_trunc_sat_u(f: f32) -> u32 {
    if f != f || f <= 0.0 { return 0; }
    if f >= 4294967296.0 { return 0xffff_ffff; }
    return trunc(f as f64) as! u32;
}

fn f64_trunc_sat_s32(f: f64) -> u32 {
    if f != f { return 0; }
    if f >= 2147483647.0 { return 0x7fff_ffff; }
    if f <= -2147483648.0 { return 0x8000_0000; }
    return (trunc(f) as! i32) as! u32;
}

fn f64_trunc_sat_u32(f: f64) -> u32 {
    if f != f || f <= 0.0 { return 0; }
    if f >= 4294967295.0 { return 0xffff_ffff; }
    return trunc(f) as! u32;
}

// Integer SIMD operates on little-endian lanes. Widen to i64 before
// saturation and pack modulo the result width only after the operation.
struct VectorBits {
    low: u64 = 0,
    high: u64 = 0,
}

fn vector_pop(vm: WasmVm&) -> VectorBits {
    let high = vm_pop(vm);
    return VectorBits { low: vm_pop(vm), high: high };
}

fn vector_push(vm: WasmVm&, v: VectorBits) {
    vm_push(vm,v.low);
    vm_push(vm,v.high);
}

fn int_lane(v: VectorBits, i: i64, width: i64, signed: bool) -> i64 {
    let at = i*width;
    let word = if at < 64 { v.low } else { v.high };
    let shift = 64-width;
    let bits = word << ((shift-(at&63)) as u64);
    if signed { return (bits as! i64) >> shift; }
    return (bits >> (shift as u64)) as! i64;
}

// The destination starts at zero and each lane is written once.
fn put_lane(out: VectorBits&, i: i64, width: i64, bits: u64) {
    let at = i*width;
    let mask = 0xffff_ffff_ffff_ffff >> ((64-width) as u64);
    let value = (bits & mask) << ((at&63) as u64);
    if at < 64 { out.low |= value; }
    else { out.high |= value; }
}

fn lane_clamp(value: i64, width: i64, signed: bool) -> i64 {
    let limit = (1 as i64) << width;
    if signed { return max(-limit/2,min(limit/2-1,value)); }
    return max(0,min(limit-1,value));
}

fn vector_narrow(vm: WasmVm&, sub: u32) {
    let b = vector_pop(vm);
    let a = vector_pop(vm);
    let width: i64 = if sub < 128 { 8 } else { 16 };
    let count = 64/width;
    var out = VectorBits {};
    for i in count*2 {
        // Both forms read signed inputs. The suffix selects the output range.
        let input = if i < count { a } else { b };
        let value = int_lane(input,i%count,width*2,true);
        put_lane(out,i,width,lane_clamp(value,width,(sub & 1) != 0) as! u64);
    }
    vector_push(vm,out);
}

fn vector_widen(vm: WasmVm&, sub: u32) {
    // extend_{low,high} starts at 135, 167, 199. extmul starts at
    // 156, 188, 220. In each group the last two variants are unsigned.
    let multiply = (sub & 31) >= 28;
    let variant = sub - (if multiply { 156 as u32 } else { 135 as u32 });
    let width = (8 as i64) << ((variant/32) as i64);
    let count = 64/width;
    let first = if (variant & 1) != 0 { count } else { 0 };
    let signed = (variant & 2) == 0;
    var b = VectorBits {};
    if multiply { b = vector_pop(vm); }
    let a = vector_pop(vm);
    var out = VectorBits {};
    for i in count {
        var value = int_lane(a,first+i,width,signed) as! u64;
        if multiply { value *= int_lane(b,first+i,width,signed) as! u64; }
        put_lane(out,i,width*2,value);
    }
    vector_push(vm,out);
}

fn vector_sum(vm: WasmVm&, sub: u32) {
    // Pairwise widening sum, signed dot product, or four byte products
    // plus the accumulator. Relaxed byte dot products use signed inputs.
    let dot = sub == 186 || sub == 274 || sub == 275;
    let width: i64 = if sub == 126 || sub == 127 || sub == 186 { 16 } else { 8 };
    let group: i64 = if sub == 275 { 4 } else { 2 };
    let signed = dot || (sub & 1) == 0;
    var acc = VectorBits {};
    var b = VectorBits {};
    if sub == 275 { acc = vector_pop(vm); }
    if dot { b = vector_pop(vm); }
    let a = vector_pop(vm);
    var out = VectorBits {};
    let result_width = width*group;
    for i in (128/result_width) {
        var sum: i64 = 0;
        if sub == 275 { sum = int_lane(acc,i,32,true); }
        for j in group {
            let at = i*group+j;
            let x = int_lane(a,at,width,signed);
            if dot { sum += x*int_lane(b,at,width,true); }
            else { sum += x; }
        }
        put_lane(out,i,result_width,sum as! u64);
    }
    vector_push(vm,out);
}

fn vector_small(vm: WasmVm&, sub: u32) {
    // i8x16 and i16x8 share the layout of arithmetic operation numbers.
    let width: i64 = if sub < 128 { 8 } else { 16 };
    let op = sub & 31;
    let shift = op >= 11 && op <= 13;
    var amount: i64 = 0;
    var b = VectorBits {};
    if shift { amount = (vm_pop(vm) & ((width-1) as u64)) as i64; }
    else if op > 2 || sub == 130 { b = vector_pop(vm); }
    let a = vector_pop(vm);
    let signed = op != 13 && op != 16 && op != 19 && op != 23 && op != 25 && op != 27 && sub != 98;
    var out = VectorBits {};
    for i in (128/width) {
        let x = int_lane(a,i,width,signed);
        let y = int_lane(b,i,width,signed);
        var value: i64 = 0;
        if op == 0 { value = abs(x); }
        else if op == 1 { value = -x; }
        else if sub == 98 { value = popcount(x as u64); }
        else if sub == 130 { value = lane_clamp((x*y+16384) >> 15,16,true); }
        else if op == 11 { value = x << amount; }
        else if op == 12 || op == 13 { value = x >> amount; }
        else if op == 14 { value = x+y; }
        else if op == 15 || op == 16 { value = lane_clamp(x+y,width,signed); }
        else if op == 17 { value = x-y; }
        else if op == 18 || op == 19 { value = lane_clamp(x-y,width,signed); }
        else if op == 21 { value = x*y; }
        else if op == 22 || op == 23 { value = min(x,y); }
        else if op == 24 || op == 25 { value = max(x,y); }
        else { value = (x+y+1)/2; }
        put_lane(out,i,width,value as! u64);
    }
    vector_push(vm,out);
}

fn vector_madd(vm: WasmVm&, sub: u32) {
    // Relaxed SIMD permits separate multiply and add with lane rounding.
    let c = vector_pop(vm);
    let b = vector_pop(vm);
    let a = vector_pop(vm);
    var out = VectorBits {};
    let negate = sub == 262 || sub == 264;
    if sub <= 262 {
        for i in 4 {
            let x = binary::f32_of_bits(v128_get_u32(a.low,a.high,i));
            let y = binary::f32_of_bits(v128_get_u32(b.low,b.high,i));
            let z = binary::f32_of_bits(v128_get_u32(c.low,c.high,i));
            let product = x*y;
            let value = if negate { z-product } else { z+product };
            put_lane(out,i,32,binary::bits_of_f32(value) as u64);
        }
    } else {
        for i in 2 {
            let x = f64_from_u64(if i == 0 { a.low } else { a.high });
            let y = f64_from_u64(if i == 0 { b.low } else { b.high });
            let z = f64_from_u64(if i == 0 { c.low } else { c.high });
            let product = x*y;
            let value = if negate { z-product } else { z+product };
            put_lane(out,i,64,u64_from_f64(value));
        }
    }
    vector_push(vm,out);
}
// Executes one SIMD128 opcode (0x200 + sub). Returns true on success, false on trap.
fn simd_fault(vm: WasmVm&, m: const WasmModule&, pc: i64, message: const u8[:]) -> bool {
    vm.frames[vm.frames.len-1].pc = pc;
    let _ = vm_trap(vm,m,message);
    return false;
}

fn exec_simd(vm: WasmVm&, m: const WasmModule&, sub: u32, pc_ref: i64&) -> bool {
    let code = m.code;
    if sub == 0 {
        // v128.load
        let off = code[pc_ref] as i64; pc_ref += 1;
        let addr = u32v(vm_pop(vm)) as i64 + off;
        if addr < 0 || addr + 16 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load out of bounds"); }
        vm_push(vm, mem_r64(vm.mem, addr));
        vm_push(vm, mem_r64(vm.mem, addr + 8));
        return true;
    }
    if sub >= 1 && sub <= 10 {
        // loadNxM_s/u, load{8,16,32,64}_splat
        let off = code[pc_ref] as i64; pc_ref += 1;
        let addr = u32v(vm_pop(vm)) as i64 + off;
        if sub == 7 {
            if addr < 0 || addr + 1 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load8_splat OOB"); }
            let b = vm.mem[addr] as u64;
            let r = b * 0x0101_0101_0101_0101;
            vm_push(vm, r); vm_push(vm, r); return true;
        }
        if sub == 8 {
            if addr < 0 || addr + 2 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load16_splat OOB"); }
            let v = mem_r16(vm.mem, addr) as u64;
            let r = v | (v << 16) | (v << 32) | (v << 48);
            vm_push(vm, r); vm_push(vm, r); return true;
        }
        if sub == 9 {
            if addr < 0 || addr + 4 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load32_splat OOB"); }
            let v = mem_r32(vm.mem, addr) as u64;
            let r = v | (v << 32);
            vm_push(vm, r); vm_push(vm, r); return true;
        }
        if sub == 10 {
            if addr < 0 || addr + 8 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load64_splat OOB"); }
            let v = mem_r64(vm.mem, addr);
            vm_push(vm, v); vm_push(vm, v); return true;
        }
        if addr < 0 || addr + 8 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load_ext OOB"); }
        var lo: u64 = 0; var hi: u64 = 0;
        if sub == 1 || sub == 2 {
            for i in 8 {
                let raw = vm.mem[addr + i];
                let ext: u32 = if sub == 1 { ((raw as! i8) as i32 as! u32) & 0xffff } else { raw as u32 };
                lo, hi = v128_set_u16(lo, hi, i, ext);
            }
        } else if sub == 3 || sub == 4 {
            for i in 4 {
                let raw = mem_r16(vm.mem, addr + i * 2);
                let ext: u32 = if sub == 3 { ((raw as! i16) as i32) as! u32 } else { raw };
                lo, hi = v128_set_u32(lo, hi, i, ext);
            }
        } else {
            let r0 = mem_r32(vm.mem, addr);
            let r1 = mem_r32(vm.mem, addr + 4);
            if sub == 5 {
                lo = ((r0 as! i32) as i64) as! u64;
                hi = ((r1 as! i32) as i64) as! u64;
            } else {
                lo = r0 as u64;
                hi = r1 as u64;
            }
        }
        vm_push(vm, lo); vm_push(vm, hi); return true;
    }
    if sub == 92 || sub == 93 {
        let off = code[pc_ref] as i64; pc_ref += 1;
        let addr = u32v(vm_pop(vm)) as i64 + off;
        let sz = if sub == 92 { 4 } else { 8 };
        if addr < 0 || addr + sz > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.load_zero OOB"); }
        let lo = if sub == 92 { mem_r32(vm.mem, addr) as u64 } else { mem_r64(vm.mem, addr) };
        vm_push(vm, lo); vm_push(vm, 0); return true;
    }
    if sub == 11 {
        // v128.store
        let off = code[pc_ref] as i64; pc_ref += 1;
        let hi = vm_pop(vm);
        let lo = vm_pop(vm);
        let addr = u32v(vm_pop(vm)) as i64 + off;
        if addr < 0 || addr + 16 > vm.mem.len { return simd_fault(vm,m,pc_ref,"v128.store out of bounds"); }
        mem_w64(vm.mem, addr, lo);
        mem_w64(vm.mem, addr + 8, hi);
        return true;
    }
    if sub == 12 {
        // v128.const
        let lo = (code[pc_ref] as u64) | ((code[pc_ref + 1] as u64) << 32);
        let hi = (code[pc_ref + 2] as u64) | ((code[pc_ref + 3] as u64) << 32);
        pc_ref += 4;
        vm_push(vm, lo); vm_push(vm, hi); return true;
    }
    if sub == 13 {
        // i8x16.shuffle
        let mlo = (code[pc_ref] as u64) | ((code[pc_ref + 1] as u64) << 32);
        let mhi = (code[pc_ref + 2] as u64) | ((code[pc_ref + 3] as u64) << 32);
        pc_ref += 4;
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var rlo: u64 = 0; var rhi: u64 = 0;
        for i in 16 {
            let idx = v128_get_u8(mlo, mhi, i) as i64;
            let b: u8 = if idx < 16 { v128_get_u8(alo, ahi, idx) } else { v128_get_u8(blo, bhi, idx - 16) };
            rlo, rhi = v128_set_u8(rlo, rhi, i, b);
        }
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub == 14 {
        // i8x16.swizzle
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var rlo: u64 = 0; var rhi: u64 = 0;
        for i in 16 {
            let idx = v128_get_u8(blo, bhi, i) as i64;
            let b: u8 = if idx < 16 { v128_get_u8(alo, ahi, idx) } else { 0 };
            rlo, rhi = v128_set_u8(rlo, rhi, i, b);
        }
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    // Splats (15..20)
    if sub == 15 {
        let b = vm_pop(vm) & 0xff;
        let r = b * 0x0101_0101_0101_0101;
        vm_push(vm, r); vm_push(vm, r); return true;
    }
    if sub == 16 {
        let v = vm_pop(vm) & 0xffff;
        let r = v | (v << 16) | (v << 32) | (v << 48);
        vm_push(vm, r); vm_push(vm, r); return true;
    }
    if sub == 17 || sub == 19 {
        let v = vm_pop(vm) & 0xffff_ffff;
        let r = v | (v << 32);
        vm_push(vm, r); vm_push(vm, r); return true;
    }
    if sub == 18 || sub == 20 {
        let v = vm_pop(vm);
        vm_push(vm, v); vm_push(vm, v); return true;
    }
    // Extract / Replace lane (21..34)
    if sub >= 21 && sub <= 34 {
        let lane = code[pc_ref] as i64; pc_ref += 1;
        if sub == 21 || sub == 22 {
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            let b = v128_get_u8(lo, hi, lane);
            let res: u64 = if sub == 21 { ((b as! i8) as i32 as! u32) as u64 } else { b as u64 };
            vm_push(vm, res); return true;
        }
        if sub == 23 {
            let val = (vm_pop(vm) & 0xff) as! u8;
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            let nlo, nhi = v128_set_u8(lo, hi, lane, val);
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 24 || sub == 25 {
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            let v = v128_get_u16(lo, hi, lane);
            let res: u64 = if sub == 24 { ((v as! i16) as i32 as! u32) as u64 } else { v as u64 };
            vm_push(vm, res); return true;
        }
        if sub == 26 {
            let val = (vm_pop(vm) & 0xffff) as! u32;
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            let nlo, nhi = v128_set_u16(lo, hi, lane, val);
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 27 || sub == 31 {
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            vm_push(vm, v128_get_u32(lo, hi, lane) as u64); return true;
        }
        if sub == 28 || sub == 32 {
            let val = (vm_pop(vm) & 0xffff_ffff) as! u32;
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            let nlo, nhi = v128_set_u32(lo, hi, lane, val);
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 29 || sub == 33 {
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            vm_push(vm, if lane == 0 { lo } else { hi }); return true;
        }
        if sub == 30 || sub == 34 {
            let val = vm_pop(vm);
            let hi = vm_pop(vm); let lo = vm_pop(vm);
            if lane == 0 { vm_push(vm, val); vm_push(vm, hi); }
            else { vm_push(vm, lo); vm_push(vm, val); }
            return true;
        }
    }
    // Load/Store lane (84..91)
    if sub >= 84 && sub <= 91 {
        let off = code[pc_ref] as i64; pc_ref += 1;
        let lane = code[pc_ref] as i64; pc_ref += 1;
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        let addr = u32v(vm_pop(vm)) as i64 + off;
        if sub == 84 {
            if addr < 0 || addr + 1 > vm.mem.len { return simd_fault(vm,m,pc_ref,"load8_lane OOB"); }
            let nlo, nhi = v128_set_u8(lo, hi, lane, vm.mem[addr]);
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 85 {
            if addr < 0 || addr + 2 > vm.mem.len { return simd_fault(vm,m,pc_ref,"load16_lane OOB"); }
            let nlo, nhi = v128_set_u16(lo, hi, lane, mem_r16(vm.mem, addr));
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 86 {
            if addr < 0 || addr + 4 > vm.mem.len { return simd_fault(vm,m,pc_ref,"load32_lane OOB"); }
            let nlo, nhi = v128_set_u32(lo, hi, lane, mem_r32(vm.mem, addr));
            vm_push(vm, nlo); vm_push(vm, nhi); return true;
        }
        if sub == 87 {
            if addr < 0 || addr + 8 > vm.mem.len { return simd_fault(vm,m,pc_ref,"load64_lane OOB"); }
            let v = mem_r64(vm.mem, addr);
            if lane == 0 { vm_push(vm, v); vm_push(vm, hi); } else { vm_push(vm, lo); vm_push(vm, v); }
            return true;
        }
        if sub == 88 {
            if addr < 0 || addr + 1 > vm.mem.len { return simd_fault(vm,m,pc_ref,"store8_lane OOB"); }
            vm.mem[addr] = v128_get_u8(lo, hi, lane); return true;
        }
        if sub == 89 {
            if addr < 0 || addr + 2 > vm.mem.len { return simd_fault(vm,m,pc_ref,"store16_lane OOB"); }
            mem_w16(vm.mem, addr, v128_get_u16(lo, hi, lane)); return true;
        }
        if sub == 90 {
            if addr < 0 || addr + 4 > vm.mem.len { return simd_fault(vm,m,pc_ref,"store32_lane OOB"); }
            mem_w32(vm.mem, addr, v128_get_u32(lo, hi, lane)); return true;
        }
        if sub == 91 {
            if addr < 0 || addr + 8 > vm.mem.len { return simd_fault(vm,m,pc_ref,"store64_lane OOB"); }
            mem_w64(vm.mem, addr, if lane == 0 { lo } else { hi }); return true;
        }
    }
    // Bitwise v128 (77..83)
    if sub == 77 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        vm_push(vm, lo ^ 0xffff_ffff_ffff_ffff);
        vm_push(vm, hi ^ 0xffff_ffff_ffff_ffff);
        return true;
    }
    if sub >= 78 && sub <= 81 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        if sub == 78 { vm_push(vm, alo & blo); vm_push(vm, ahi & bhi); return true; }
        if sub == 79 { vm_push(vm, alo & (blo ^ 0xffff_ffff_ffff_ffff)); vm_push(vm, ahi & (bhi ^ 0xffff_ffff_ffff_ffff)); return true; }
        if sub == 80 { vm_push(vm, alo | blo); vm_push(vm, ahi | bhi); return true; }
        vm_push(vm, alo ^ blo); vm_push(vm, ahi ^ bhi); return true;
    }
    if sub == 82 {
        // v128.bitselect(a, b, c) = (a & c) | (b & ~c)
        let chi = vm_pop(vm); let clo = vm_pop(vm);
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        vm_push(vm, (alo & clo) | (blo & (clo ^ 0xffff_ffff_ffff_ffff)));
        vm_push(vm, (ahi & chi) | (bhi & (chi ^ 0xffff_ffff_ffff_ffff)));
        return true;
    }
    if sub == 83 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        vm_push(vm, if (lo | hi) != 0 { 1 } else { 0 }); return true;
    }
    // Comparisons: i8x16 (35..44), i16x8 (45..54), i32x4 (55..64), f32x4 (65..70), f64x2 (71..76), i64x2 (214..219)
    if sub >= 55 && sub <= 64 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let au = v128_get_u32(alo, ahi, i);
            let bu = v128_get_u32(blo, bhi, i);
            let as_ = au as! i32;
            let bs_ = bu as! i32;
            var cond = false;
            if sub == 55 { cond = au == bu; }
            else if sub == 56 { cond = au != bu; }
            else if sub == 57 { cond = as_ < bs_; }
            else if sub == 58 { cond = au < bu; }
            else if sub == 59 { cond = as_ > bs_; }
            else if sub == 60 { cond = au > bu; }
            else if sub == 61 { cond = as_ <= bs_; }
            else if sub == 62 { cond = au <= bu; }
            else if sub == 63 { cond = as_ >= bs_; }
            else { cond = au >= bu; }
            out[i] = if cond { 0xffff_ffff } else { 0 };
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub >= 65 && sub <= 70 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let af = binary::f32_of_bits(v128_get_u32(alo, ahi, i));
            let bf = binary::f32_of_bits(v128_get_u32(blo, bhi, i));
            var cond = false;
            if sub == 65 { cond = af == bf; }
            else if sub == 66 { cond = af != bf; }
            else if sub == 67 { cond = af < bf; }
            else if sub == 68 { cond = af > bf; }
            else if sub == 69 { cond = af <= bf; }
            else { cond = af >= bf; }
            out[i] = if cond { 0xffff_ffff } else { 0 };
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub >= 71 && sub <= 76 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        let a0 = f64_from_u64(alo); let a1 = f64_from_u64(ahi);
        let b0 = f64_from_u64(blo); let b1 = f64_from_u64(bhi);
        var c0 = false; var c1 = false;
        if sub == 71 { c0 = a0 == b0; c1 = a1 == b1; }
        else if sub == 72 { c0 = a0 != b0; c1 = a1 != b1; }
        else if sub == 73 { c0 = a0 < b0; c1 = a1 < b1; }
        else if sub == 74 { c0 = a0 > b0; c1 = a1 > b1; }
        else if sub == 75 { c0 = a0 <= b0; c1 = a1 <= b1; }
        else { c0 = a0 >= b0; c1 = a1 >= b1; }
        vm_push(vm, if c0 { 0xffff_ffff_ffff_ffff } else { 0 });
        vm_push(vm, if c1 { 0xffff_ffff_ffff_ffff } else { 0 });
        return true;
    }
    if sub >= 35 && sub <= 44 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var rlo: u64 = 0; var rhi: u64 = 0;
        for i in 16 {
            let au = v128_get_u8(alo, ahi, i);
            let bu = v128_get_u8(blo, bhi, i);
            let as_ = au as! i8; let bs_ = bu as! i8;
            var cond = false;
            if sub == 35 { cond = au == bu; }
            else if sub == 36 { cond = au != bu; }
            else if sub == 37 { cond = as_ < bs_; }
            else if sub == 38 { cond = au < bu; }
            else if sub == 39 { cond = as_ > bs_; }
            else if sub == 40 { cond = au > bu; }
            else if sub == 41 { cond = as_ <= bs_; }
            else if sub == 42 { cond = au <= bu; }
            else if sub == 43 { cond = as_ >= bs_; }
            else { cond = au >= bu; }
            rlo, rhi = v128_set_u8(rlo, rhi, i, if cond { 0xff } else { 0 });
        }
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub >= 45 && sub <= 54 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var rlo: u64 = 0; var rhi: u64 = 0;
        for i in 8 {
            let au = v128_get_u16(alo, ahi, i);
            let bu = v128_get_u16(blo, bhi, i);
            let as_ = au as! i16; let bs_ = bu as! i16;
            var cond = false;
            if sub == 45 { cond = au == bu; }
            else if sub == 46 { cond = au != bu; }
            else if sub == 47 { cond = as_ < bs_; }
            else if sub == 48 { cond = au < bu; }
            else if sub == 49 { cond = as_ > bs_; }
            else if sub == 50 { cond = au > bu; }
            else if sub == 51 { cond = as_ <= bs_; }
            else if sub == 52 { cond = au <= bu; }
            else if sub == 53 { cond = as_ >= bs_; }
            else { cond = au >= bu; }
            rlo, rhi = v128_set_u16(rlo, rhi, i, if cond { 0xffff } else { 0 });
        }
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    // all_true / bitmask
    if sub == 99 || sub == 100 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 99 {
            var all = true;
            for i in 16 { if v128_get_u8(lo, hi, i) == 0 { all = false; break; } }
            vm_push(vm, if all { 1 } else { 0 }); return true;
        }
        var mask: u64 = 0;
        for i in 16 {
            if (v128_get_u8(lo, hi, i) & 0x80) != 0 { mask = mask | (1 << (i as! u64)); }
        }
        vm_push(vm, mask); return true;
    }
    if sub == 131 || sub == 132 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 131 {
            var all = true;
            for i in 8 { if v128_get_u16(lo, hi, i) == 0 { all = false; break; } }
            vm_push(vm, if all { 1 } else { 0 }); return true;
        }
        var mask: u64 = 0;
        for i in 8 {
            if (v128_get_u16(lo, hi, i) & 0x8000) != 0 { mask = mask | (1 << (i as! u64)); }
        }
        vm_push(vm, mask); return true;
    }
    if sub == 163 || sub == 164 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 163 {
            var all = true;
            for i in 4 { if v128_get_u32(lo, hi, i) == 0 { all = false; break; } }
            vm_push(vm, if all { 1 } else { 0 }); return true;
        }
        var mask: u64 = 0;
        for i in 4 {
            if (v128_get_u32(lo, hi, i) & 0x8000_0000) != 0 { mask = mask | (1 << (i as! u64)); }
        }
        vm_push(vm, mask); return true;
    }
    if sub == 195 || sub == 196 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 195 {
            vm_push(vm, if lo != 0 && hi != 0 { 1 } else { 0 }); return true;
        }
        var mask: u64 = 0;
        if (lo & 0x8000_0000_0000_0000) != 0 { mask = mask | 1; }
        if (hi & 0x8000_0000_0000_0000) != 0 { mask = mask | 2; }
        vm_push(vm, mask); return true;
    }
    // i32x4 ops: abs(160), neg(161), shl(171), shr_s(172), shr_u(173), add(174), sub(177), mul(181), min_s(182), min_u(183), max_s(184), max_u(185)
    if sub == 160 || sub == 161 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let x = v128_get_u32(lo, hi, i) as! i32;
            if sub == 160 { out[i] = (if x < 0 { (0 - x as i64) as! u32 } else { x as! u32 }); }
            else { out[i] = (0 - x as i64) as! u32; }
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub == 171 || sub == 172 || sub == 173 {
        let sh = (vm_pop(vm) & 31) as! u32;
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let x = v128_get_u32(lo, hi, i);
            if sub == 171 { out[i] = x << sh; }
            else if sub == 172 { out[i] = ((x as! i32) >> (sh as! i32)) as! u32; }
            else { out[i] = x >> sh; }
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub == 174 || sub == 177 || sub == 181 || sub == 182 || sub == 183 || sub == 184 || sub == 185 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let au = v128_get_u32(alo, ahi, i);
            let bu = v128_get_u32(blo, bhi, i);
            let as_ = au as! i32; let bs_ = bu as! i32;
            if sub == 174 { out[i] = ((au as u64 + bu as u64) & 0xffff_ffff) as! u32; }
            else if sub == 177 { out[i] = ((au as u64 - bu as u64) & 0xffff_ffff) as! u32; }
            else if sub == 181 { out[i] = ((au as u64 * bu as u64) & 0xffff_ffff) as! u32; }
            else if sub == 182 { out[i] = if as_ < bs_ { au } else { bu }; }
            else if sub == 183 { out[i] = if au < bu { au } else { bu }; }
            else if sub == 184 { out[i] = if as_ > bs_ { au } else { bu }; }
            else { out[i] = if au > bu { au } else { bu }; }
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    // f32x4 unary: ceil(103), floor(104), trunc(105), nearest(106), abs(224), neg(225), sqrt(227)
    if sub == 103 || sub == 104 || sub == 105 || sub == 106 || sub == 224 || sub == 225 || sub == 227 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let bits = v128_get_u32(lo, hi, i);
            let f = binary::f32_of_bits(bits);
            if sub == 103 { out[i] = binary::bits_of_f32(ceil(f)); }
            else if sub == 104 { out[i] = binary::bits_of_f32(floor(f)); }
            else if sub == 105 { out[i] = binary::bits_of_f32(trunc(f)); }
            else if sub == 106 { out[i] = binary::bits_of_f32(wasm_nearest_f32(f)); }
            else if sub == 224 { out[i] = bits & 0x7fff_ffff; }
            else if sub == 225 { out[i] = bits ^ 0x8000_0000; }
            else { out[i] = binary::bits_of_f32(sqrt(f)); }
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    // f32x4 binary: add(228), sub(229), mul(230), div(231), min(232), max(233), pmin(234), pmax(235)
    if sub >= 228 && sub <= 235 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        var out: u32[4] = [0; 4];
        for i in 4 {
            let af = binary::f32_of_bits(v128_get_u32(alo, ahi, i));
            let bf = binary::f32_of_bits(v128_get_u32(blo, bhi, i));
            var r: f32 = 0.0;
            if sub == 228 { r = af + bf; }
            else if sub == 229 { r = af - bf; }
            else if sub == 230 { r = af * bf; }
            else if sub == 231 { r = af / bf; }
            else if sub == 232 { r = wasm_min_f32(af, bf); }
            else if sub == 233 { r = wasm_max_f32(af, bf); }
            else if sub == 234 { r = if bf < af { bf } else { af }; }
            else { r = if af < bf { bf } else { af }; }
            out[i] = binary::bits_of_f32(r);
        }
        let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    // f32x4 / i32x4 conversions (248..255)
    if sub >= 248 && sub <= 255 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 248 || sub == 249 {
            var out: u32[4] = [0; 4];
            for i in 4 {
                let f = binary::f32_of_bits(v128_get_u32(lo, hi, i));
                out[i] = if sub == 248 { f32_trunc_sat_s(f) } else { f32_trunc_sat_u(f) };
            }
            let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
            vm_push(vm, rlo); vm_push(vm, rhi); return true;
        }
        if sub == 250 || sub == 251 {
            var out: u32[4] = [0; 4];
            for i in 4 {
                let u = v128_get_u32(lo, hi, i);
                let f: f32 = if sub == 250 { (u as! i32) as f32 } else { u as f32 };
                out[i] = binary::bits_of_f32(f);
            }
            let rlo, rhi = v128_pack_u32(out[0], out[1], out[2], out[3]);
            vm_push(vm, rlo); vm_push(vm, rhi); return true;
        }
        if sub == 252 || sub == 253 {
            let d0 = f64_from_u64(lo); let d1 = f64_from_u64(hi);
            let l0 = if sub == 252 { f64_trunc_sat_s32(d0) } else { f64_trunc_sat_u32(d0) };
            let l1 = if sub == 252 { f64_trunc_sat_s32(d1) } else { f64_trunc_sat_u32(d1) };
            let rlo, rhi = v128_pack_u32(l0, l1, 0, 0);
            vm_push(vm, rlo); vm_push(vm, rhi); return true;
        }
        if sub == 254 || sub == 255 {
            let l0 = v128_get_u32(lo, hi, 0);
            let l1 = v128_get_u32(lo, hi, 1);
            let d0: f64 = if sub == 254 { (l0 as! i32) as f64 } else { l0 as f64 };
            let d1: f64 = if sub == 254 { (l1 as! i32) as f64 } else { l1 as f64 };
            vm_push(vm, u64_from_f64(d0)); vm_push(vm, u64_from_f64(d1)); return true;
        }
    }
    // f64x2 unary/binary/promote/demote
    if sub == 94 {
        // f32x4.demote_f64x2_zero
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        let l0 = binary::bits_of_f32(f64_from_u64(lo) as! f32);
        let l1 = binary::bits_of_f32(f64_from_u64(hi) as! f32);
        let rlo, rhi = v128_pack_u32(l0, l1, 0, 0);
        vm_push(vm, rlo); vm_push(vm, rhi); return true;
    }
    if sub == 95 {
        // f64x2.promote_low_f32x4
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        let d0 = binary::f32_of_bits(v128_get_u32(lo, hi, 0)) as f64;
        let d1 = binary::f32_of_bits(v128_get_u32(lo, hi, 1)) as f64;
        vm_push(vm, u64_from_f64(d0)); vm_push(vm, u64_from_f64(d1)); return true;
    }
    if sub == 116 || sub == 117 || sub == 122 || sub == 148 || sub == 236 || sub == 237 || sub == 239 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        let a0 = f64_from_u64(lo); let a1 = f64_from_u64(hi);
        if sub == 116 { vm_push(vm, u64_from_f64(ceil(a0))); vm_push(vm, u64_from_f64(ceil(a1))); return true; }
        if sub == 117 { vm_push(vm, u64_from_f64(floor(a0))); vm_push(vm, u64_from_f64(floor(a1))); return true; }
        if sub == 122 { vm_push(vm, u64_from_f64(trunc(a0))); vm_push(vm, u64_from_f64(trunc(a1))); return true; }
        if sub == 148 { vm_push(vm, u64_from_f64(wasm_nearest_f64(a0))); vm_push(vm, u64_from_f64(wasm_nearest_f64(a1))); return true; }
        if sub == 236 { vm_push(vm, lo & 0x7fff_ffff_ffff_ffff); vm_push(vm, hi & 0x7fff_ffff_ffff_ffff); return true; }
        if sub == 237 { vm_push(vm, lo ^ 0x8000_0000_0000_0000); vm_push(vm, hi ^ 0x8000_0000_0000_0000); return true; }
        vm_push(vm, u64_from_f64(sqrt(a0))); vm_push(vm, u64_from_f64(sqrt(a1))); return true;
    }
    if sub >= 240 && sub <= 247 {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        let a0 = f64_from_u64(alo); let a1 = f64_from_u64(ahi);
        let b0 = f64_from_u64(blo); let b1 = f64_from_u64(bhi);
        var r0 = 0.0; var r1 = 0.0;
        if sub == 240 { r0 = a0 + b0; r1 = a1 + b1; }
        else if sub == 241 { r0 = a0 - b0; r1 = a1 - b1; }
        else if sub == 242 { r0 = a0 * b0; r1 = a1 * b1; }
        else if sub == 243 { r0 = a0 / b0; r1 = a1 / b1; }
        else if sub == 244 { r0 = wasm_min_f64(a0, b0); r1 = wasm_min_f64(a1, b1); }
        else if sub == 245 { r0 = wasm_max_f64(a0, b0); r1 = wasm_max_f64(a1, b1); }
        else if sub == 246 { r0 = if b0 < a0 { b0 } else { a0 }; r1 = if b1 < a1 { b1 } else { a1 }; }
        else { r0 = if a0 < b0 { b0 } else { a0 }; r1 = if a1 < b1 { b1 } else { a1 }; }
        vm_push(vm, u64_from_f64(r0)); vm_push(vm, u64_from_f64(r1)); return true;
    }
    // i64x2 ops (192..219)
    if sub == 192 || sub == 193 {
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        let s0 = lo as! i64; let s1 = hi as! i64;
        if sub == 192 {
            vm_push(vm, (if s0 < 0 { 0 - s0 } else { s0 }) as! u64);
            vm_push(vm, (if s1 < 0 { 0 - s1 } else { s1 }) as! u64);
            return true;
        }
        vm_push(vm, (0 - s0) as! u64); vm_push(vm, (0 - s1) as! u64); return true;
    }
    if sub == 203 || sub == 204 || sub == 205 {
        let sh = vm_pop(vm) & 63;
        let hi = vm_pop(vm); let lo = vm_pop(vm);
        if sub == 203 { vm_push(vm, lo << sh); vm_push(vm, hi << sh); return true; }
        if sub == 204 { vm_push(vm, ((lo as! i64) >> (sh as! i64)) as! u64); vm_push(vm, ((hi as! i64) >> (sh as! i64)) as! u64); return true; }
        vm_push(vm, lo >> sh); vm_push(vm, hi >> sh); return true;
    }
    if sub == 206 || sub == 209 || sub == 213 || (sub >= 214 && sub <= 219) {
        let bhi = vm_pop(vm); let blo = vm_pop(vm);
        let ahi = vm_pop(vm); let alo = vm_pop(vm);
        if sub == 206 { vm_push(vm, alo + blo); vm_push(vm, ahi + bhi); return true; }
        if sub == 209 { vm_push(vm, alo - blo); vm_push(vm, ahi - bhi); return true; }
        if sub == 213 { vm_push(vm, alo * blo); vm_push(vm, ahi * bhi); return true; }
        let a0 = alo as! i64; let a1 = ahi as! i64;
        let b0 = blo as! i64; let b1 = bhi as! i64;
        var c0 = false; var c1 = false;
        if sub == 214 { c0 = a0 == b0; c1 = a1 == b1; }
        else if sub == 215 { c0 = a0 != b0; c1 = a1 != b1; }
        else if sub == 216 { c0 = a0 < b0; c1 = a1 < b1; }
        else if sub == 217 { c0 = a0 > b0; c1 = a1 > b1; }
        else if sub == 218 { c0 = a0 <= b0; c1 = a1 <= b1; }
        else { c0 = a0 >= b0; c1 = a1 >= b1; }
        vm_push(vm, if c0 { 0xffff_ffff_ffff_ffff } else { 0 });
        vm_push(vm, if c1 { 0xffff_ffff_ffff_ffff } else { 0 });
        return true;
    }
    if sub == 101 || sub == 102 || sub == 133 || sub == 134 {
        vector_narrow(vm,sub); return true;
    }
    if (sub >= 124 && sub <= 127) || sub == 186 || sub == 274 || sub == 275 {
        vector_sum(vm,sub); return true;
    }
    if (sub >= 135 && sub <= 138) || (sub >= 156 && sub <= 159) ||
       (sub >= 167 && sub <= 170) || (sub >= 188 && sub <= 191) ||
       (sub >= 199 && sub <= 202) || (sub >= 220 && sub <= 223) {
        vector_widen(vm,sub); return true;
    }
    if (sub >= 96 && sub <= 98) || (sub >= 107 && sub <= 115) ||
       (sub >= 118 && sub <= 121) || sub == 123 || (sub >= 128 && sub <= 130) ||
       (sub >= 139 && sub <= 147) || (sub >= 149 && sub <= 153) || sub == 155 {
        vector_small(vm,sub); return true;
    }
    if sub >= 261 && sub <= 264 { vector_madd(vm,sub); return true; }
    return simd_fault(vm,m,pc_ref,"unsupported SIMD128 opcode");
}

// Instantiates a decoded WasmModule into WasmVm and runs its start function if present.
fn vm_instantiate(vm: WasmVm&, m: const WasmModule&, initial_slots: i64 = 65536) -> bool {
    if m.metadata_only {
        vm.trap_msg.clear();
        vm.trap_msg.append("module has no interpreter bytecode");
        return false;
    }
    vm.status = VM_OK;
    vm.trap_msg.clear();
    vm.stack.clear();
    vm.sp = 0;
    vm.frames.clear();
    vm.mem.clear();
    vm.mem_pages = 0;
    vm.mem_max = m.mem_max;
    vm.globals_lo.clear();
    vm.globals_hi.clear();
    vm.table_data.clear();
    vm.table_off.clear();
    vm.table_len.clear();
    vm.table_max.clear();
    vm.data_dropped.clear();
    vm.elem_dropped.clear();
    vm.yield_func_idx = -1;
    vm.yield_arg_count = 0;
    vm.yield_args.clear();
    vm.steps = 0;
    vm.next_poll = if vm.deadline_ns > 0 { 1 } else { 0 };

    vm_ensure_stack(vm, initial_slots);

    // Initialize linear memory
    if m.has_mem && mem_grow(vm, m.mem_min) < 0 {
        let _ = vm_trap(vm, m, "initial memory pages exceed limit");
        return false;
    }

    // Initialize globals
    for g in m.globals {
        vm.globals_lo.push(g.init_lo);
        vm.globals_hi.push(g.init_hi);
    }

    // Initialize tables
    for t in m.tables {
        let off = vm.table_data.len;
        vm.table_off.push(off);
        vm.table_len.push(t.min);
        vm.table_max.push(t.max);
        for _ in t.min {
            vm.table_data.push(0);
        }
    }

    // Apply active element segments
    for seg in m.elem_segs {
        if seg.active {
            if seg.table_idx < 0 || seg.table_idx >= vm.table_len.len {
                let _ = vm_trap(vm, m, "elem segment table index OOB");
                return false;
            }
            let tlen = vm.table_len[seg.table_idx];
            if seg.offset < 0 || seg.offset + seg.vals_len > tlen {
                let _ = vm_trap(vm, m, "elem segment out of table bounds");
                return false;
            }
            let base = vm.table_off[seg.table_idx] + seg.offset;
            for i in seg.vals_len {
                vm.table_data[base + i] = m.elem_vals[seg.vals_start + i];
            }
            vm.elem_dropped.push(1);
        } else {
            vm.elem_dropped.push(0);
        }
    }

    // Apply active data segments
    for seg in m.data_segs {
        if seg.active {
            if seg.offset < 0 || seg.offset + seg.data_len > vm.mem.len {
                let _ = vm_trap(vm, m, "data segment out of memory bounds");
                return false;
            }
            for i in seg.data_len {
                vm.mem[seg.offset + i] = m.data_bytes[seg.data_start + i];
            }
            vm.data_dropped.push(1);
        } else {
            vm.data_dropped.push(0);
        }
    }

    // Run start function if present
    if m.has_start {
        var empty_args: u64[>..] = [];
        var empty_res: u64[>..] = [];
        let st = vm_call_nested(vm, m, m.start_func, empty_args, empty_res);
        if st != VM_DONE {
            return false;
        }
    }
    return true;
}

// Executes bytecode until frames.len == stop_depth, a host import call yields, or a trap occurs.
fn vm_run(vm: WasmVm&, m: const WasmModule&, stop_depth: i64) -> i64 {
    if vm.turn_ns > 0 {
        vm.deadline_ns = clock_ns()+vm.turn_ns;
        vm.next_poll = vm.steps+1;
    }
    if !vm.sampling.active { return vm_execute(vm,m,stop_depth); }
    vm.sampling.due = clock_ns()+vm.sampling.remaining;
    vm.next_poll = vm.steps+1;
    let result = vm_execute(vm,m,stop_depth);
    // Pause the sample clock across host calls, including paused sessions.
    let now = clock_ns();
    if now >= vm.sampling.due {
        sample_stack(vm.profile,vm.frames);
        vm.sampling.due = now+SAMPLE_NS;
    }
    vm.sampling.remaining = vm.sampling.due-now;
    return result;
}

// Keep a local stack cursor across the most common instructions. Yield
// before the next poll, stack growth, a word access that would trap,
// or any instruction handled by vm_execute. No call may resize the stack
// while this slice is live. Each completed instruction advances ticks once.
fn vm_scalars(vm: WasmVm&, code: const u32[:], fp: i64, pos: i64) -> i64 {
    var pc = pos;
    var sp = vm.sp;
    var stack = vm.stack[..];
    var ticks = vm.steps;
    // A zero next_poll disables polling. Unsigned subtraction wraps to u64::MAX.
    let limit = vm.next_poll-1;
    while ticks != limit && sp < stack.len {
        let op = code[pc];
        if op == 0x20 {
            stack[sp] = stack[fp+(code[pc+1] as i64)];
            sp += 1;
            pc += 2;
        } else if op == 0x21 {
            sp -= 1;
            stack[fp+(code[pc+1] as i64)] = stack[sp];
            pc += 2;
        } else if op == 0x41 || op == 0x43 {
            stack[sp] = code[pc+1] as u64;
            sp += 1;
            pc += 2;
        } else if op == 0x22 {
            stack[fp+(code[pc+1] as i64)] = stack[sp-1];
            pc += 2;
        } else if op == 0x6a {
            sp -= 1;
            stack[sp-1] = (stack[sp-1] + stack[sp]) & 0xffff_ffff;
            pc += 1;
        } else if op == 0x28 || op == 0x2a {
            let addr = (u32v(stack[sp-1]) as i64) + (code[pc+1] as i64);
            if addr+4 > vm.mem.len { break; }
            stack[sp-1] = mem_r32(vm.mem,addr) as u64;
            pc += 2;
        } else if op == OP_SYN_JMP_ZERO {
            sp -= 1;
            pc = if u32v(stack[sp]) == 0 { code[pc+1] as i64 } else { pc+2 };
        } else if op == 0x45 {
            stack[sp-1] = if u32v(stack[sp-1]) == 0 { 1 } else { 0 };
            pc += 1;
        } else if op == 0x36 || op == 0x38 {
            let addr = (u32v(stack[sp-2]) as i64) + (code[pc+1] as i64);
            if addr+4 > vm.mem.len { break; }
            mem_w32(vm.mem,addr,stack[sp-1] as! u32);
            sp -= 2;
            pc += 2;
        } else if op >= 0x71 && op <= 0x74 {
            sp -= 1;
            let a = u32v(stack[sp-1]);
            let b = u32v(stack[sp]);
            if op == 0x71 { stack[sp-1] = a & b; }
            else if op == 0x72 { stack[sp-1] = a | b; }
            else if op == 0x73 { stack[sp-1] = a ^ b; }
            else { stack[sp-1] = (a << (b & 31)) & 0xffff_ffff; }
            pc += 1;
        } else if op == OP_SYN_BR_IF {
            sp -= 1;
            if u32v(stack[sp]) != 0 {
                let arity = code[pc+2] as i64;
                let dst = fp + (code[pc+3] as i64);
                if dst != sp-arity {
                    for i in arity { stack[dst+i] = stack[sp-arity+i]; }
                }
                sp = dst + arity;
                pc = code[pc+1] as i64;
            } else { pc += 4; }
        } else if op >= 0x46 && op <= 0x4f {
            sp -= 1;
            let a = stack[sp-1]; let b = stack[sp];
            let au = u32v(a); let bu = u32v(b);
            let as_ = s32(a); let bs_ = s32(b);
            var r = false;
            if op == 0x46 { r = au == bu; }
            else if op == 0x47 { r = au != bu; }
            else if op == 0x48 { r = as_ < bs_; }
            else if op == 0x49 { r = au < bu; }
            else if op == 0x4a { r = as_ > bs_; }
            else if op == 0x4b { r = au > bu; }
            else if op == 0x4c { r = as_ <= bs_; }
            else if op == 0x4d { r = au <= bu; }
            else if op == 0x4e { r = as_ >= bs_; }
            else { r = au >= bu; }
            stack[sp-1] = if r { 1 } else { 0 };
            pc += 1;
        } else if op == 0x1b {
            sp -= 2;
            if u32v(stack[sp+1]) == 0 { stack[sp-1] = stack[sp]; }
            pc += 1;
        } else if op >= 0x92 && op <= 0x94 {
            sp -= 1;
            let a = f32_from_u64(stack[sp-1]);
            let b = f32_from_u64(stack[sp]);
            if op == 0x92 { stack[sp-1] = u64_from_f32(a+b); }
            else if op == 0x93 { stack[sp-1] = u64_from_f32(a-b); }
            else { stack[sp-1] = u64_from_f32(a*b); }
            pc += 1;
        } else { break; }
        ticks += 1;
    }
    vm.steps = ticks;
    vm.sp = sp;
    return pc;
}

fn vm_execute(vm: WasmVm&, m: const WasmModule&, stop_depth: i64) -> i64 {
    let code = m.code;
    vm.status = VM_OK;

    while vm.frames.len > stop_depth {
        let f_top = vm.frames.len - 1;
        var pc = vm.frames[f_top].pc;
        let fp = vm.frames[f_top].fp;
        // Count nonzero requests at the guest's declared allocator entry.
        // This covers direct, indirect, tail and host calls without rewriting Wasm.
        if vm.trace_allocator == vm.frames[f_top].func_idx && pc == m.funcs[vm.trace_allocator].code_start {
            let bytes = (vm.stack[fp]&0xffffffff) as i64;
            if bytes > 0 { vm.trace_bytes += bytes; vm.trace_allocations += 1; }
        }

        loop {
            pc = vm_scalars(vm,code,fp,pc);
            if vm.steps+1 == vm.next_poll {
                let now = clock_ns();
                if vm.deadline_ns > 0 && now >= vm.deadline_ns {
                    vm.steps += 1;
                    return vm_trap(vm,m,"execution deadline exceeded");
                }
                if vm.sampling.active {
                    if now >= vm.sampling.due {
                        sample_stack(vm.profile,vm.frames);
                        vm.sampling.due = now+SAMPLE_NS;
                    }
                    vm.next_poll += 1024;
                } else { vm.next_poll += 16384; }
                continue;
            }
            if vm.sp >= vm.stack.len {
                vm_ensure_stack(vm,vm.sp+64);
                continue;
            }
            // vm_scalars stopped before this instruction. Account for it here.
            let op = code[pc];
            pc += 1;
            vm.steps += 1;
            if op == 0x6b {
                // i32.sub
                let b = vm_pop(vm); let a = vm_pop(vm);
                vm_push(vm, (a - b) & 0xffff_ffff);
            } else if op == 0x6c {
                // i32.mul
                let b = vm_pop(vm); let a = vm_pop(vm);
                vm_push(vm, (a * b) & 0xffff_ffff);
            } else if op == 0x28 || op == 0x2a {
                // In-range word loads have already run in vm_scalars.
                vm.frames[f_top].pc = pc+1;
                vm.sp -= 1;
                return vm_trap(vm,m,if op == 0x28 { "i32.load out of bounds" } else { "f32.load out of bounds" });
            } else if op == 0x36 || op == 0x38 {
                vm.frames[f_top].pc = pc+1;
                vm.sp -= 2;
                return vm_trap(vm,m,if op == 0x36 { "i32.store out of bounds" } else { "f32.store out of bounds" });
            } else if op == OP_SYN_JMP {
                pc = code[pc] as i64;
            } else if op == OP_SYN_BR {
                let target = code[pc] as i64;
                let arity = code[pc + 1] as i64;
                let height = code[pc + 2] as i64;
                let dst = fp + height;
                let src_base = vm.sp - arity;
                if dst != src_base {
                    for i in arity {
                        vm.stack[dst + i] = vm.stack[src_base + i];
                    }
                }
                vm.sp = dst + arity;
                pc = target;
            } else if op == OP_SYN_BR_TABLE {
                let cnt = code[pc] as i64;
                let idx_u = vm_pop(vm) & 0xffff_ffff;
                let sel: i64 = if idx_u >= (cnt as u64) { cnt } else { idx_u as i64 };
                let entry = pc + 1 + sel * 3;
                let target = code[entry] as i64;
                let arity = code[entry + 1] as i64;
                let height = code[entry + 2] as i64;
                let dst = fp + height;
                let src_base = vm.sp - arity;
                if dst != src_base {
                    for i in arity {
                        vm.stack[dst + i] = vm.stack[src_base + i];
                    }
                }
                vm.sp = dst + arity;
                pc = target;
            } else if op == OP_SYN_RET {
                let rslots = code[pc] as i64;
                let src_base = vm.sp - rslots;
                if fp != src_base {
                    for i in rslots {
                        vm.stack[fp + i] = vm.stack[src_base + i];
                    }
                }
                vm.sp = fp + rslots;
                vm.frames.pop();
                break;
            } else if op == 0x10 || op == OP_SYN_CALL_RET {
                let fidx = code[pc] as i64; pc += 1;
                vm.frames[f_top].pc = pc;
                let f = m.funcs[fidx];
                if f.is_import {
                    vm.yield_func_idx = fidx;
                    vm.yield_arg_count = f.param_slots;
                    vm.yield_args.clear();
                    let base = vm.sp - f.param_slots;
                    for i in f.param_slots {
                        vm.yield_args.push(vm.stack[base + i]);
                    }
                    vm.sp = base;
                    if op == OP_SYN_CALL_RET {
                        vm.frames.pop();
                    }
                    vm.status = VM_YIELD_HOST;
                    return VM_YIELD_HOST;
                }
                if op == OP_SYN_CALL_RET {
                    let src_base = vm.sp - f.param_slots;
                    vm_ensure_stack(vm, fp + f.local_slots + 64);
                    if fp != src_base {
                        for i in f.param_slots {
                            vm.stack[fp + i] = vm.stack[src_base + i];
                        }
                    }
                    for i in f.param_slots..f.local_slots {
                        vm.stack[fp + i] = 0;
                    }
                    vm.sp = fp + f.local_slots;
                    vm.frames[f_top] = VmFrame { func_idx: fidx, pc: f.code_start, fp: fp };
                    break;
                }
                if vm.frames.len >= MAX_CALL_FRAMES {
                    return vm_trap(vm, m, "call stack exhausted");
                }
                let new_fp = vm.sp - f.param_slots;
                vm_ensure_stack(vm, new_fp + f.local_slots + 64);
                for i in f.param_slots..f.local_slots {
                    vm.stack[new_fp + i] = 0;
                }
                vm.sp = new_fp + f.local_slots;
                vm.frames.push(VmFrame { func_idx: fidx, pc: f.code_start, fp: new_fp });
                break;
            } else if op == 0x11 || op == OP_SYN_CALL_IND_RET {
                let tidx = code[pc] as i64;
                let tbl = code[pc + 1] as i64;
                pc += 2;
                vm.frames[f_top].pc = pc;
                let elem_u = vm_pop(vm) & 0xffff_ffff;
                if tbl < 0 || tbl >= vm.table_len.len || elem_u >= (vm.table_len[tbl] as u64) {
                    return vm_trap(vm, m, "call_indirect table index out of bounds");
                }
                let entry = vm.table_data[vm.table_off[tbl] + (elem_u as i64)];
                if entry == 0 {
                    return vm_trap(vm, m, "call_indirect uninitialized table element");
                }
                let fidx = (entry - 1) as i64;
                if fidx < 0 || fidx >= m.funcs.len {
                    return vm_trap(vm, m, "call_indirect invalid function reference");
                }
                let f = m.funcs[fidx];
                if !vm_types_equal(m, tidx, f.type_idx) {
                    return vm_trap(vm, m, "call_indirect signature mismatch");
                }
                if f.is_import {
                    vm.yield_func_idx = fidx;
                    vm.yield_arg_count = f.param_slots;
                    vm.yield_args.clear();
                    let base = vm.sp - f.param_slots;
                    for i in f.param_slots {
                        vm.yield_args.push(vm.stack[base + i]);
                    }
                    vm.sp = base;
                    if op == OP_SYN_CALL_IND_RET { vm.frames.pop(); }
                    vm.status = VM_YIELD_HOST;
                    return VM_YIELD_HOST;
                }
                if op == OP_SYN_CALL_IND_RET {
                    let src_base = vm.sp - f.param_slots;
                    vm_ensure_stack(vm, fp + f.local_slots + 64);
                    if fp != src_base {
                        for i in f.param_slots {
                            vm.stack[fp + i] = vm.stack[src_base + i];
                        }
                    }
                    for i in f.param_slots..f.local_slots {
                        vm.stack[fp + i] = 0;
                    }
                    vm.sp = fp + f.local_slots;
                    vm.frames[f_top] = VmFrame { func_idx: fidx, pc: f.code_start, fp: fp };
                    break;
                }
                if vm.frames.len >= MAX_CALL_FRAMES {
                    return vm_trap(vm, m, "call stack exhausted");
                }
                let new_fp = vm.sp - f.param_slots;
                vm_ensure_stack(vm, new_fp + f.local_slots + 64);
                for i in f.param_slots..f.local_slots {
                    vm.stack[new_fp + i] = 0;
                }
                vm.sp = new_fp + f.local_slots;
                vm.frames.push(VmFrame { func_idx: fidx, pc: f.code_start, fp: new_fp });
                break;
            } else if op == 0x00 {
                vm.frames[f_top].pc = pc;
                return vm_trap(vm, m, "unreachable");
            } else if op == 0x1a {
                vm.sp -= 1;
            } else if op == OP_SYN_DROP2 {
                vm.sp -= 2;
            } else if op == OP_SYN_SELECT2 {
                let c = vm_pop(vm) & 0xffff_ffff;
                let b_hi = vm_pop(vm); let b_lo = vm_pop(vm);
                let a_hi = vm_pop(vm); let a_lo = vm_pop(vm);
                if c != 0 { vm_push(vm, a_lo); vm_push(vm, a_hi); }
                else { vm_push(vm, b_lo); vm_push(vm, b_hi); }
            } else if op == OP_SYN_LGET2 {
                let slot = code[pc] as i64; pc += 1;
                vm_push(vm, vm.stack[fp + slot]);
                vm_push(vm, vm.stack[fp + slot + 1]);
            } else if op == OP_SYN_LSET2 {
                let slot = code[pc] as i64; pc += 1;
                vm.stack[fp + slot + 1] = vm_pop(vm);
                vm.stack[fp + slot] = vm_pop(vm);
            } else if op == OP_SYN_LTEE2 {
                let slot = code[pc] as i64; pc += 1;
                vm.stack[fp + slot] = vm.stack[vm.sp - 2];
                vm.stack[fp + slot + 1] = vm.stack[vm.sp - 1];
            } else if op == 0x23 {
                let gidx = code[pc] as i64; pc += 1;
                vm_push(vm, vm.globals_lo[gidx]);
            } else if op == 0x24 {
                let gidx = code[pc] as i64; pc += 1;
                vm.globals_lo[gidx] = vm_pop(vm);
            } else if op == OP_SYN_GGET2 {
                let gidx = code[pc] as i64; pc += 1;
                vm_push(vm, vm.globals_lo[gidx]);
                vm_push(vm, vm.globals_hi[gidx]);
            } else if op == OP_SYN_GSET2 {
                let gidx = code[pc] as i64; pc += 1;
                vm.globals_hi[gidx] = vm_pop(vm);
                vm.globals_lo[gidx] = vm_pop(vm);
            } else if op == 0x25 {
                let tbl = code[pc] as i64; pc += 1;
                let idx = vm_pop(vm) & 0xffff_ffff;
                if tbl < 0 || tbl >= vm.table_len.len || idx >= (vm.table_len[tbl] as u64) {
                    vm.frames[f_top].pc = pc;
                    return vm_trap(vm, m, "table.get out of bounds");
                }
                vm_push(vm, vm.table_data[vm.table_off[tbl] + (idx as i64)]);
            } else if op == 0x26 {
                let tbl = code[pc] as i64; pc += 1;
                let val = vm_pop(vm);
                let idx = vm_pop(vm) & 0xffff_ffff;
                if tbl < 0 || tbl >= vm.table_len.len || idx >= (vm.table_len[tbl] as u64) {
                    vm.frames[f_top].pc = pc;
                    return vm_trap(vm, m, "table.set out of bounds");
                }
                vm.table_data[vm.table_off[tbl] + (idx as i64)] = val;
            } else if op == 0xd0 {
                vm_push(vm, 0);
            } else if op == 0xd1 {
                let r = vm_pop(vm);
                vm_push(vm, if r == 0 { 1 } else { 0 });
            } else if op == 0xd2 {
                let fidx = code[pc] as u64; pc += 1;
                vm_push(vm, fidx + 1);
            } else if op == 0x42 || op == 0x44 {
                let lo = code[pc] as u64;
                let hi = code[pc + 1] as u64;
                pc += 2;
                vm_push(vm, lo | (hi << 32));
            } else if op >= 0x28 && op <= 0x35 {
                // Other loads
                let off = code[pc] as i64; pc += 1;
                let addr = u32v(vm_pop(vm)) as i64 + off;
                let sz: i64 = if op == 0x29 || op == 0x2b { 8 }
                              else if op == 0x2c || op == 0x2d || op == 0x30 || op == 0x31 { 1 }
                              else if op == 0x2e || op == 0x2f || op == 0x32 || op == 0x33 { 2 }
                              else { 4 };
                if addr < 0 || addr + sz > vm.mem.len {
                    vm.frames[f_top].pc = pc;
                    return vm_trap(vm, m, "memory load out of bounds");
                }
                if op == 0x29 || op == 0x2b { vm_push(vm, mem_r64(vm.mem, addr)); }
                else if op == 0x2c { vm_push(vm, ((vm.mem[addr] as! i8) as i32 as! u32) as u64); }
                else if op == 0x2d { vm_push(vm, vm.mem[addr] as u64); }
                else if op == 0x2e { vm_push(vm, ((mem_r16(vm.mem, addr) as! i16) as i32 as! u32) as u64); }
                else if op == 0x2f { vm_push(vm, mem_r16(vm.mem, addr) as u64); }
                else if op == 0x30 { vm_push(vm, ((vm.mem[addr] as! i8) as i64) as! u64); }
                else if op == 0x31 { vm_push(vm, vm.mem[addr] as u64); }
                else if op == 0x32 { vm_push(vm, ((mem_r16(vm.mem, addr) as! i16) as i64) as! u64); }
                else if op == 0x33 { vm_push(vm, mem_r16(vm.mem, addr) as u64); }
                else if op == 0x34 { vm_push(vm, ((mem_r32(vm.mem, addr) as! i32) as i64) as! u64); }
                else { vm_push(vm, mem_r32(vm.mem, addr) as u64); }
            } else if op >= 0x36 && op <= 0x3e {
                // Other stores
                let off = code[pc] as i64; pc += 1;
                let val = vm_pop(vm);
                let addr = u32v(vm_pop(vm)) as i64 + off;
                let sz: i64 = if op == 0x37 || op == 0x39 { 8 }
                              else if op == 0x3a || op == 0x3c { 1 }
                              else if op == 0x3b || op == 0x3d { 2 }
                              else { 4 };
                if addr < 0 || addr + sz > vm.mem.len {
                    vm.frames[f_top].pc = pc;
                    return vm_trap(vm, m, "memory store out of bounds");
                }
                if op == 0x37 || op == 0x39 { mem_w64(vm.mem, addr, val); }
                else if op == 0x3a || op == 0x3c { vm.mem[addr] = (val & 0xff) as! u8; }
                else if op == 0x3b || op == 0x3d { mem_w16(vm.mem, addr, (val & 0xffff) as! u32); }
                else { mem_w32(vm.mem, addr, (val & 0xffff_ffff) as! u32); }
            } else if op == 0x3f {
                vm_push(vm, vm.mem_pages as! u64);
            } else if op == 0x40 {
                let delta = u32v(vm_pop(vm)) as i64;
                let old = mem_grow(vm, delta);
                vm_push(vm, (old as! u32) as u64);
            } else if op >= 0x50 && op <= 0x5a {
                // i64 comparisons
                if op == 0x50 {
                    let a = vm_pop(vm);
                    vm_push(vm, if a == 0 { 1 } else { 0 });
                } else {
                    let b = vm_pop(vm); let a = vm_pop(vm);
                    let as_ = a as! i64; let bs_ = b as! i64;
                    var r = false;
                    if op == 0x51 { r = a == b; }
                    else if op == 0x52 { r = a != b; }
                    else if op == 0x53 { r = as_ < bs_; }
                    else if op == 0x54 { r = a < b; }
                    else if op == 0x55 { r = as_ > bs_; }
                    else if op == 0x56 { r = a > b; }
                    else if op == 0x57 { r = as_ <= bs_; }
                    else if op == 0x58 { r = a <= b; }
                    else if op == 0x59 { r = as_ >= bs_; }
                    else { r = a >= b; }
                    vm_push(vm, if r { 1 } else { 0 });
                }
            } else if op >= 0x5b && op <= 0x60 {
                let bf = f32_from_u64(vm_pop(vm)); let af = f32_from_u64(vm_pop(vm));
                var r = false;
                if op == 0x5b { r = af == bf; }
                else if op == 0x5c { r = af != bf; }
                else if op == 0x5d { r = af < bf; }
                else if op == 0x5e { r = af > bf; }
                else if op == 0x5f { r = af <= bf; }
                else { r = af >= bf; }
                vm_push(vm, if r { 1 } else { 0 });
            } else if op >= 0x61 && op <= 0x66 {
                let bf = f64_from_u64(vm_pop(vm)); let af = f64_from_u64(vm_pop(vm));
                var r = false;
                if op == 0x61 { r = af == bf; }
                else if op == 0x62 { r = af != bf; }
                else if op == 0x63 { r = af < bf; }
                else if op == 0x64 { r = af > bf; }
                else if op == 0x65 { r = af <= bf; }
                else { r = af >= bf; }
                vm_push(vm, if r { 1 } else { 0 });
            } else if op >= 0x67 && op <= 0x78 {
                // i32 arithmetic & bit ops
                if op == 0x67 {
                    let x = u32v(vm_pop(vm));
                    vm_push(vm, if x == 0 { 32 } else { (clz(x) - 32) as! u64 });
                } else if op == 0x68 {
                    let x = u32v(vm_pop(vm));
                    vm_push(vm, if x == 0 { 32 } else { ctz(x) as! u64 });
                } else if op == 0x69 {
                    let x = u32v(vm_pop(vm));
                    vm_push(vm, popcount(x) as! u64);
                } else {
                    let b = vm_pop(vm); let a = vm_pop(vm);
                    let au = u32v(a); let bu = u32v(b);
                    let as_ = s32(a); let bs_ = s32(b);
                    if op == 0x6d {
                        if bs_ == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "integer divide by zero"); }
                        if as_ == -2147483648 && bs_ == -1 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "integer overflow"); }
                        vm_push(vm, ((as_ / bs_) as! u32) as u64);
                    } else if op == 0x6e {
                        if bu == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "integer divide by zero"); }
                        vm_push(vm, au / bu);
                    } else if op == 0x6f {
                        if bs_ == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "integer divide by zero"); }
                        // Wasm rem_s follows truncating division. Goose % is Euclidean.
                        vm_push(vm, (rem(as_, bs_) as! u32) as u64);
                    } else if op == 0x70 {
                        if bu == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "integer divide by zero"); }
                        vm_push(vm, au % bu);
                    } else if op == 0x75 { vm_push(vm, (((as_ as! i32) >> ((bu & 31) as! i32)) as! u32) as u64); }
                    else if op == 0x76 { vm_push(vm, au >> (bu & 31)); }
                    else if op == 0x77 {
                        let s = bu & 31;
                        vm_push(vm, ((au << s) | (au >> ((32 - s) & 31))) & 0xffff_ffff);
                    } else {
                        let s = bu & 31;
                        vm_push(vm, ((au >> s) | (au << ((32 - s) & 31))) & 0xffff_ffff);
                    }
                }
            } else if op >= 0x79 && op <= 0x8a {
                // i64 arithmetic & bit ops
                if op == 0x79 { let x = vm_pop(vm); vm_push(vm, if x == 0 { 64 } else { clz(x) as! u64 }); }
                else if op == 0x7a { let x = vm_pop(vm); vm_push(vm, if x == 0 { 64 } else { ctz(x) as! u64 }); }
                else if op == 0x7b { let x = vm_pop(vm); vm_push(vm, popcount(x) as! u64); }
                else {
                    let b = vm_pop(vm); let a = vm_pop(vm);
                    let as_ = a as! i64; let bs_ = b as! i64;
                    if op == 0x7c { vm_push(vm, a + b); }
                    else if op == 0x7d { vm_push(vm, a - b); }
                    else if op == 0x7e { vm_push(vm, a * b); }
                    else if op == 0x7f {
                        if bs_ == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "i64 divide by zero"); }
                        if a == 0x8000_0000_0000_0000 && bs_ == -1 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "i64 overflow"); }
                        vm_push(vm, (as_ / bs_) as! u64);
                    } else if op == 0x80 {
                        if b == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "i64 divide by zero"); }
                        vm_push(vm, a / b);
                    } else if op == 0x81 {
                        if bs_ == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "i64 divide by zero"); }
                        vm_push(vm, rem(as_, bs_) as! u64);
                    } else if op == 0x82 {
                        if b == 0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "i64 divide by zero"); }
                        vm_push(vm, a % b);
                    } else if op == 0x83 { vm_push(vm, a & b); }
                    else if op == 0x84 { vm_push(vm, a | b); }
                    else if op == 0x85 { vm_push(vm, a ^ b); }
                    else if op == 0x86 { vm_push(vm, a << (b & 63)); }
                    else if op == 0x87 { vm_push(vm, (as_ >> ((b & 63) as! i64)) as! u64); }
                    else if op == 0x88 { vm_push(vm, a >> (b & 63)); }
                    else if op == 0x89 { let s = b & 63; vm_push(vm, (a << s) | (a >> ((64 - s) & 63))); }
                    else { let s = b & 63; vm_push(vm, (a >> s) | (a << ((64 - s) & 63))); }
                }
            } else if op >= 0x8b && op <= 0x98 {
                // f32 ops
                if op <= 0x91 {
                    let bits = vm_pop(vm);
                    let f = f32_from_u64(bits);
                    if op == 0x8b { vm_push(vm, bits & 0x7fff_ffff); }
                    else if op == 0x8c { vm_push(vm, (bits ^ 0x8000_0000) & 0xffff_ffff); }
                    else if op == 0x8d { vm_push(vm, u64_from_f32(ceil(f))); }
                    else if op == 0x8e { vm_push(vm, u64_from_f32(floor(f))); }
                    else if op == 0x8f { vm_push(vm, u64_from_f32(trunc(f))); }
                    else if op == 0x90 { vm_push(vm, u64_from_f32(wasm_nearest_f32(f))); }
                    else { vm_push(vm, u64_from_f32(sqrt(f))); }
                } else {
                    let bb = vm_pop(vm); let ab = vm_pop(vm);
                    let af = f32_from_u64(ab); let bf = f32_from_u64(bb);
                    if op == 0x95 { vm_push(vm, u64_from_f32(af / bf)); }
                    else if op == 0x96 { vm_push(vm, u64_from_f32(wasm_min_f32(af, bf))); }
                    else if op == 0x97 { vm_push(vm, u64_from_f32(wasm_max_f32(af, bf))); }
                    else { vm_push(vm, (ab & 0x7fff_ffff) | (bb & 0x8000_0000)); }
                }
            } else if op >= 0x99 && op <= 0xa6 {
                // f64 ops
                if op <= 0x9f {
                    let bits = vm_pop(vm);
                    let f = f64_from_u64(bits);
                    if op == 0x99 { vm_push(vm, bits & 0x7fff_ffff_ffff_ffff); }
                    else if op == 0x9a { vm_push(vm, bits ^ 0x8000_0000_0000_0000); }
                    else if op == 0x9b { vm_push(vm, u64_from_f64(ceil(f))); }
                    else if op == 0x9c { vm_push(vm, u64_from_f64(floor(f))); }
                    else if op == 0x9d { vm_push(vm, u64_from_f64(trunc(f))); }
                    else if op == 0x9e { vm_push(vm, u64_from_f64(wasm_nearest_f64(f))); }
                    else { vm_push(vm, u64_from_f64(sqrt(f))); }
                } else {
                    let bb = vm_pop(vm); let ab = vm_pop(vm);
                    let af = f64_from_u64(ab); let bf = f64_from_u64(bb);
                    if op == 0xa0 { vm_push(vm, u64_from_f64(af + bf)); }
                    else if op == 0xa1 { vm_push(vm, u64_from_f64(af - bf)); }
                    else if op == 0xa2 { vm_push(vm, u64_from_f64(af * bf)); }
                    else if op == 0xa3 { vm_push(vm, u64_from_f64(af / bf)); }
                    else if op == 0xa4 { vm_push(vm, u64_from_f64(wasm_min_f64(af, bf))); }
                    else if op == 0xa5 { vm_push(vm, u64_from_f64(wasm_max_f64(af, bf))); }
                    else { vm_push(vm, (ab & 0x7fff_ffff_ffff_ffff) | (bb & 0x8000_0000_0000_0000)); }
                }
            } else if op >= 0xa7 && op <= 0xc4 {
                // Conversions & sign extensions
                let x = vm_pop(vm);
                if op == 0xa7 { vm_push(vm, x & 0xffff_ffff); }
                else if op == 0xa8 {
                    let f = f32_from_u64(x);
                    if f != f || f >= 2147483648.0 || f < -2147483648.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i32.trunc_f32_s"); }
                    vm_push(vm, ((trunc(f as f64) as! i32) as! u32) as u64);
                } else if op == 0xa9 {
                    let f = f32_from_u64(x);
                    if f != f || f >= 4294967296.0 || f <= -1.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i32.trunc_f32_u"); }
                    vm_push(vm, (trunc(f as f64) as! u32) as u64);
                } else if op == 0xaa {
                    let f = f64_from_u64(x);
                    if f != f || f >= 2147483648.0 || f <= -2147483649.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i32.trunc_f64_s"); }
                    vm_push(vm, ((trunc(f) as! i32) as! u32) as u64);
                } else if op == 0xab {
                    let f = f64_from_u64(x);
                    if f != f || f >= 4294967296.0 || f <= -1.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i32.trunc_f64_u"); }
                    vm_push(vm, (trunc(f) as! u32) as u64);
                } else if op == 0xac { vm_push(vm, s32(x) as! u64); }
                else if op == 0xad { vm_push(vm, x & 0xffff_ffff); }
                else if op == 0xae {
                    let f = f32_from_u64(x) as f64;
                    if f != f || f >= 9223372036854775808.0 || f < -9223372036854775808.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i64.trunc_f32_s"); }
                    vm_push(vm, (trunc(f) as! i64) as! u64);
                } else if op == 0xaf {
                    let f = f32_from_u64(x) as f64;
                    if f != f || f >= 18446744073709551616.0 || f <= -1.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i64.trunc_f32_u"); }
                    vm_push(vm, trunc(f) as! u64);
                } else if op == 0xb0 {
                    let f = f64_from_u64(x);
                    if f != f || f >= 9223372036854775808.0 || f < -9223372036854775808.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i64.trunc_f64_s"); }
                    vm_push(vm, (trunc(f) as! i64) as! u64);
                } else if op == 0xb1 {
                    let f = f64_from_u64(x);
                    if f != f || f >= 18446744073709551616.0 || f <= -1.0 { vm.frames[f_top].pc = pc; return vm_trap(vm, m, "invalid i64.trunc_f64_u"); }
                    vm_push(vm, trunc(f) as! u64);
                } else if op == 0xb2 { vm_push(vm, u64_from_f32(s32(x) as f32)); }
                else if op == 0xb3 { vm_push(vm, u64_from_f32(u32v(x) as f32)); }
                else if op == 0xb4 { vm_push(vm, u64_from_f32((x as! i64) as f32)); }
                else if op == 0xb5 { vm_push(vm, u64_from_f32(x as f32)); }
                else if op == 0xb6 { vm_push(vm, u64_from_f32(f64_from_u64(x) as! f32)); }
                else if op == 0xb7 { vm_push(vm, u64_from_f64(s32(x) as f64)); }
                else if op == 0xb8 { vm_push(vm, u64_from_f64(u32v(x) as f64)); }
                else if op == 0xb9 { vm_push(vm, u64_from_f64((x as! i64) as f64)); }
                else if op == 0xba { vm_push(vm, u64_from_f64(x as f64)); }
                else if op == 0xbb { vm_push(vm, u64_from_f64(f32_from_u64(x) as f64)); }
                else if op == 0xbc || op == 0xbe { vm_push(vm, x & 0xffff_ffff); }
                else if op == 0xbd || op == 0xbf { vm_push(vm, x); }
                else if op == 0xc0 { vm_push(vm, (((x as! u8) as! i8) as i32 as! u32) as u64); }
                else if op == 0xc1 { vm_push(vm, (((x as! u16) as! i16) as i32 as! u32) as u64); }
                else if op == 0xc2 { vm_push(vm, (((x as! u8) as! i8) as i64) as! u64); }
                else if op == 0xc3 { vm_push(vm, (((x as! u16) as! i16) as i64) as! u64); }
                else { vm_push(vm, s32(x) as! u64); }
            } else if op >= 0x100 && op <= 0x111 {
                // 0xFC ops
                let sub = op - 0x100;
                if sub == 0 { vm_push(vm, f32_trunc_sat_s(f32_from_u64(vm_pop(vm))) as u64); }
                else if sub == 1 { vm_push(vm, f32_trunc_sat_u(f32_from_u64(vm_pop(vm))) as u64); }
                else if sub == 2 { vm_push(vm, f64_trunc_sat_s32(f64_from_u64(vm_pop(vm))) as u64); }
                else if sub == 3 { vm_push(vm, f64_trunc_sat_u32(f64_from_u64(vm_pop(vm))) as u64); }
                else if sub == 4 {
                    let f = f32_from_u64(vm_pop(vm)) as f64;
                    if f != f { vm_push(vm, 0); }
                    else if f >= 9223372036854775808.0 { vm_push(vm, 0x7fff_ffff_ffff_ffff); }
                    else if f <= -9223372036854775808.0 { vm_push(vm, 0x8000_0000_0000_0000); }
                    else { vm_push(vm, (trunc(f) as! i64) as! u64); }
                } else if sub == 5 {
                    let f = f32_from_u64(vm_pop(vm)) as f64;
                    if f != f || f <= 0.0 { vm_push(vm, 0); }
                    else if f >= 18446744073709551616.0 { vm_push(vm, 0xffff_ffff_ffff_ffff); }
                    else { vm_push(vm, trunc(f) as! u64); }
                } else if sub == 6 {
                    let f = f64_from_u64(vm_pop(vm));
                    if f != f { vm_push(vm, 0); }
                    else if f >= 9223372036854775808.0 { vm_push(vm, 0x7fff_ffff_ffff_ffff); }
                    else if f <= -9223372036854775808.0 { vm_push(vm, 0x8000_0000_0000_0000); }
                    else { vm_push(vm, (trunc(f) as! i64) as! u64); }
                } else if sub == 7 {
                    let f = f64_from_u64(vm_pop(vm));
                    if f != f || f <= 0.0 { vm_push(vm, 0); }
                    else if f >= 18446744073709551616.0 { vm_push(vm, 0xffff_ffff_ffff_ffff); }
                    else { vm_push(vm, trunc(f) as! u64); }
                } else if sub == 8 {
                    // memory.init
                    let seg_i = code[pc] as i64; pc += 1;
                    let n = u32v(vm_pop(vm)) as i64;
                    let s = u32v(vm_pop(vm)) as i64;
                    let d = u32v(vm_pop(vm)) as i64;
                    let seg = m.data_segs[seg_i];
                    let slen: i64 = if vm.data_dropped[seg_i] != 0 { 0 } else { seg.data_len };
                    if s + n > slen || d + n > vm.mem.len {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "memory.init out of bounds");
                    }
                    let offset = seg.data_start+s;
                    copy_from(vm.mem[d..d+n],m.data_bytes[offset..offset+n]);
                } else if sub == 9 {
                    let seg_i = code[pc] as i64; pc += 1;
                    vm.data_dropped[seg_i] = 1;
                } else if sub == 10 {
                    // memory.copy
                    let n = u32v(vm_pop(vm)) as i64;
                    let s = u32v(vm_pop(vm)) as i64;
                    let d = u32v(vm_pop(vm)) as i64;
                    if s + n > vm.mem.len || d + n > vm.mem.len {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "memory.copy out of bounds");
                    }
                    vm_move_bytes(vm.mem,d,s,n);
                } else if sub == 11 {
                    // memory.fill
                    let n = u32v(vm_pop(vm)) as i64;
                    let v = (vm_pop(vm) & 0xff) as! u8;
                    let d = u32v(vm_pop(vm)) as i64;
                    if d + n > vm.mem.len {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "memory.fill out of bounds");
                    }
                    fill(vm.mem[d..d+n],v);
                } else if sub == 12 {
                    // table.init
                    let elem_i = code[pc] as i64; let tbl = code[pc + 1] as i64; pc += 2;
                    let n = u32v(vm_pop(vm)) as i64;
                    let s = u32v(vm_pop(vm)) as i64;
                    let d = u32v(vm_pop(vm)) as i64;
                    let seg = m.elem_segs[elem_i];
                    let slen: i64 = if vm.elem_dropped[elem_i] != 0 { 0 } else { seg.vals_len };
                    if s + n > slen || d + n > vm.table_len[tbl] {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "table.init out of bounds");
                    }
                    let base = vm.table_off[tbl];
                    for i in n { vm.table_data[base + d + i] = m.elem_vals[seg.vals_start + s + i]; }
                } else if sub == 13 {
                    let elem_i = code[pc] as i64; pc += 1;
                    vm.elem_dropped[elem_i] = 1;
                } else if sub == 14 {
                    // table.copy
                    let dst_t = code[pc] as i64; let src_t = code[pc + 1] as i64; pc += 2;
                    let n = u32v(vm_pop(vm)) as i64;
                    let s = u32v(vm_pop(vm)) as i64;
                    let d = u32v(vm_pop(vm)) as i64;
                    if s + n > vm.table_len[src_t] || d + n > vm.table_len[dst_t] {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "table.copy out of bounds");
                    }
                    let db = vm.table_off[dst_t]; let sb = vm.table_off[src_t];
                    if dst_t == src_t && d > s {
                        var i = n - 1;
                        while i >= 0 { vm.table_data[db + d + i] = vm.table_data[sb + s + i]; i -= 1; }
                    } else {
                        for i in n { vm.table_data[db + d + i] = vm.table_data[sb + s + i]; }
                    }
                } else if sub == 15 {
                    // table.grow
                    let tbl = code[pc] as i64; pc += 1;
                    let delta = u32v(vm_pop(vm)) as i64;
                    let init_v = vm_pop(vm);
                    let old_len = vm.table_len[tbl];
                    if old_len + delta > vm.table_max[tbl] {
                        vm_push(vm, 0xffff_ffff);
                    } else {
                        let new_off = vm.table_data.len;
                        let old_off = vm.table_off[tbl];
                        for i in old_len { vm.table_data.push(vm.table_data[old_off + i]); }
                        for _ in delta { vm.table_data.push(init_v); }
                        vm.table_off[tbl] = new_off;
                        vm.table_len[tbl] = old_len + delta;
                        vm_push(vm, old_len as! u64);
                    }
                } else if sub == 16 {
                    let tbl = code[pc] as i64; pc += 1;
                    vm_push(vm, vm.table_len[tbl] as! u64);
                } else if sub == 17 {
                    let tbl = code[pc] as i64; pc += 1;
                    let n = u32v(vm_pop(vm)) as i64;
                    let val = vm_pop(vm);
                    let d = u32v(vm_pop(vm)) as i64;
                    if d + n > vm.table_len[tbl] {
                        vm.frames[f_top].pc = pc;
                        return vm_trap(vm, m, "table.fill out of bounds");
                    }
                    let base = vm.table_off[tbl];
                    for i in n { vm.table_data[base + d + i] = val; }
                }
            } else if op >= 0x200 && op < 0x400 {
                let sub = op - 0x200;
                if !exec_simd(vm, m, sub, pc) { return VM_TRAP; }
            } else {
                vm.frames[f_top].pc = pc;
                return vm_trap(vm, m, "unknown bytecode opcode");
            }
        }
    }

    vm.status = VM_DONE;
    return VM_DONE;
}

// Synchronous nested function call (safe even while main is yielded at a host import!).
fn vm_call_nested(
    vm: WasmVm&,
    m: const WasmModule&,
    func_idx: i64,
    args: const u64[:],
    out_res: u64[>..]&,
) -> i64 {
    out_res.clear();
    if func_idx < 0 || func_idx >= m.funcs.len {
        return vm_trap(vm, m, "call target out of bounds");
    }
    let f = m.funcs[func_idx];
    let saved_depth = vm.frames.len;
    if saved_depth == 0 { clear_trap_site(vm,m); }
    let new_fp = vm.sp;
    vm_ensure_stack(vm, new_fp + f.local_slots + 64);
    for i in args.len {
        vm.stack[new_fp + i] = args[i];
    }
    for i in args.len..f.local_slots {
        vm.stack[new_fp + i] = 0;
    }
    vm.sp = new_fp + f.local_slots;
    vm.frames.push(VmFrame { func_idx: func_idx, pc: f.code_start, fp: new_fp });
    let st = vm_run(vm, m, saved_depth);
    if st == VM_DONE {
        let base = vm.sp - f.res_slots;
        for i in f.res_slots {
            out_res.push(vm.stack[base + i]);
        }
        vm.sp = base;
    }
    return st;
}

// Hooks run outside the suspended main call. Never continue a session or
// reuse a kernel worker after a hook traps or calls back into the host.
fn vm_hook(vm: WasmVm&, m: const WasmModule&, idx: i64, value: u64) -> bool {
    if idx < 0 { return true; }
    if idx >= m.funcs.len || m.funcs[idx].is_import { return false; }
    var args: u64[>..] = [];
    if m.funcs[idx].param_slots == 1 { args.push(value); }
    var results: u64[>..] = [];
    return vm_call_nested(vm, m, idx, args, results) == VM_DONE;
}
