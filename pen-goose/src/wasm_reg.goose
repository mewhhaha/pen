// Lower one function's stack bytecode to register code on its first call.
// Every operand stack slot has a fixed place in its frame, so locals and
// constants are read where they are used and most local moves disappear.
//
// A word holds op:8, a:12, b:12, c:12, d:20 from the low bit. Some
// instructions take a 32-bit immediate in the upper half instead of c and d.
import std;
import wasm_dec;

const REG_WINDOW: i64 = 4096;
const REG_NEW: i64 = -2;    // not lowered yet
const REG_STACK: i64 = -1;  // too large to lower, runs from stack bytecode

const R_SLOW: u8 = 0;       // a=height, imm=stack pc: run one stack instruction
const R_MOV: u8 = 1;
const R_MOV2: u8 = 2;
const R_CONST: u8 = 3;      // a, imm
const R_CONST64: u8 = 4;    // a, then one literal word
const R_CONSTV: u8 = 5;     // a, then two literal words
const R_JMP: u8 = 6;        // imm=relative target
const R_BRZ: u8 = 7;        // a=condition, imm=relative target
const R_BRNZ: u8 = 8;
const R_TABLE: u8 = 9;      // a=index, imm=count, then count+1 relative targets
const R_RET0: u8 = 10;
const R_RET1: u8 = 11;      // a=value
const R_RETN: u8 = 12;      // a=first value, imm=count
const R_CALL: u8 = 13;      // a=callee frame, imm=function
const R_GGET: u8 = 14;      // a, imm=global
const R_GSET: u8 = 15;
const R_SELECT: u8 = 16;    // a = if d { b } else { c }
const R_SELECT2: u8 = 17;
const R_NAN: u8 = 18;       // a = if b is NaN { imm } else { b }
const R_WRAP: u8 = 19;

// Comparisons yield (b op c) != d. The branch form takes a, b, sense c
// and relative target d. Immediate operands are signed 12-bit values.
const R_EQ: u8 = 20;
const R_LTS: u8 = 21;
const R_LTU: u8 = 22;
const R_EQI: u8 = 23;
const R_LTSI: u8 = 24;
const R_LTUI: u8 = 25;
const R_EQ64: u8 = 26;
const R_LTS64: u8 = 27;
const R_LTU64: u8 = 28;
const R_EQI64: u8 = 29;
const R_FEQ: u8 = 30;
const R_FLT: u8 = 31;
const R_FLE: u8 = 32;
const R_COMPARES: u8 = 13;
const R_BR_EQ: u8 = 33;
const R_BR_LTS: u8 = 34;
const R_BR_LTU: u8 = 35;
const R_BR_EQI: u8 = 36;
const R_BR_LTSI: u8 = 37;
const R_BR_LTUI: u8 = 38;
const R_BR_EQ64: u8 = 39;
const R_BR_LTS64: u8 = 40;
const R_BR_LTU64: u8 = 41;
const R_BR_EQI64: u8 = 42;
const R_BR_FEQ: u8 = 43;
const R_BR_FLT: u8 = 44;
const R_BR_FLE: u8 = 45;

const R_ADD: u8 = 46;
const R_SUB: u8 = 47;
const R_MUL: u8 = 48;
const R_AND: u8 = 49;
const R_OR: u8 = 50;
const R_XOR: u8 = 51;
const R_SHL: u8 = 52;
const R_SHRS: u8 = 53;
const R_SHRU: u8 = 54;
const R_ADDI: u8 = 55;
const R_MULI: u8 = 56;
const R_ANDI: u8 = 57;
const R_ORI: u8 = 58;
const R_XORI: u8 = 59;
const R_SHLI: u8 = 60;
const R_SHRSI: u8 = 61;
const R_SHRUI: u8 = 62;
const R_ADD64: u8 = 63;
const R_SUB64: u8 = 64;
const R_MUL64: u8 = 65;
const R_AND64: u8 = 66;
const R_OR64: u8 = 67;
const R_XOR64: u8 = 68;
const R_SHL64: u8 = 69;
const R_SHRU64: u8 = 70;
const R_ROTL64: u8 = 71;

const R_FADD: u8 = 72;
const R_FSUB: u8 = 73;
const R_FMUL: u8 = 74;
const R_FDIV: u8 = 75;
const R_FADDI: u8 = 76;
const R_FMULI: u8 = 77;
const R_FRSUBI: u8 = 78;    // imm - b
const R_FABS: u8 = 79;
const R_FNEG: u8 = 80;
const R_FSQRT: u8 = 81;
const R_FFLOOR: u8 = 82;
const R_FCEIL: u8 = 83;
const R_FTRUNC: u8 = 84;
const R_FFROMS: u8 = 85;
const R_FFROMU: u8 = 86;

const R_LD32: u8 = 87;      // a, b=address, imm=offset
const R_LD64: u8 = 88;
const R_LD8: u8 = 89;
const R_LD16: u8 = 90;
const R_LDV: u8 = 91;
const R_ST32: u8 = 92;      // a=address, b=value, imm=offset
const R_ST64: u8 = 93;
const R_ST8: u8 = 94;
const R_ST16: u8 = 95;
const R_STV: u8 = 96;
const R_LDA32: u8 = 97;     // a, imm=absolute address
const R_LDA64: u8 = 98;
const R_STA32: u8 = 99;     // b, imm=absolute address

