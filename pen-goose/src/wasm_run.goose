// Run lowered code from the top frame. The operand stack, memory and
// globals cannot move while this loop is running: anything that grows them,
// calls the host or is uncommon returns to vm_execute.
import std;
import math;
import wasm_dec;
import wasm_reg;
import wasm_vm;

// A result of zero or more is the position of one stack instruction to run
// before continuing. Its operands are at the top of the stack.
const REG_LEFT: i64 = -1;   // returned past the caller's depth or to stack code
const REG_POLL: i64 = -2;
const REG_FAULT: i64 = -3;  // a memory access was out of bounds

fn reg_pause(vm: WasmVm&, ip: i64, ticks: u64) -> i64 {
    vm.frames[vm.frames.len-1].ip = ip;
    vm.steps = ticks;
    return REG_POLL;
}

fn reg_fault(vm: WasmVm&, ip: i64, ticks: u64) -> i64 {
    vm.frames[vm.frames.len-1].pc = vm.reg_pcs[ip-1] as i64;
    vm.steps = ticks;
    return REG_FAULT;
}

// Two f32 or i32 lanes in one operand slot.
inline fn pair_add(x: u64, y: u64) -> u64 {
    return u64_from_f32(f32_from_u64(x)+f32_from_u64(y)) | (u64_from_f32(f32_from_u64(x >> 32)+f32_from_u64(y >> 32)) << 32);
}

inline fn pair_sub(x: u64, y: u64) -> u64 {
    return u64_from_f32(f32_from_u64(x)-f32_from_u64(y)) | (u64_from_f32(f32_from_u64(x >> 32)-f32_from_u64(y >> 32)) << 32);
}

inline fn pair_mul(x: u64, y: u64) -> u64 {
    return u64_from_f32(f32_from_u64(x)*f32_from_u64(y)) | (u64_from_f32(f32_from_u64(x >> 32)*f32_from_u64(y >> 32)) << 32);
}

inline fn pair_eq(x: u64, y: u64) -> u64 {
    return (if f32_from_u64(x) == f32_from_u64(y) { 0xffff_ffff as u64 } else { 0 }) |
           (if f32_from_u64(x >> 32) == f32_from_u64(y >> 32) { 0xffff_ffff_0000_0000 as u64 } else { 0 });
}

inline fn pair_less(x: u64, y: u64) -> u64 {
    return (if f32_from_u64(x) < f32_from_u64(y) { 0xffff_ffff as u64 } else { 0 }) |
           (if f32_from_u64(x >> 32) < f32_from_u64(y >> 32) { 0xffff_ffff_0000_0000 as u64 } else { 0 });
}

inline fn pair_sum(x: u64, y: u64) -> u64 {
    return ((x+y)&0xffff_ffff) | (((x >> 32)+(y >> 32)) << 32);
}