const R_SPLAT: u8 = 100;
const R_LANE: u8 = 101;     // a, b=vector, c=lane
const R_PUT: u8 = 102;      // a, b=vector, c=scalar, d=lane
const R_VFADD: u8 = 103;
const R_VFSUB: u8 = 104;
const R_VFMUL: u8 = 105;
const R_VFEQ: u8 = 106;
const R_VFLT: u8 = 107;
const R_VAND: u8 = 108;
const R_VOR: u8 = 109;
const R_VXOR: u8 = 110;
const R_VBITS: u8 = 111;    // bitselect: a = (b & d) | (c & ~d)
const R_VIADD: u8 = 112;
const R_ZERO: u8 = 113;     // a=first, imm=count

struct RegFunc {
    entry: i64 = REG_NEW,
}

const V_SLOT: u8 = 0;       // already in its own stack slot
const V_LOCAL: u8 = 1;      // unchanged local
const V_CONST: u8 = 2;

struct RegPatch { word: i64, target: i64 }

root struct RegScratch {
    kinds: u8[>..] = [],
    bits: u64[>..] = [],
    // Indexed by stack bytecode position within this function. An origin is
    // the first instruction that branches here, or -1.
    origins: i64[>..] = [],
    heights: i64[>..] = [],
    places: i64[>..] = [],
    branches: RegPatch[>..] = [],
    base: i64 = 0,          // first operand slot
    def: i64 = -1,          // last instruction, if its result can move
    pc: i64 = 0,            // position after the instruction being lowered
    // Used to find locals that may be read before they are written.
    set: bool[>..] = [],
    zero: bool[>..] = [],
    writes: RegWrite[>..] = [],
}

struct RegWrite { local: i64, pc: i64 }

fn reg_word(op: u8, a: i64, b: i64, c: i64, d: i64) -> u64 {
    return (op as u64) | ((a as! u64) << 8) | ((b as! u64) << 20) | (((c & 4095) as! u64) << 32) | ((d as! u64) << 44);
}

fn reg_imm(op: u8, a: i64, b: i64, imm: u32) -> u64 {
    return (op as u64) | ((a as! u64) << 8) | ((b as! u64) << 20) | ((imm as u64) << 32);
}

fn reg_put(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, word: u64) {
    code.push(word);
    pcs.push(s.pc as! u32);
    s.def = -1;
}

fn reg_def(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, word: u64) {
    code.push(word);
    pcs.push(s.pc as! u32);
    s.def = code.len-1;
}

fn reg_constant(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, dst: i64, value: u64) {
    if value <= 0xffff_ffff { reg_put(s,code,pcs,reg_imm(R_CONST,dst,0,value as! u32)); }
    else {
        reg_put(s,code,pcs,reg_imm(R_CONST64,dst,0,0));
        reg_put(s,code,pcs,value);
    }
}

// Put one operand slot into its canonical place.
fn reg_settle(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, i: i64) {
    let kind = s.kinds[i];
    if kind == V_SLOT { return; }
    s.kinds[i] = V_SLOT;
    let dst = s.base+i;
    if kind == V_CONST { reg_constant(s,code,pcs,dst,s.bits[i]); return; }
    let src = s.bits[i] as! i64;
    if i+1 < s.kinds.len && s.kinds[i+1] == V_LOCAL && s.bits[i+1] == (src+1) as! u64 {
        s.kinds[i+1] = V_SLOT;
        reg_put(s,code,pcs,reg_word(R_MOV2,dst,src,0,0));
    } else { reg_put(s,code,pcs,reg_word(R_MOV,dst,src,0,0)); }
}

fn reg_flush(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&) {
    for i in s.kinds.len { if s.kinds[i] != V_SLOT { reg_settle(s,code,pcs,i); } }
}

// Register of the operand `depth` slots below the top, without popping it.
fn reg_use(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, depth: i64) -> i64 {
    let i = s.kinds.len-1-depth;
    if s.kinds[i] == V_LOCAL { return s.bits[i] as! i64; }
    if s.kinds[i] == V_CONST { reg_settle(s,code,pcs,i); }
    return s.base+i;
}

// The same for a vector whose upper half is `depth` slots below the top.
fn reg_pair(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, depth: i64) -> i64 {
    let i = s.kinds.len-2-depth;
    if s.kinds[i] == V_LOCAL && s.kinds[i+1] == V_LOCAL && s.bits[i+1] == s.bits[i]+1 { return s.bits[i] as! i64; }
    if s.kinds[i] != V_SLOT { reg_settle(s,code,pcs,i); }
    if s.kinds[i+1] != V_SLOT { reg_settle(s,code,pcs,i+1); }
    return s.base+i;
}

fn reg_drop(s: RegScratch&, n: i64) {
    let left = s.kinds.len-n;
    s.kinds.resize(left,V_SLOT);
    s.bits.resize(left,0);
}

fn reg_push(s: RegScratch&, kind: u8, value: u64) {
    s.kinds.push(kind);
    s.bits.push(value);
}

fn reg_top(s: const RegScratch&, depth: i64) -> bool { s.kinds[s.kinds.len-1-depth] == V_CONST }

fn reg_value(s: const RegScratch&, depth: i64) -> u64 { s.bits[s.bits.len-1-depth] }

// Replace `pops` operands with the result of a lowered instruction.
fn reg_result(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, pops: i64, width: i64, word: u64) {
    reg_drop(s,pops);
    let dst = s.base+s.kinds.len;
    for _ in width { reg_push(s,V_SLOT,0); }
    reg_def(s,code,pcs,word | ((dst as! u64) << 8));
}

fn reg_store_local(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, local: i64, width: i64) {
    // Preserve earlier reads that are still waiting on the operand stack.
    let below = s.kinds.len-width;
    let moved = s.def;
    var kept = true;
    for i in below {
        if s.kinds[i] != V_LOCAL { continue; }
        let r = s.bits[i] as! i64;
        if r >= local && r < local+width { reg_settle(s,code,pcs,i); kept = false; }
    }
    let at = s.kinds.len-width;
    let src = if width == 2 { reg_pair(s,code,pcs,0) } else if reg_top(s,0) { -1 } else { reg_use(s,code,pcs,0) };
    if src == -1 { reg_constant(s,code,pcs,local,reg_value(s,0)); }
    else if src == s.base+at && kept && moved >= 0 && moved == s.def && moved == code.len-1 &&
        ((code[moved] >> 8) & 4095) == src as! u64 {
        code[moved] = (code[moved] & ~((4095 as u64) << 8)) | ((local as! u64) << 8);
    } else if src != local {
        reg_put(s,code,pcs,reg_word(if width == 2 { R_MOV2 } else { R_MOV },local,src,0,0));
    }
    s.def = -1;
}

// Length in words of one stack instruction.
fn reg_length(code: const u32[:], pc: i64) -> i64 {
    let op = code[pc];
    if op >= 0x20 && op <= 0x26 { return 2; }
    if op >= 0x28 && op <= 0x3e { return 2; }
    if op == 0x41 || op == 0x43 || op == 0x10 || op == 0xd2 { return 2; }
    if op == 0x42 || op == 0x44 || op == 0x11 { return 3; }
    if op < 0x100 { return 1; }
    if op < 0x200 {
        if op == 0x10c || op == 0x10e { return 3; }
        if op == 0x108 || op == 0x109 || op == 0x10d || (op >= 0x10f && op <= 0x111) { return 2; }
        return 1;
    }
    if op < 0x400 {
        let sub = op-0x200;
        if sub <= 11 || sub == 92 || sub == 93 { return 2; }
        if sub == 12 || sub == 13 { return 5; }
        if sub >= 84 && sub <= 91 { return 3; }
        if sub >= 21 && sub <= 34 { return 2; }
        return 1;
    }
    if op == OP_SYN_BR || op == OP_SYN_BR_IF { return 4; }
    if op == OP_SYN_BR_TABLE { return 2+(code[pc+1] as i64+1)*3; }
    if op == OP_SYN_DROP2 || op == OP_SYN_SELECT2 { return 1; }
    if op == OP_SYN_CALL_IND_RET { return 3; }
    return 2;
}

fn reg_mark(s: RegScratch&, at: i64, start: i64, target: u32) {
    let rel = target as i64-start;
    if s.origins[rel] < 0 { s.origins[rel] = at; }
}

// Mark branch targets, and zero the locals that need it on entry. A write
// covers later reads until a branch from before the write joins the path.
// A loop's back edges always come from code its header already covers.
fn reg_prepare(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, f: const WasmFunc&, src: const u32[:]) {
    let start = f.code_start;
    s.origins.resize(f.code_end-start+1,-1);
    s.set.resize(f.local_slots,false);
    s.zero.resize(f.local_slots,false);
    for i in f.param_slots { s.set[i] = true; }
    var pc = start;
    while pc < f.code_end {
        let op = src[pc];
        let at = pc-start;
        let origin = s.origins[at];
        if origin >= 0 {
            while s.writes.len > 0 && s.writes[s.writes.len-1].pc > origin {
                s.set[s.writes[s.writes.len-1].local] = false;
                s.writes.pop();
            }
        }
        if op == OP_SYN_JMP || op == OP_SYN_JMP_ZERO || op == OP_SYN_BR || op == OP_SYN_BR_IF { reg_mark(s,at,start,src[pc+1]); }
        else if op == OP_SYN_BR_TABLE { for i in src[pc+1] as i64+1 { reg_mark(s,at,start,src[pc+2+i*3]); } }
        else if op == 0x20 || op == OP_SYN_LGET2 {
            let local = src[pc+1] as i64;
            for i in (if op == 0x20 { 1 } else { 2 }) { if !s.set[local+i] { s.zero[local+i] = true; } }
        } else if op == 0x21 || op == 0x22 || op == OP_SYN_LSET2 || op == OP_SYN_LTEE2 {
            let local = src[pc+1] as i64;
            for i in (if op == 0x21 || op == 0x22 { 1 } else { 2 }) {
                if s.set[local+i] { continue; }
                s.set[local+i] = true;
                s.writes.push(RegWrite {local+i,at});
            }
        }
        pc += reg_length(src,pc);
    }
    // One instruction clears nearby locals together.
    s.pc = start;
    var i = f.param_slots;
    while i < f.local_slots {
        if !s.zero[i] { i += 1; continue; }
        var last = i;
        var k = i+1;
        while k < f.local_slots && k <= last+4 { if s.zero[k] { last = k; } k += 1; }
        reg_put(s,code,pcs,reg_imm(R_ZERO,i,0,(last-i+1) as! u32));
        i = last+1;
    }
}

// Remember the operand height where control paths meet.
fn reg_reach(s: RegScratch&, start: i64, target: i64, height: i64) { s.heights[target-start] = height; }

fn reg_jump(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, word: u64, target: i64) {
    reg_put(s,code,pcs,word);
    s.branches.push(RegPatch {code.len-1,target});
}

fn reg_carry(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, arity: i64, dst: i64) {
    // The destination is at or below its source, so copy upwards.
    let src = s.base+s.kinds.len-arity;
    if src != dst { for i in arity { reg_put(s,code,pcs,reg_word(R_MOV,dst+i,src+i,0,0)); } }
}