fn vm_registers(vm: WasmVm&, funcs: const WasmFunc[:], depth: i64) -> i64 {
    var ip = vm.frames[vm.frames.len-1].ip;
    var fp = vm.frames[vm.frames.len-1].fp;
    var ticks = vm.steps;
    // A zero next_poll wraps to a limit that is never reached.
    let limit = vm.next_poll-1;
    let code = vm.reg_code[..];
    let entries = vm.reg_funcs[..];
    let globals = vm.globals_lo[..];
    let mem = vm.mem[..];
    let stack = vm.stack[..];
    loop {
        // A call or return moves the window and starts this loop again.
        let r = stack[fp..fp+REG_WINDOW];
        loop {
            // Masked register numbers are always inside the window. One test
            // here proves every access below. The compiler does not carry the
            // fact into a loop of this size.
            assert(r.len == REG_WINDOW);
            let w = code[ip] as! i64;
            ip += 1;
            match (w&255) as! u8 {
                R_SLOW => {
                    vm.sp = fp+((w >> 8)&4095);
                    vm.frames[vm.frames.len-1].ip = ip;
                    vm.steps = ticks;
                    return (w >> 32)&0xffff_ffff;
                },
                R_MOV => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095];
                },
                R_MOV2 => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let hi = r[(b+1)&4095];
                    r[a] = r[b];
                    r[(a+1)&4095] = hi;
                },
                R_CONST => {
                    r[(w >> 8)&4095] = ((w >> 32) as! u32) as u64;
                },
                R_CONST64 => {
                    r[(w >> 8)&4095] = code[ip];
                    ip += 1;
                },
                R_CONSTV => {
                    let a = (w >> 8)&4095;
                    r[a] = code[ip];
                    r[(a+1)&4095] = code[ip+1];
                    ip += 2;
                },
                R_JMP => {
                    let d = w >> 32;
                    ip += d;
                    if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                },
                R_BRZ => {
                    if (r[(w >> 8)&4095] as! u32) == 0 {
                        let d = w >> 32;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BRNZ => {
                    if (r[(w >> 8)&4095] as! u32) != 0 {
                        let d = w >> 32;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_TABLE => {
                    let index = (r[(w >> 8)&4095]&0xffff_ffff) as i64;
                    let count = w >> 32;
                    let table = ip-1;
                    let d = code[ip+(if index < count { index } else { count })] as! i64;
                    ip = table+d;
                    // Zero repeats a table that starts its loop.
                    if d <= 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                },
                R_RET0 => {
                    vm.frames.pop();
                    let top = vm.frames.len-1;
                    if vm.frames.len == depth || vm.frames[top].ip < 0 {
                        vm.sp = fp+0;
                        vm.steps = ticks;
                        return REG_LEFT;
                    }
                    ip = vm.frames[top].ip;
                    fp = vm.frames[top].fp;
                    break;
                },
                R_RET1 => {
                    r[0] = r[(w >> 8)&4095];
                    vm.frames.pop();
                    let top = vm.frames.len-1;
                    if vm.frames.len == depth || vm.frames[top].ip < 0 {
                        vm.sp = fp+1;
                        vm.steps = ticks;
                        return REG_LEFT;
                    }
                    ip = vm.frames[top].ip;
                    fp = vm.frames[top].fp;
                    break;
                },
                R_RETN => {
                    let from = (w >> 8)&4095;
                    let n = w >> 32;
                    for i in n { r[i&4095] = r[(from+i)&4095]; }
                    vm.frames.pop();
                    let top = vm.frames.len-1;
                    if vm.frames.len == depth || vm.frames[top].ip < 0 {
                        vm.sp = fp+n;
                        vm.steps = ticks;
                        return REG_LEFT;
                    }
                    ip = vm.frames[top].ip;
                    fp = vm.frames[top].fp;
                    break;
                },
                R_CALL => {
                    let idx = w >> 32;
                    let start = fp+((w >> 8)&4095);
                    let f = entries[idx];
                    if f.entry < 0 || idx == vm.trace_allocator || vm.frames.len >= MAX_CALL_FRAMES || start+REG_WINDOW > stack.len {
                        vm.sp = start+funcs[idx].param_slots;
                        vm.frames[vm.frames.len-1].ip = ip;
                        vm.steps = ticks;
                        return (vm.reg_pcs[ip-1] as i64)-2;
                    }
                    ticks += 1;
                    if ticks == limit { return reg_pause(vm,ip-1,ticks); }
                    vm.frames[vm.frames.len-1].ip = ip;
                    fp = start;
                    ip = f.entry;
                    vm.frames.push(VmFrame {func_idx:idx,pc:0,fp:fp,ip:ip});
                    break;
                },
                R_GGET => {
                    r[(w >> 8)&4095] = globals[w >> 32];
                },
                R_GSET => {
                    globals[w >> 32] = r[(w >> 8)&4095];
                },
                R_SELECT => {
                    r[(w >> 8)&4095] = if (r[(w >> 44)&4095] as! u32) != 0 { r[(w >> 20)&4095] } else { r[(w >> 32)&4095] };
                },
                R_SELECT2 => {
                    let a = (w >> 8)&4095;
                    let from = (if (r[(w >> 44)&4095] as! u32) != 0 { w >> 20 } else { w >> 32 })&4095;
                    let hi = r[(from+1)&4095];
                    r[a] = r[from];
                    r[(a+1)&4095] = hi;
                },
                R_NAN => {
                    let v = r[(w >> 20)&4095];
                    let x = f32_from_u64(v);
                    r[(w >> 8)&4095] = if x == x { v } else { ((w >> 32) as! u32) as u64 };
                },
                R_WRAP => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]&0xffff_ffff;
                },
                R_EQ => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! u32) == (r[(w >> 32)&4095] as! u32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTS => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! i32) < (r[(w >> 32)&4095] as! i32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTU => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! u32) < (r[(w >> 32)&4095] as! u32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_EQI => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! i32) == (((w << 20) >> 52) as! i32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTSI => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! i32) < (((w << 20) >> 52) as! i32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTUI => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! u32) < (((w << 20) >> 52) as! u32) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_EQ64 => {
                    r[(w >> 8)&4095] = (if r[(w >> 20)&4095] == r[(w >> 32)&4095] { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTS64 => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! i64) < (r[(w >> 32)&4095] as! i64) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_LTU64 => {
                    r[(w >> 8)&4095] = (if r[(w >> 20)&4095] < r[(w >> 32)&4095] { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_EQI64 => {
                    r[(w >> 8)&4095] = (if (r[(w >> 20)&4095] as! i64) == ((w << 20) >> 52) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_FEQ => {
                    r[(w >> 8)&4095] = (if f32_from_u64(r[(w >> 20)&4095]) == f32_from_u64(r[(w >> 32)&4095]) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_FLT => {
                    r[(w >> 8)&4095] = (if f32_from_u64(r[(w >> 20)&4095]) < f32_from_u64(r[(w >> 32)&4095]) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_FLE => {
                    r[(w >> 8)&4095] = (if f32_from_u64(r[(w >> 20)&4095]) <= f32_from_u64(r[(w >> 32)&4095]) { 1 as u64 } else { 0 })^(((w >> 44)&1) as! u64);
                },
                R_BR_EQ => {
                    if ((r[(w >> 8)&4095] as! u32) == (r[(w >> 20)&4095] as! u32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTS => {
                    if ((r[(w >> 8)&4095] as! i32) < (r[(w >> 20)&4095] as! i32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTU => {
                    if ((r[(w >> 8)&4095] as! u32) < (r[(w >> 20)&4095] as! u32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_EQI => {
                    if ((r[(w >> 8)&4095] as! i32) == (((w << 32) >> 52) as! i32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTSI => {
                    if ((r[(w >> 8)&4095] as! i32) < (((w << 32) >> 52) as! i32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTUI => {
                    if ((r[(w >> 8)&4095] as! u32) < (((w << 32) >> 52) as! u32)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_EQ64 => {
                    if (r[(w >> 8)&4095] == r[(w >> 20)&4095]) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTS64 => {
                    if ((r[(w >> 8)&4095] as! i64) < (r[(w >> 20)&4095] as! i64)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_LTU64 => {
                    if (r[(w >> 8)&4095] < r[(w >> 20)&4095]) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_EQI64 => {
                    if ((r[(w >> 8)&4095] as! i64) == ((w << 32) >> 52)) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_FEQ => {
                    if (f32_from_u64(r[(w >> 8)&4095]) == f32_from_u64(r[(w >> 20)&4095])) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_FLT => {
                    if (f32_from_u64(r[(w >> 8)&4095]) < f32_from_u64(r[(w >> 20)&4095])) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_BR_FLE => {
                    if (f32_from_u64(r[(w >> 8)&4095]) <= f32_from_u64(r[(w >> 20)&4095])) != (((w >> 32)&1) != 0) {
                        let d = w >> 44;
                        ip += d;
                        if d < 0 { ticks += 1; if ticks == limit { return reg_pause(vm,ip,ticks); } }
                    }
                },
                R_ADD => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]+r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_SUB => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]-r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_MUL => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]*r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_AND => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]&r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_OR => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]|r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_XOR => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]^r[(w >> 32)&4095])&0xffff_ffff;
                },
                R_SHL => {
                    r[(w >> 8)&4095] = ((r[(w >> 20)&4095] as! u32) << (r[(w >> 32)&4095]&31)) as u64;
                },
                R_SHRS => {
                    r[(w >> 8)&4095] = (((r[(w >> 20)&4095] as! i32) >> (r[(w >> 32)&4095]&31)) as! u32) as u64;
                },
                R_SHRU => {
                    r[(w >> 8)&4095] = ((r[(w >> 20)&4095] as! u32) >> (r[(w >> 32)&4095]&31)) as u64;
                },
                R_ADDI => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]+(((w >> 32) as! u32) as u64))&0xffff_ffff;
                },
                R_MULI => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]*(((w >> 32) as! u32) as u64))&0xffff_ffff;
                },
                R_ANDI => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]&(((w >> 32) as! u32) as u64);
                },
                R_ORI => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]|(((w >> 32) as! u32) as u64))&0xffff_ffff;
                },
                R_XORI => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]^(((w >> 32) as! u32) as u64))&0xffff_ffff;
                },
                R_SHLI => {
                    r[(w >> 8)&4095] = ((r[(w >> 20)&4095] as! u32) << ((((w >> 32) as! u32) as u64)&31)) as u64;
                },
                R_SHRSI => {
                    r[(w >> 8)&4095] = (((r[(w >> 20)&4095] as! i32) >> ((((w >> 32) as! u32) as u64)&31)) as! u32) as u64;
                },
                R_SHRUI => {
                    r[(w >> 8)&4095] = ((r[(w >> 20)&4095] as! u32) >> ((((w >> 32) as! u32) as u64)&31)) as u64;
                },
                R_ADD64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]+r[(w >> 32)&4095];
                },
                R_SUB64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]-r[(w >> 32)&4095];
                },
                R_MUL64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]*r[(w >> 32)&4095];
                },
                R_AND64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]&r[(w >> 32)&4095];
                },
                R_OR64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]|r[(w >> 32)&4095];
                },
                R_XOR64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]^r[(w >> 32)&4095];
                },
                R_SHL64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095] << (r[(w >> 32)&4095]&63);
                },
                R_SHRU64 => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095] >> (r[(w >> 32)&4095]&63);
                },
                R_ROTL64 => {
                    r[(w >> 8)&4095] = rotl(r[(w >> 20)&4095],(r[(w >> 32)&4095]&63) as i64);
                },
                R_FADD => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])+f32_from_u64(r[(w >> 32)&4095]));
                },
                R_FSUB => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])-f32_from_u64(r[(w >> 32)&4095]));
                },
                R_FMUL => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])*f32_from_u64(r[(w >> 32)&4095]));
                },
                R_FDIV => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])/f32_from_u64(r[(w >> 32)&4095]));
                },
                R_FADDI => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])+f32_from_u64((((w >> 32) as! u32) as u64)));
                },
                R_FMULI => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64(r[(w >> 20)&4095])*f32_from_u64((((w >> 32) as! u32) as u64)));
                },
                R_FRSUBI => {
                    r[(w >> 8)&4095] = u64_from_f32(f32_from_u64((((w >> 32) as! u32) as u64))-f32_from_u64(r[(w >> 20)&4095]));
                },
                R_FABS => {
                    r[(w >> 8)&4095] = r[(w >> 20)&4095]&0x7fff_ffff;
                },
                R_FNEG => {
                    r[(w >> 8)&4095] = (r[(w >> 20)&4095]^0x8000_0000)&0xffff_ffff;
                },
                R_FSQRT => {
                    r[(w >> 8)&4095] = u64_from_f32(sqrt(f32_from_u64(r[(w >> 20)&4095])));
                },
                R_FFLOOR => {
                    r[(w >> 8)&4095] = u64_from_f32(floor(f32_from_u64(r[(w >> 20)&4095])));
                },
                R_FCEIL => {
                    r[(w >> 8)&4095] = u64_from_f32(ceil(f32_from_u64(r[(w >> 20)&4095])));
                },
                R_FTRUNC => {
                    r[(w >> 8)&4095] = u64_from_f32(trunc(f32_from_u64(r[(w >> 20)&4095])));
                },
                R_FFROMS => {
                    r[(w >> 8)&4095] = u64_from_f32((r[(w >> 20)&4095] as! i32) as f32);
                },
                R_FFROMU => {
                    r[(w >> 8)&4095] = u64_from_f32((r[(w >> 20)&4095] as! u32) as f32);
                },
                R_LD32 => {
                    let at = ((r[(w >> 20)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+4 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem_r32(mem,at) as u64;
                },
                R_LD64 => {
                    let at = ((r[(w >> 20)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+8 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem_r64(mem,at);
                },
                R_LD8 => {
                    let at = ((r[(w >> 20)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+1 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem[at] as u64;
                },
                R_LD16 => {
                    let at = ((r[(w >> 20)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+2 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem_r16(mem,at) as u64;
                },
                R_LDV => {
                    let at = ((r[(w >> 20)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+16 > mem.len { return reg_fault(vm,ip,ticks); }
                    let a = (w >> 8)&4095;
                    r[a] = mem_r64(mem,at);
                    r[(a+1)&4095] = mem_r64(mem,at+8);
                },
                R_ST32 => {
                    let at = ((r[(w >> 8)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+4 > mem.len { return reg_fault(vm,ip,ticks); }
                    mem_w32(mem,at,(r[(w >> 20)&4095] as! u32));
                },
                R_ST64 => {
                    let at = ((r[(w >> 8)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+8 > mem.len { return reg_fault(vm,ip,ticks); }
                    mem_w64(mem,at,r[(w >> 20)&4095]);
                },
                R_ST8 => {
                    let at = ((r[(w >> 8)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+1 > mem.len { return reg_fault(vm,ip,ticks); }
                    mem[at] = r[(w >> 20)&4095] as! u8;
                },
                R_ST16 => {
                    let at = ((r[(w >> 8)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+2 > mem.len { return reg_fault(vm,ip,ticks); }
                    mem_w16(mem,at,(r[(w >> 20)&4095] as! u32));
                },
                R_STV => {
                    let at = ((r[(w >> 8)&4095] as! u32) as i64)+((w >> 32)&0xffff_ffff);
                    if at+16 > mem.len { return reg_fault(vm,ip,ticks); }
                    let b = (w >> 20)&4095;
                    mem_w64(mem,at,r[b]);
                    mem_w64(mem,at+8,r[(b+1)&4095]);
                },
                R_LDA32 => {
                    let at = (w >> 32)&0xffff_ffff;
                    if at+4 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem_r32(mem,at) as u64;
                },
                R_LDA64 => {
                    let at = (w >> 32)&0xffff_ffff;
                    if at+8 > mem.len { return reg_fault(vm,ip,ticks); }
                    r[(w >> 8)&4095] = mem_r64(mem,at);
                },
                R_STA32 => {
                    let at = (w >> 32)&0xffff_ffff;
                    if at+4 > mem.len { return reg_fault(vm,ip,ticks); }
                    mem_w32(mem,at,(r[(w >> 20)&4095] as! u32));
                },
                R_SPLAT => {
                    let a = (w >> 8)&4095;
                    let x = r[(w >> 20)&4095]&0xffff_ffff;
                    r[a] = x|(x << 32);
                    r[(a+1)&4095] = x|(x << 32);
                },
                R_LANE => {
                    let lane = (w >> 32)&3;
                    let half = r[((w >> 20)+(lane >> 1))&4095];
                    r[(w >> 8)&4095] = (half >> ((lane&1)*32))&0xffff_ffff;
                },
                R_PUT => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let lane = (w >> 44)&3;
                    let x = r[(w >> 32)&4095]&0xffff_ffff;
                    var lo = r[b];
                    var hi = r[(b+1)&4095];
                    if lane == 0 { lo = (lo&0xffff_ffff_0000_0000)|x; }
                    else if lane == 1 { lo = (lo&0xffff_ffff)|(x << 32); }
                    else if lane == 2 { hi = (hi&0xffff_ffff_0000_0000)|x; }
                    else { hi = (hi&0xffff_ffff)|(x << 32); }
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VFADD => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_add(r[b],r[c]);
                    let hi = pair_add(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VFSUB => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_sub(r[b],r[c]);
                    let hi = pair_sub(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VFMUL => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_mul(r[b],r[c]);
                    let hi = pair_mul(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VFEQ => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_eq(r[b],r[c]);
                    let hi = pair_eq(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VFLT => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_less(r[b],r[c]);
                    let hi = pair_less(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VAND => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = r[b]&r[c];
                    let hi = r[(b+1)&4095]&r[(c+1)&4095];
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VOR => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = r[b]|r[c];
                    let hi = r[(b+1)&4095]|r[(c+1)&4095];
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VXOR => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = r[b]^r[c];
                    let hi = r[(b+1)&4095]^r[(c+1)&4095];
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_VIADD => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let lo = pair_sum(r[b],r[c]);
                    let hi = pair_sum(r[(b+1)&4095],r[(c+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                R_ZERO => {
                    let a = (w >> 8)&4095;
                    for k in w >> 32 { r[(a+k)&4095] = 0; }
                },
                R_VBITS => {
                    let a = (w >> 8)&4095;
                    let b = (w >> 20)&4095;
                    let c = (w >> 32)&4095;
                    let d = (w >> 44)&4095;
                    let lo = (r[b]&r[d])|(r[c]&~r[d]);
                    let hi = (r[(b+1)&4095]&r[(d+1)&4095])|(r[(c+1)&4095]&~r[(d+1)&4095]);
                    r[a] = lo;
                    r[(a+1)&4095] = hi;
                },
                _ => { assert(false); },
            }
        }
    }
}