// Emit a conditional branch, folding the comparison that produced it.
// All other operands reach their canonical slots first.
fn reg_branch(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, when: bool, target: i64) {
    let slot = s.base+s.kinds.len-1;
    let at = s.def;
    if at >= 0 && at == code.len-1 && s.kinds[s.kinds.len-1] == V_SLOT && ((code[at] >> 8) & 4095) == slot as! u64 {
        let w = code[at];
        let op = (w & 255) as! u8;
        if op >= R_EQ && op <= R_FLE {
            code.pop();
            pcs.pop();
            reg_drop(s,1);
            reg_flush(s,code,pcs);
            let sense = (w >> 44)&1;
            reg_jump(s,code,pcs,((op+R_COMPARES) as u64) | (((w >> 20)&0xff_ffff) << 8) |
                ((if when { sense } else { sense^1 }) << 32),target);
            return;
        }
    }
    let cond = reg_use(s,code,pcs,0);
    // A pending local or slot read cannot be changed by the flush: moves
    // only fill slots below this operand.
    reg_drop(s,1);
    reg_flush(s,code,pcs);
    reg_jump(s,code,pcs,reg_imm(if when { R_BRNZ } else { R_BRZ },cond,0,0),target);
}

fn reg_binary(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u8) {
    let c = reg_use(s,code,pcs,0);
    let b = reg_use(s,code,pcs,1);
    reg_result(s,code,pcs,2,1,reg_word(op,0,b,c,0));
}

fn reg_unary(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u8) {
    let b = reg_use(s,code,pcs,0);
    reg_result(s,code,pcs,1,1,reg_word(op,0,b,0,0));
}

fn reg_vector(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u8) {
    let c = reg_pair(s,code,pcs,0);
    let b = reg_pair(s,code,pcs,2);
    reg_result(s,code,pcs,4,2,reg_word(op,0,b,c,0));
}

// Integer operation with a constant on either side.
fn reg_integer(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u32) {
    var kind: u8 = R_ADD;
    var imm: u8 = R_ADDI;
    if op == 0x6b { kind = R_SUB; }
    else if op == 0x6c { kind = R_MUL; imm = R_MULI; }
    else if op == 0x71 { kind = R_AND; imm = R_ANDI; }
    else if op == 0x72 { kind = R_OR; imm = R_ORI; }
    else if op == 0x73 { kind = R_XOR; imm = R_XORI; }
    else if op == 0x74 { kind = R_SHL; imm = R_SHLI; }
    else if op == 0x75 { kind = R_SHRS; imm = R_SHRSI; }
    else if op == 0x76 { kind = R_SHRU; imm = R_SHRUI; }
    if reg_top(s,0) {
        var value = reg_value(s,0) as! u32;
        if op == 0x6b { value = 0-value; }
        else if op >= 0x74 { value &= 31; }
        let b = reg_use(s,code,pcs,1);
        reg_result(s,code,pcs,2,1,reg_imm(imm,0,b,value));
        return;
    }
    if reg_top(s,1) && (op == 0x6a || op == 0x6c || (op >= 0x71 && op <= 0x73)) {
        let value = reg_value(s,1) as! u32;
        let b = reg_use(s,code,pcs,0);
        reg_result(s,code,pcs,2,1,reg_imm(imm,0,b,value));
        return;
    }
    reg_binary(s,code,pcs,kind);
}

// Compare two operands. Swapping them or inverting the result covers all
// ten integer relations with equality and the two less-than forms.
fn reg_compare(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, rel: u32, wide: bool) {
    // rel: eq ne lt_s lt_u gt_s gt_u le_s le_u ge_s ge_u
    let kind: u8 = if rel <= 1 { 0 } else if (rel&1) == 0 { 1 } else { 2 };
    let swap = rel >= 4 && rel <= 7;
    let sense: i64 = if rel == 1 || rel >= 6 { 1 } else { 0 };
    if !wide && reg_top(s,0) {
        // x > k and x <= k compare with k+1 instead.
        let value = reg_value(s,0) as! u32;
        var k: i64 = if kind == 2 { value } else { (value as! i32) as i64 };
        var flip = sense;
        if swap { k += 1; flip = 1-sense; }
        if k <= 2047 && k >= -2048 && (kind != 2 || k >= 0) {
            let b = reg_use(s,code,pcs,1);
            reg_result(s,code,pcs,2,1,reg_word(R_EQI+kind,0,b,k,flip));
            return;
        }
    }
    if wide && kind == 0 && reg_top(s,0) && reg_value(s,0) <= 2047 {
        let k = reg_value(s,0) as! i64;
        let b = reg_use(s,code,pcs,1);
        reg_result(s,code,pcs,2,1,reg_word(R_EQI64,0,b,k,sense));
        return;
    }
    let y = reg_use(s,code,pcs,0);
    let x = reg_use(s,code,pcs,1);
    reg_result(s,code,pcs,2,1,reg_word((if wide { R_EQ64 } else { R_EQ })+kind,0,if swap { y } else { x },if swap { x } else { y },sense));
}

fn reg_is_zero(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, wide: bool) {
    let at = s.def;
    let slot = s.base+s.kinds.len-1;
    if !wide && at >= 0 && at == code.len-1 && s.kinds[s.kinds.len-1] == V_SLOT && ((code[at] >> 8) & 4095) == slot as! u64 {
        let op = (code[at] & 255) as! u8;
        if op >= R_EQ && op <= R_FLE { code[at] ^= (1 as u64) << 44; return; }
    }
    reg_unary(s,code,pcs,if wide { R_EQI64 } else { R_EQI });
}

fn reg_load(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u8, absolute: u8, offset: u32, width: i64) {
    if absolute != 0 && reg_top(s,0) {
        let at = (reg_value(s,0)&0xffff_ffff)+(offset as u64);
        if at <= 0xffff_ffff { reg_result(s,code,pcs,1,width,reg_imm(absolute,0,0,at as! u32)); return; }
    }
    let b = reg_use(s,code,pcs,0);
    reg_result(s,code,pcs,1,width,reg_imm(op,0,b,offset));
}

fn reg_save(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u8, offset: u32) {
    let value = reg_use(s,code,pcs,0);
    if op == R_ST32 && reg_top(s,1) {
        let at = (reg_value(s,1)&0xffff_ffff)+(offset as u64);
        if at <= 0xffff_ffff { reg_put(s,code,pcs,reg_imm(R_STA32,0,value,at as! u32)); reg_drop(s,2); return; }
    }
    let address = reg_use(s,code,pcs,1);
    reg_put(s,code,pcs,reg_imm(op,address,value,offset));
    reg_drop(s,2);
}

// An f32 constant other than NaN. The payload of a NaN result depends on
// the operand order, which the immediate forms do not keep.
fn reg_number(s: const RegScratch&, depth: i64) -> bool {
    return reg_top(s,depth) && (reg_value(s,depth)&0x7fff_ffff) <= 0x7f80_0000;
}

fn reg_float(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, op: u32) {
    let kind = R_FADD+((op-0x92) as! u8);
    if reg_number(s,0) && op != 0x95 {
        // Subtracting a constant adds its exact negation.
        var k = reg_value(s,0) as! u32;
        if op == 0x93 { k ^= 0x8000_0000; }
        let b = reg_use(s,code,pcs,1);
        reg_result(s,code,pcs,2,1,reg_imm(if op == 0x94 { R_FMULI } else { R_FADDI },0,b,k));
        return;
    }
    if reg_number(s,1) && op != 0x95 {
        let k = reg_value(s,1) as! u32;
        let b = reg_use(s,code,pcs,0);
        reg_result(s,code,pcs,2,1,reg_imm(if op == 0x94 { R_FMULI } else if op == 0x92 { R_FADDI } else { R_FRSUBI },0,b,k));
        return;
    }
    reg_binary(s,code,pcs,kind);
}

fn reg_select(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&) {
    // A comparison of a value with itself replaces NaNs with a constant.
    let at = s.def;
    let slot = s.base+s.kinds.len-1;
    if at >= 0 && at == code.len-1 && s.kinds[s.kinds.len-1] == V_SLOT && ((code[at] >> 8)&4095) == slot as! u64 {
        let w = code[at];
        let b = (w >> 20)&4095;
        if (w&255) == R_FEQ as u64 && b == (w >> 32)&4095 {
            let yes: i64 = if ((w >> 44)&1) == 0 { 2 } else { 1 };
            let no = 3-yes;
            let i = s.kinds.len-1-yes;
            if reg_top(s,no) && reg_value(s,no) <= 0xffff_ffff && s.kinds[i] == V_LOCAL && s.bits[i] == b {
                let k = reg_value(s,no) as! u32;
                code.pop();
                pcs.pop();
                reg_result(s,code,pcs,3,1,reg_imm(R_NAN,0,b as! i64,k));
                return;
            }
        }
    }
    let d = reg_use(s,code,pcs,0);
    let c = reg_use(s,code,pcs,1);
    let b = reg_use(s,code,pcs,2);
    reg_result(s,code,pcs,3,1,reg_word(R_SELECT,0,b,c,d));
}

// Run an uncommon instruction on the stack interpreter. Its operands and
// results are at the top of the ordinary operand stack.
fn reg_slow(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, pc: i64, pops: i64, pushes: i64) {
    reg_flush(s,code,pcs);
    reg_put(s,code,pcs,reg_imm(R_SLOW,s.base+s.kinds.len,0,pc as! u32));
    reg_drop(s,pops);
    for _ in pushes { reg_push(s,V_SLOT,0); }
}

// Operand slots taken and left by the vector instructions without a
// register form. This mirrors the widths assigned in wasm_dec.
fn reg_simd_shape(sub: u32) -> i64, i64 {
    if sub <= 10 || sub == 92 || sub == 93 { return 1,2; }
    if sub == 11 || (sub >= 88 && sub <= 91) { return 3,0; }
    if sub == 12 { return 0,2; }
    if sub >= 84 && sub <= 87 { return 3,2; }
    if sub >= 15 && sub <= 20 { return 1,2; }
    if sub == 21 || sub == 22 || sub == 24 || sub == 25 || sub == 27 || sub == 29 || sub == 31 || sub == 33 { return 2,1; }
    if sub == 23 || sub == 26 || sub == 28 || sub == 30 || sub == 32 || sub == 34 { return 3,2; }
    if sub == 82 || (sub >= 261 && sub <= 264) || sub == 275 { return 6,2; }
    if sub == 83 || sub == 99 || sub == 100 || sub == 131 || sub == 132 || sub == 163 || sub == 164 || sub == 195 || sub == 196 { return 2,1; }
    if (sub >= 107 && sub <= 109) || (sub >= 139 && sub <= 141) || (sub >= 171 && sub <= 173) || (sub >= 203 && sub <= 205) { return 3,2; }
    if sub == 77 || (sub >= 94 && sub <= 98) || (sub >= 103 && sub <= 106) || (sub >= 124 && sub <= 129) ||
       (sub >= 135 && sub <= 138) || sub == 160 || sub == 161 || (sub >= 167 && sub <= 170) || sub == 192 || sub == 193 ||
       (sub >= 199 && sub <= 202) || sub == 224 || sub == 225 || sub == 227 || sub == 236 || sub == 237 || sub == 239 ||
       (sub >= 248 && sub <= 255) || sub == 116 || sub == 117 || sub == 122 || sub == 148 { return 2,2; }
    return 4,2;
}

fn reg_vector_op(s: RegScratch&, code: u64[>..]&, pcs: u32[>..]&, src: const u32[:], pc: i64) {
    let sub = src[pc]-0x200;
    if sub == 0 { reg_load(s,code,pcs,R_LDV,0,src[pc+1],2); }
    else if sub == 11 {
        let value = reg_pair(s,code,pcs,0);
        let address = reg_use(s,code,pcs,2);
        reg_put(s,code,pcs,reg_imm(R_STV,address,value,src[pc+1]));
        reg_drop(s,3);
    } else if sub == 12 {
        let dst = s.base+s.kinds.len;
        reg_push(s,V_SLOT,0); reg_push(s,V_SLOT,0);
        reg_put(s,code,pcs,reg_imm(R_CONSTV,dst,0,0));
        reg_put(s,code,pcs,(src[pc+1] as u64) | ((src[pc+2] as u64) << 32));
        reg_put(s,code,pcs,(src[pc+3] as u64) | ((src[pc+4] as u64) << 32));
    } else if sub == 17 || sub == 19 {
        let b = reg_use(s,code,pcs,0);
        reg_result(s,code,pcs,1,2,reg_word(R_SPLAT,0,b,0,0));
    } else if sub == 27 || sub == 31 {
        let b = reg_pair(s,code,pcs,0);
        reg_result(s,code,pcs,2,1,reg_word(R_LANE,0,b,src[pc+1] as i64,0));
    } else if sub == 28 || sub == 32 {
        let c = reg_use(s,code,pcs,0);
        let b = reg_pair(s,code,pcs,1);
        reg_result(s,code,pcs,3,2,reg_word(R_PUT,0,b,c,src[pc+1] as i64));
    } else if sub == 228 { reg_vector(s,code,pcs,R_VFADD); }
    else if sub == 229 { reg_vector(s,code,pcs,R_VFSUB); }
    else if sub == 230 { reg_vector(s,code,pcs,R_VFMUL); }
    else if sub == 65 { reg_vector(s,code,pcs,R_VFEQ); }
    else if sub == 67 { reg_vector(s,code,pcs,R_VFLT); }
    else if sub == 78 { reg_vector(s,code,pcs,R_VAND); }
    else if sub == 80 { reg_vector(s,code,pcs,R_VOR); }
    else if sub == 81 { reg_vector(s,code,pcs,R_VXOR); }
    else if sub == 174 { reg_vector(s,code,pcs,R_VIADD); }
    else if sub == 82 {
        let d = reg_pair(s,code,pcs,0);
        let c = reg_pair(s,code,pcs,2);
        let b = reg_pair(s,code,pcs,4);
        reg_result(s,code,pcs,6,2,reg_word(R_VBITS,0,b,c,d));
    } else {
        let pops,pushes = reg_simd_shape(sub);
        reg_slow(s,code,pcs,pc,pops,pushes);
    }
}

// Returns false when the frame or a branch does not fit the encoding. The
// caller then runs this function from its stack bytecode.
fn reg_lower(m: const WasmModule&, idx: i64, code: u64[>..]&, pcs: u32[>..]&) -> bool {
    let f = m.funcs[idx];
    let start = f.code_start;
    let first = code.len;
    var s = RegScratch {base:f.local_slots};
    if s.base >= REG_WINDOW-64 { return false; }
    s.heights.resize(f.code_end-start+1,-1);
    s.places.resize(f.code_end-start+1,-1);
    let src = m.code[..];
    reg_prepare(s,code,pcs,f,src);
    var live = true;
    var pc = start;
    while pc < f.code_end {
        let op = src[pc];
        let next = pc+reg_length(src,pc);
        let rel = pc-start;
        s.pc = pc;
        if s.origins[rel] >= 0 {
            if live { reg_flush(s,code,pcs); }
            else if s.heights[rel] >= 0 {
                live = true;
                s.kinds.clear(); s.bits.clear();
                for _ in s.heights[rel]-s.base { reg_push(s,V_SLOT,0); }
            }
            s.places[rel] = code.len;
            s.def = -1;
        }
        // Nothing can branch into code after an unconditional exit unless
        // an earlier branch recorded its height.
        if !live { pc = next; continue; }
        if s.base+s.kinds.len >= REG_WINDOW-16 { code.resize(first,0); pcs.resize(first,0); return false; }
        s.pc = next;
        if op == 0x20 { reg_push(s,V_LOCAL,src[pc+1]); }
        else if op == OP_SYN_LGET2 { reg_push(s,V_LOCAL,src[pc+1]); reg_push(s,V_LOCAL,(src[pc+1] as u64)+1); }
        else if op == 0x21 { reg_store_local(s,code,pcs,src[pc+1] as i64,1); reg_drop(s,1); }
        else if op == OP_SYN_LSET2 { reg_store_local(s,code,pcs,src[pc+1] as i64,2); reg_drop(s,2); }
        else if op == 0x22 {
            reg_store_local(s,code,pcs,src[pc+1] as i64,1);
            if !reg_top(s,0) { reg_drop(s,1); reg_push(s,V_LOCAL,src[pc+1]); }
        } else if op == OP_SYN_LTEE2 {
            reg_store_local(s,code,pcs,src[pc+1] as i64,2);
            reg_drop(s,2);
            reg_push(s,V_LOCAL,src[pc+1]); reg_push(s,V_LOCAL,(src[pc+1] as u64)+1);
        } else if op == 0x41 || op == 0x43 { reg_push(s,V_CONST,src[pc+1]); }
        else if op == 0x42 || op == 0x44 { reg_push(s,V_CONST,(src[pc+1] as u64) | ((src[pc+2] as u64) << 32)); }
        else if op == 0x1a { reg_drop(s,1); s.def = -1; }
        else if op == OP_SYN_DROP2 { reg_drop(s,2); s.def = -1; }
        else if op == 0x1b { reg_select(s,code,pcs); }
        else if op == OP_SYN_SELECT2 {
            let d = reg_use(s,code,pcs,0);
            let c = reg_pair(s,code,pcs,1);
            let b = reg_pair(s,code,pcs,3);
            reg_result(s,code,pcs,5,2,reg_word(R_SELECT2,0,b,c,d));
        } else if op == 0x23 {
            reg_result(s,code,pcs,0,1,reg_imm(R_GGET,0,0,src[pc+1]));
        } else if op == 0x24 {
            let a = reg_use(s,code,pcs,0);
            reg_put(s,code,pcs,reg_imm(R_GSET,a,0,src[pc+1]));
            reg_drop(s,1);
        } else if op == 0x45 { reg_is_zero(s,code,pcs,false); }
        else if op == 0x50 { reg_is_zero(s,code,pcs,true); }
        else if op >= 0x46 && op <= 0x4f { reg_compare(s,code,pcs,op-0x46,false); }
        else if op >= 0x51 && op <= 0x5a { reg_compare(s,code,pcs,op-0x51,true); }
        else if op >= 0x5b && op <= 0x60 {
            // eq ne lt gt le ge. Inverting < would be wrong for NaNs.
            let y = reg_use(s,code,pcs,0);
            let x = reg_use(s,code,pcs,1);
            let swap = op == 0x5e || op == 0x60;
            let kind = if op <= 0x5c { R_FEQ } else if op <= 0x5e { R_FLT } else { R_FLE };
            reg_result(s,code,pcs,2,1,reg_word(kind,0,if swap { y } else { x },if swap { x } else { y },if op == 0x5c { 1 } else { 0 }));
        } else if (op >= 0x6a && op <= 0x6c) || (op >= 0x71 && op <= 0x76) { reg_integer(s,code,pcs,op); }
        else if op >= 0x7c && op <= 0x7e { reg_binary(s,code,pcs,R_ADD64+((op-0x7c) as! u8)); }
        else if op >= 0x83 && op <= 0x86 { reg_binary(s,code,pcs,R_AND64+((op-0x83) as! u8)); }
        else if op == 0x88 { reg_binary(s,code,pcs,R_SHRU64); }
        else if op == 0x89 { reg_binary(s,code,pcs,R_ROTL64); }
        else if op == 0x8b { reg_unary(s,code,pcs,R_FABS); }
        else if op == 0x8c { reg_unary(s,code,pcs,R_FNEG); }
        else if op == 0x8d { reg_unary(s,code,pcs,R_FCEIL); }
        else if op == 0x8e { reg_unary(s,code,pcs,R_FFLOOR); }
        else if op == 0x8f { reg_unary(s,code,pcs,R_FTRUNC); }
        else if op == 0x91 { reg_unary(s,code,pcs,R_FSQRT); }
        else if op >= 0x92 && op <= 0x95 { reg_float(s,code,pcs,op); }
        else if op == 0xa7 || op == 0xad || op == 0xbc || op == 0xbe { reg_unary(s,code,pcs,R_WRAP); }
        else if op == 0xb2 { reg_unary(s,code,pcs,R_FFROMS); }
        else if op == 0xb3 { reg_unary(s,code,pcs,R_FFROMU); }
        else if op == 0xbd || op == 0xbf { /* same bits */ }
        else if op == 0x28 || op == 0x2a || op == 0x35 { reg_load(s,code,pcs,R_LD32,R_LDA32,src[pc+1],1); }
        else if op == 0x29 || op == 0x2b { reg_load(s,code,pcs,R_LD64,R_LDA64,src[pc+1],1); }
        else if op == 0x2d || op == 0x31 { reg_load(s,code,pcs,R_LD8,0,src[pc+1],1); }
        else if op == 0x2f || op == 0x33 { reg_load(s,code,pcs,R_LD16,0,src[pc+1],1); }
        else if op == 0x36 || op == 0x38 || op == 0x3e { reg_save(s,code,pcs,R_ST32,src[pc+1]); }
        else if op == 0x37 || op == 0x39 { reg_save(s,code,pcs,R_ST64,src[pc+1]); }
        else if op == 0x3a || op == 0x3c { reg_save(s,code,pcs,R_ST8,src[pc+1]); }
        else if op == 0x3b || op == 0x3d { reg_save(s,code,pcs,R_ST16,src[pc+1]); }
        else if op == OP_SYN_JMP {
            reg_flush(s,code,pcs);
            let target = src[pc+1] as i64;
            reg_reach(s,start,target,s.base+s.kinds.len);
            reg_jump(s,code,pcs,reg_imm(R_JMP,0,0,0),target);
            live = false;
        } else if op == OP_SYN_JMP_ZERO {
            let target = src[pc+1] as i64;
            reg_reach(s,start,target,s.base+s.kinds.len-1);
            reg_branch(s,code,pcs,false,target);
        } else if op == OP_SYN_BR || op == OP_SYN_BR_IF {
            let target = src[pc+1] as i64;
            let arity = src[pc+2] as i64;
            let dst = src[pc+3] as i64;
            reg_reach(s,start,target,dst+arity);
            if op == OP_SYN_BR {
                reg_flush(s,code,pcs);
                reg_carry(s,code,pcs,arity,dst);
                reg_jump(s,code,pcs,reg_imm(R_JMP,0,0,0),target);
                live = false;
            } else if arity == 0 || dst == s.base+s.kinds.len-1-arity {
                reg_branch(s,code,pcs,true,target);
            } else {
                // Skip the moves when the branch is not taken.
                reg_branch(s,code,pcs,false,-1);
                let skip = code.len-1;
                s.branches.pop();
                reg_carry(s,code,pcs,arity,dst);
                reg_jump(s,code,pcs,reg_imm(R_JMP,0,0,0),target);
                code[skip] |= reg_distance(code[skip],code.len-skip-1);
                s.def = -1;
            }
        } else if op == OP_SYN_BR_TABLE {
            let count = src[pc+1] as i64;
            let a = reg_use(s,code,pcs,0);
            reg_drop(s,1);
            reg_flush(s,code,pcs);
            let table = code.len;
            reg_put(s,code,pcs,reg_imm(R_TABLE,a,0,count as! u32));
            for _ in count+1 { reg_put(s,code,pcs,0); }
            for i in count+1 {
                let target = src[pc+2+i*3] as i64;
                let arity = src[pc+3+i*3] as i64;
                let dst = src[pc+4+i*3] as i64;
                reg_reach(s,start,target,dst+arity);
                if arity == 0 || dst == s.base+s.kinds.len-arity { s.branches.push(RegPatch {table+1+i,target}); }
                else {
                    // This edge moves its results on a short detour.
                    code[table+1+i] = (code.len-table) as! u64;
                    reg_carry(s,code,pcs,arity,dst);
                    reg_jump(s,code,pcs,reg_imm(R_JMP,0,0,0),target);
                }
            }
            for i in count+1 { if code[table+1+i] == 0 { code[table+1+i] = (table as! u64) | REG_EDGE; } }
            live = false;
        } else if op == OP_SYN_RET {
            let n = src[pc+1] as i64;
            if n == 0 { reg_put(s,code,pcs,reg_imm(R_RET0,0,0,0)); }
            else if n == 1 {
                let a = reg_use(s,code,pcs,0);
                reg_put(s,code,pcs,reg_imm(R_RET1,a,0,0));
            } else {
                reg_flush(s,code,pcs);
                reg_put(s,code,pcs,reg_imm(R_RETN,s.base+s.kinds.len-n,0,n as! u32));
            }
            live = false;
        } else if op == 0x10 {
            let callee = m.funcs[src[pc+1] as i64];
            let results = m.types[callee.type_idx].res_slots;
            reg_flush(s,code,pcs);
            let params = callee.param_slots;
            if callee.is_import { reg_slow(s,code,pcs,pc,params,results); }
            else {
                reg_put(s,code,pcs,reg_imm(R_CALL,s.base+s.kinds.len-params,0,src[pc+1]));
                reg_drop(s,params);
                for _ in results { reg_push(s,V_SLOT,0); }
            }
        } else if op == 0x11 {
            let ty = m.types[src[pc+1] as i64];
            reg_slow(s,code,pcs,pc,ty.param_slots+1,ty.res_slots);
        } else if op == 0x00 || op == OP_SYN_CALL_RET || op == OP_SYN_CALL_IND_RET {
            reg_slow(s,code,pcs,pc,0,0);
            live = false;
        } else if op == OP_SYN_GGET2 { reg_slow(s,code,pcs,pc,0,2); }
        else if op == OP_SYN_GSET2 { reg_slow(s,code,pcs,pc,2,0); }
        else if op == 0x25 || op == 0x40 || op == 0xd1 { reg_slow(s,code,pcs,pc,1,1); }
        else if op == 0x26 { reg_slow(s,code,pcs,pc,2,0); }
        else if op == 0x3f || op == 0xd0 || op == 0xd2 || op == 0x110 { reg_slow(s,code,pcs,pc,0,1); }
        else if op == 0x109 || op == 0x10d { reg_slow(s,code,pcs,pc,0,0); }
        else if op == 0x10f { reg_slow(s,code,pcs,pc,2,1); }
        else if op >= 0x108 && op <= 0x111 { reg_slow(s,code,pcs,pc,3,0); }
        else if op >= 0x200 && op < 0x400 { reg_vector_op(s,code,pcs,src,pc); }
        else if (op >= 0x28 && op <= 0x34) || (op >= 0x67 && op <= 0x69) || (op >= 0x79 && op <= 0x7b) ||
            op == 0x90 || (op >= 0x99 && op <= 0x9f) || (op >= 0xa8 && op <= 0xc4) || (op >= 0x100 && op <= 0x107) {
            reg_slow(s,code,pcs,pc,1,1);
        } else { reg_slow(s,code,pcs,pc,2,1); }
        pc = next;
    }
    // Resolve relative targets now that every label has its place.
    if code.len-first >= 1 << 19 { code.resize(first,0); pcs.resize(first,0); return false; }
    for p in s.branches {
        let place = s.places[p.target-start];
        let w = code[p.word];
        if (w&REG_EDGE) != 0 { code[p.word] = (place-((w&~REG_EDGE) as! i64)) as! u64; }
        else { code[p.word] = w | reg_distance(w,place-p.word-1); }
    }
    return true;
}

// A table edge waiting for its target. Other words never set this bit
// before their distance is known.
const REG_EDGE: u64 = 0x8000_0000_0000_0000;

fn reg_distance(word: u64, distance: i64) -> u64 {
    let op = (word&255) as! u8;
    if op >= R_BR_EQ && op <= R_BR_FLE { return (distance as! u64) << 44; }
    return (distance as! u64) << 32;
}
