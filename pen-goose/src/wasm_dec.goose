// WebAssembly binary decoder and bytecode compiler for Pen guests (Core 1.0,
// sign-ext, sat-trunc, bulk memory, multi-value, reference types, SIMD128,
// tail calls, pen:guest/1, and Squid ABI 8 custom sections).
import std;
import binary;
import protocol;
import text_util;

const VT_I32: u8 = 0x7f;
const VT_I64: u8 = 0x7e;
const VT_F32: u8 = 0x7d;
const VT_F64: u8 = 0x7c;
const VT_V128: u8 = 0x7b;
const VT_FUNCREF: u8 = 0x70;
const VT_EXTERNREF: u8 = 0x6f;

const ABI_NONE: i64 = 0;
const ABI_PEN_GUEST_1: i64 = 1;
const ABI_SQUID: i64 = 2;
const ABI_MOD: i64 = 3;

// Synthetic bytecode opcodes (0x00..0xFF = standard Wasm 1-byte opcodes;
// 0x100 + sub = 0xFC opcodes; 0x200 + sub = 0xFD SIMD opcodes; 0x400+ = synthetic).
const OP_SYN_JMP: u32 = 0x400;         // imm: target_pc
const OP_SYN_JMP_ZERO: u32 = 0x401;    // imm: target_pc (pops i32)
const OP_SYN_BR: u32 = 0x402;          // imm: target_pc, arity_slots, target_height
const OP_SYN_BR_IF: u32 = 0x403;       // imm: target_pc, arity_slots, target_height
const OP_SYN_BR_TABLE: u32 = 0x404;    // imm: count, then (count+1) * (target_pc, arity, height)
const OP_SYN_RET: u32 = 0x405;         // imm: res_slots
const OP_SYN_DROP2: u32 = 0x406;
const OP_SYN_SELECT2: u32 = 0x407;
const OP_SYN_LGET2: u32 = 0x408;       // imm: slot
const OP_SYN_LSET2: u32 = 0x409;       // imm: slot
const OP_SYN_LTEE2: u32 = 0x40a;       // imm: slot
const OP_SYN_GGET2: u32 = 0x40b;       // imm: global_idx
const OP_SYN_GSET2: u32 = 0x40c;       // imm: global_idx
const OP_SYN_CALL_RET: u32 = 0x40d;    // imm: func_idx
const OP_SYN_CALL_IND_RET: u32 = 0x40e;// imm: type_idx, table_idx

fn vt_width(vt: u8) -> i64 {
    if vt == VT_V128 { return 2; }
    return 1;
}

struct WasmType {
    param_start: i64,
    param_len: i64,
    param_slots: i64,
    res_start: i64,
    res_len: i64,
    res_slots: i64,
}

// Retained only as indices and the encoding tag. No guest pointers.
struct CanonicalOptions {
    encoding: u8 = 0,
    realloc: i64 = -1,
}

struct WasmImport {
    lowered: bool = false,
    canonical: CanonicalOptions = CanonicalOptions {},
    mod_span: StrSpan,
    name_span: StrSpan,
    kind: u8,
    type_idx: i64,
}

struct WasmFunc {
    type_idx: i64,
    is_import: bool,
    import_idx: i64,
    code_start: i64,
    code_end: i64,
    param_slots: i64,
    local_slots: i64,
    res_slots: i64,
    name_span: StrSpan,
}

struct WasmTableDef {
    elem_type: u8,
    min: i64,
    max: i64,
    has_max: bool,
}

struct WasmGlobalDef {
    val_type: u8,
    mutable: bool,
    init_lo: u64,
    init_hi: u64,
}

struct WasmExport {
    canonical: CanonicalOptions = CanonicalOptions {},
    name_span: StrSpan,
    kind: u8,
    index: i64,
}

struct WasmDataSeg {
    active: bool,
    mem_idx: i64,
    offset: i64,
    data_start: i64,
    data_len: i64,
}

struct WasmElemSeg {
    active: bool,
    table_idx: i64,
    offset: i64,
    vals_start: i64,
    vals_len: i64,
}

struct GuestSignature {
    name: StrSpan,
    parameter: u8,
    result: u8,
    callback_in: u8,
    callback_out: u8,
}

struct WasmTestEntry {
    kind: i64, // 0 = Check, 1 = Trap
    export_span: StrSpan,
    display_span: StrSpan,
    file_span: StrSpan,
    line: i64,
}

struct WasmTrapSite {
    kind: u8,
    unit: u32,
    start: u32,
    end: u32,
    msg_span: StrSpan,
}

const WIRE_UNIT: u8 = 0;
const WIRE_FLAT_FIXED: u8 = 1;
const WIRE_VAR_U32: u8 = 2;
const WIRE_VAR_F32: u8 = 3;

const VTYPE_UNIT: u8 = 0;
const VTYPE_U32: u8 = 1;
const VTYPE_BOOL: u8 = 2;
const VTYPE_F32: u8 = 3;
const VTYPE_CALLBACK: u8 = 4;
const VTYPE_ARRAY_U32: u8 = 5;
const VTYPE_ARRAY_F32: u8 = 6;

const KERNEL_FLAG_HAS_CONTEXT: u8 = 1;
const KERNEL_FLAG_VARIABLE_OUTPUT: u8 = 2;

struct WasmWireSchema {
    kind: u8,
    wire_tag: u8,
    stride: u32,
    word_tags_start: i64,
    word_tags_len: i64,
    schema_hash: u64,
}

struct WasmKernelEntry {
    id: u32,
    name_span: StrSpan,
    flags: u8,
    in_schema: WasmWireSchema,
    out_schema: WasmWireSchema,
    io_schema_hash: u64,
    impl_hash: u64,
    binding_hash: u64,
    has_ctx: bool,
    ctx_schema: WasmWireSchema,
    ctx_export_span: StrSpan,
    clear_export_span: StrSpan,
}

struct WasmProcessEntry {
    name_span: StrSpan,
    init_export_span: StrSpan,
    step_export_span: StrSpan,
    config: WasmWireSchema,
    command: WasmWireSchema,
    reply: WasmWireSchema,
}

// The interpreter stores word indices. A trap needs the byte address of
// the original instruction, including the module header and earlier sections.
struct WasmSite {
    word: u32,
    offset: u32,
}

root struct WasmModule {
    provider_start: i64 = 0,
    provider_count: i64 = 0,
    graph_start: i64 = -1,
    graph_count: i64 = 0,
    metadata_only: bool = false,
    ok: bool = false,
    err: u8[>..] = [],
    text: u8[>..] = [],
    type_pool: u8[>..] = [],
    types: WasmType[>..] = [],
    imports: WasmImport[>..] = [],
    funcs: WasmFunc[>..] = [],
    num_import_funcs: i64 = 0,
    tables: WasmTableDef[>..] = [],
    has_mem: bool = false,
    mem_min: i64 = 0,
    mem_max: i64 = 65536,
    mem_has_max: bool = false,
    globals: WasmGlobalDef[>..] = [],
    exports: WasmExport[>..] = [],
    has_start: bool = false,
    start_func: i64 = 0,
    data_bytes: u8[>..] = [],
    data_segs: WasmDataSeg[>..] = [],
    elem_vals: u64[>..] = [],
    elem_segs: WasmElemSeg[>..] = [],
    code: u32[>..] = [],
    sites: WasmSite[>..] = [],
    source_url: StrSpan = StrSpan {0,0},
    // Pen / Squid ABI metadata
    abi_kind: i64 = ABI_NONE,
    abi_version: i64 = 0,
    has_invocation_finish: bool = false,
    constants: StrSpan[>..] = [],
    signatures: GuestSignature[>..] = [],
    has_tests: bool = false,
    has_traps: bool = false,
    tests: WasmTestEntry[>..] = [],
    traps: WasmTrapSite[>..] = [],
    kernels: WasmKernelEntry[>..] = [],
    processes: WasmProcessEntry[>..] = [],
    kernel_word_tags: u8[>..] = [],
    transport_budget: u32 = 2097152,
    custom_names: StrSpan[>..] = [],
}

// A reload reuses the inactive slot, including after a partial decode.
fn clear_module(m: WasmModule&) {
    m.provider_start = 0;
    m.provider_count = 0;
    m.graph_start = -1;
    m.graph_count = 0;
    m.metadata_only = false;
    m.ok = false;
    m.err.clear();
    m.text.clear();
    m.type_pool.clear();
    m.types.clear();
    m.imports.clear();
    m.funcs.clear();
    m.num_import_funcs = 0;
    m.tables.clear();
    m.has_mem = false;
    m.mem_min = 0;
    m.mem_max = 65536;
    m.mem_has_max = false;
    m.globals.clear();
    m.exports.clear();
    m.has_start = false;
    m.start_func = 0;
    m.data_bytes.clear();
    m.data_segs.clear();
    m.elem_vals.clear();
    m.elem_segs.clear();
    m.code.clear();
    m.sites.clear();
    m.source_url = StrSpan {0,0};
    m.abi_kind = ABI_NONE;
    m.abi_version = 0;
    m.has_invocation_finish = false;
    m.constants.clear();
    m.signatures.clear();
    m.has_tests = false;
    m.has_traps = false;
    m.tests.clear();
    m.traps.clear();
    m.kernels.clear();
    m.processes.clear();
    m.kernel_word_tags.clear();
    m.transport_budget = 2097152;
    m.custom_names.clear();
}

fn mod_str(m: const WasmModule&, sp: StrSpan) -> const u8[:] {
    return m.text[sp.start..sp.start + sp.len];
}

fn mod_push_str(m: WasmModule&, s: const u8[:]) -> StrSpan {
    let st = m.text.len;
    m.text.append(s);
    return StrSpan { start: st, len: s.len };
}

fn mod_fail(m: WasmModule&, msg: const u8[:]) {
    if m.err.len == 0 {
        m.err.append(msg);
    }
    m.ok = false;
}

fn mod_find_export(m: const WasmModule&, name: const u8[:], kind: u8) -> i64 {
    for ex in m.exports {
        if ex.kind == kind && str_eq(mod_str(m, ex.name_span), name) {
            return ex.index;
        }
    }
    return -1;
}

// Binary cursor
struct Rdr {
    pos: i64,
    end: i64,
    bad: bool,
}

fn r_u8(src: const u8[:], r: Rdr&) -> u8 {
    if r.pos >= r.end { r.bad = true; return 0; }
    let b = src[r.pos];
    r.pos += 1;
    return b;
}

fn r_u32_le(src: const u8[:], r: Rdr&) -> u32 {
    if r.pos + 4 > r.end { r.bad = true; return 0; }
    let v = (src[r.pos] as u32) |
            ((src[r.pos + 1] as u32) << 8) |
            ((src[r.pos + 2] as u32) << 16) |
            ((src[r.pos + 3] as u32) << 24);
    r.pos += 4;
    return v;
}

fn r_u64_le(src: const u8[:], r: Rdr&) -> u64 {
    let lo = r_u32_le(src, r) as u64;
    let hi = r_u32_le(src, r) as u64;
    return lo | (hi << 32);
}

fn r_uleb(src: const u8[:], r: Rdr&) -> u64 {
    var out: u64 = 0;
    var sh: u64 = 0;
    loop {
        if r.pos >= r.end { r.bad = true; return 0; }
        let b = src[r.pos] as u64;
        r.pos += 1;
        out = out | ((b & 0x7f) << sh);
        if (b & 0x80) == 0 { return out; }
        sh += 7;
        if sh >= 70 { r.bad = true; return 0; }
    }
    return out;
}

fn r_sleb(src: const u8[:], r: Rdr&, bits: i64) -> i64 {
    var out: u64 = 0;
    var sh: i64 = 0;
    loop {
        if r.pos >= r.end { r.bad = true; return 0; }
        let b = src[r.pos] as u64;
        r.pos += 1;
        out = out | ((b & 0x7f) << (sh as! u64));
        sh += 7;
        if (b & 0x80) == 0 {
            if sh < 64 && (b & 0x40) != 0 {
                out = out | ((0xffff_ffff_ffff_ffff as u64) << (sh as! u64));
            }
            if bits == 32 {
                return ((out as! u32) as! i32) as i64;
            }
            return out as! i64;
        }
        if sh >= 70 { r.bad = true; return 0; }
    }
    return 0;
}

fn r_str(src: const u8[:], r: Rdr&, m: WasmModule&) -> StrSpan {
    let ln = r_uleb(src, r) as! i64;
    if r.bad || ln < 0 || r.pos + ln > r.end {
        r.bad = true;
        return StrSpan { start: 0, len: 0 };
    }
    let sp = mod_push_str(m, src[r.pos..r.pos + ln]);
    r.pos += ln;
    return sp;
}

// Evaluates a constant init expression (globals, active data/elem offsets).
fn eval_const_expr(src: const u8[:], r: Rdr&, m: const WasmModule&) -> u64, u64 {
    var lo: u64 = 0;
    var hi: u64 = 0;
    loop {
        let op = r_u8(src, r);
        if r.bad { return 0, 0; }
        if op == 0x0b {
            return lo, hi;
        } else if op == 0x41 {
            let v = r_sleb(src, r, 32);
            lo = (v as! u32) as u64;
        } else if op == 0x42 {
            lo = r_sleb(src, r, 64) as! u64;
        } else if op == 0x43 {
            lo = r_u32_le(src, r) as u64;
        } else if op == 0x44 {
            lo = r_u64_le(src, r);
        } else if op == 0x23 {
            let gidx = r_uleb(src, r) as! i64;
            if gidx >= 0 && gidx < m.globals.len {
                lo = m.globals[gidx].init_lo;
                hi = m.globals[gidx].init_hi;
            }
        } else if op == 0xd0 {
            let _ = r_u8(src, r);
            lo = 0;
        } else if op == 0xd2 {
            let fidx = r_uleb(src, r);
            lo = fidx + 1;
        } else if op == 0xfd {
            let sub = r_uleb(src, r);
            if sub == 12 {
                lo = r_u64_le(src, r);
                hi = r_u64_le(src, r);
            } else {
                r.bad = true;
                return 0, 0;
            }
        } else {
            r.bad = true;
            return 0, 0;
        }
    }
    return lo, hi;
}

fn empty_wire_schema() -> WasmWireSchema {
    return WasmWireSchema {
        kind: WIRE_UNIT, wire_tag: VTYPE_UNIT, stride: 0,
        word_tags_start: 0, word_tags_len: 0, schema_hash: 0,
    };
}

fn parse_wire_schema_sec(src: const u8[:], r: Rdr&, m: WasmModule&) -> WasmWireSchema, bool {
    var ws = empty_wire_schema();
    let kind = r_u8(src, r);
    let wtag = r_u8(src, r);
    let words = r_uleb(src, r);
    if r.bad || kind > 3 || words > 0xffffffff { return ws, false; }
    let stride = words as u32;
    let array = wtag == VTYPE_ARRAY_U32 || wtag == VTYPE_ARRAY_F32;
    if kind != WIRE_FLAT_FIXED && stride != 0 { return ws,false; }
    if (kind == 0 && wtag != VTYPE_UNIT) || (kind == WIRE_VAR_U32 && wtag != VTYPE_ARRAY_U32) ||
       (kind == WIRE_VAR_F32 && !array) { return ws,false; }
    ws.kind = kind;
    ws.wire_tag = wtag;
    ws.stride = stride;
    if kind == WIRE_FLAT_FIXED {
        if stride == 0 || 4+words*4 > m.transport_budget as u64 || words > (r.end-r.pos) as u64 {
            return ws,false;
        }
        ws.word_tags_start = m.kernel_word_tags.len;
        ws.word_tags_len = stride as i64;
        for _ in (stride as i64) {
            let wt = r_u8(src, r);
            if r.bad || wt < VTYPE_U32 || wt > VTYPE_F32 || (!array && (stride != 1 || wt != wtag)) {
                return ws,false;
            }
            m.kernel_word_tags.push(wt);
        }
    }
    ws.schema_hash = r_u64_le(src, r);
    if r.bad { return ws, false; }
    return ws, true;
}

fn value_tag(tag: u8) -> bool { tag <= 3 || tag == VTYPE_ARRAY_U32 || tag == VTYPE_ARRAY_F32 }

fn read_signatures(src: const u8[:], r: Rdr&, m: WasmModule&) -> bool {
    let count = r_uleb(src,r);
    if r.bad || count > ((r.end-r.pos)/3) as u64 { return false; }
    for _ in count as i64 {
        let span = r_str(src,r,m);
        let tag = r_u8(src,r);
        var input: u8 = 0;
        var output: u8 = 0;
        if tag == VTYPE_CALLBACK || (tag == 13 && m.abi_version != 8) {
            input = r_u8(src,r);
            output = r_u8(src,r);
            if !value_tag(input) || !value_tag(output) { return false; }
        } else if !value_tag(tag) { return false; }
        let result = r_u8(src,r);
        if r.bad || !value_tag(result) { return false; }
        for f in m.signatures { if mod_str(m,f.name) == mod_str(m,span) { return false; } }
        m.signatures.push(GuestSignature { span,tag,result,input,output });
    }
    let constants = r_uleb(src,r);
    if r.bad || constants > ((r.end-r.pos)/2) as u64 { return false; }
    for _ in constants as i64 {
        m.constants.push(r_str(src,r,m));
        if r_u8(src,r) > 3 || r.bad { return false; }
    }
    return r.pos == r.end;
}

fn read_workers(src: const u8[:], r: Rdr&, m: WasmModule&, kernels: bool) -> bool {
    let ver = r_uleb(src,r);
    let budget = r_uleb(src,r);
    let total = r_uleb(src,r);
    if r.bad || ver != 1 || budget < 8 || budget%4 != 0 || budget > 0xffffffff || total > (r.end-r.pos) as u64 {
        return false;
    }
    // The two manifests can occur in either order. The worker transport is shared.
    for span in m.custom_names[..m.custom_names.len-1] {
        let name = mod_str(m,span);
        if name == "squid:kernels" || name == "squid:processes" {
            if kernels == (name == "squid:kernels") || budget != m.transport_budget as u64 { return false; }
        }
    }
    m.transport_budget = budget as u32;
    let cnt = total as i64;
    if kernels {
        for kid in cnt {
            let ksp = r_str(src, r, m);
            let fl = r_u8(src, r);
            if r.bad || fl > 3 { return false; }
            for k in m.kernels { if mod_str(m,k.name_span) == mod_str(m,ksp) { return false; } }
            let in_sc, ok_in = parse_wire_schema_sec(src, r, m);
            if !ok_in || in_sc.kind != WIRE_FLAT_FIXED || in_sc.wire_tag < VTYPE_ARRAY_U32 { return false; }
            let out_sc, ok_out = parse_wire_schema_sec(src, r, m);
            if !ok_out { return false; }
            if (fl & KERNEL_FLAG_VARIABLE_OUTPUT) != 0 {
                if (out_sc.kind != WIRE_VAR_U32 && out_sc.kind != WIRE_VAR_F32) ||
                   out_sc.wire_tag != VTYPE_ARRAY_U32 { return false; }
            } else if out_sc.kind != WIRE_FLAT_FIXED || out_sc.wire_tag < VTYPE_ARRAY_U32 { return false; }
            let io_h = r_u64_le(src, r);
            let impl_h = r_u64_le(src, r);
            let bind_h = r_u64_le(src, r);
            if r.bad { return false; }
            let has_ctx = (fl & KERNEL_FLAG_HAS_CONTEXT) != 0;
            var ctx_sc = empty_wire_schema();
            var ctx_exp = StrSpan { start: 0, len: 0 };
            var clr_exp = StrSpan { start: 0, len: 0 };
            if has_ctx {
                let cs, ok_cs = parse_wire_schema_sec(src, r, m);
                if !ok_cs || cs.kind == 0 { return false; }
                ctx_sc = cs;
                ctx_exp = r_str(src, r, m);
                clr_exp = r_str(src, r, m);
                if r.bad { return false; }
            }
            m.kernels.push(WasmKernelEntry {
                id: kid as! u32,
                name_span: ksp,
                flags: fl,
                in_schema: in_sc,
                out_schema: out_sc,
                io_schema_hash: io_h,
                impl_hash: impl_h,
                binding_hash: bind_h,
                has_ctx: has_ctx,
                ctx_schema: ctx_sc,
                ctx_export_span: ctx_exp,
                clear_export_span: clr_exp,
            });
        }
    } else {
        for _ in cnt {
            let name = r_str(src,r,m);
            let init = r_str(src,r,m);
            let step = r_str(src,r,m);
            if r.bad { return false; }
            for process in m.processes { if mod_str(m,process.name_span) == mod_str(m,name) { return false; } }
            let config,ok0 = parse_wire_schema_sec(src,r,m);
            let command,ok1 = parse_wire_schema_sec(src,r,m);
            let reply,ok2 = parse_wire_schema_sec(src,r,m);
            if !ok0 || !ok1 || !ok2 { return false; }
            m.processes.push(WasmProcessEntry {name,init,step,config,command,reply});
        }
    }
    return !r.bad && r.pos == r.end;
}

fn parse_custom_section(src: const u8[:], sec_start: i64, sec_end: i64, m: WasmModule&, names: Rdr[>..]&) {
    var r = Rdr { pos: sec_start, end: sec_end, bad: false };
    let name_sp = r_str(src, r, m);
    if r.bad { return; }
    m.custom_names.push(name_sp);
    let name = mod_str(m, name_sp);
    let p_start = r.pos;
    let p_end = sec_end;

    if str_eq(name, "squid:abi") {
        let ver = r_uleb(src, r) as! i64;
        if r.bad || m.abi_kind == ABI_SQUID || (ver != 2 && ver != 3 && ver != 8) {
            mod_fail(m, "invalid_abi: duplicate or unsupported squid:abi");
            return;
        }
        m.abi_kind = ABI_SQUID;
        m.abi_version = ver;
        if !read_signatures(src,r,m) { mod_fail(m,"invalid_abi: invalid squid:abi signatures"); }
        return;
    }
    if str_eq(name, "squid:invocation") {
        if m.has_invocation_finish || p_end - p_start != 1 || src[p_start] != 1 {
            mod_fail(m, "invalid_abi: invalid squid:invocation");
            return;
        }
        m.has_invocation_finish = true;
        return;
    }
    if str_eq(name, "squid:tests") {
        let ver = r_u8(src, r);
        if r.bad || ver != 1 || m.has_tests {
            mod_fail(m,"invalid_abi: duplicate or unsupported squid:tests");
            return;
        }
        m.has_tests = true;
        let cnt = r_uleb(src, r) as! i64;
        if r.bad || cnt < 0 || cnt > (r.end-r.pos)/5 { mod_fail(m,"invalid_abi: truncated tests"); return; }
        for _ in cnt {
            let kind: i64 = r_u8(src, r);
            let exp_sp = r_str(src, r, m);
            let disp_sp = r_str(src, r, m);
            let file_sp = r_str(src, r, m);
            let line = r_uleb(src, r) as! i64;
            if r.bad || kind > 1 { mod_fail(m,"invalid_abi: malformed test"); return; }
            m.tests.push(WasmTestEntry {
                kind: kind,
                export_span: exp_sp,
                display_span: disp_sp,
                file_span: file_sp,
                line: line,
            });
        }
        if r.pos != r.end { mod_fail(m,"invalid_abi: trailing test metadata"); }
        return;
    }
    if str_eq(name, "squid:traps") {
        let ver = r_u8(src, r);
        if m.has_traps { mod_fail(m,"invalid_abi: more than one squid:traps section"); return; }
        m.has_traps = true;
        if r.bad || ver != 1 { mod_fail(m,"invalid_abi: unsupported squid:traps version"); return; }
        let cnt = r_u32_le(src,r) as i64;
        if r.bad || cnt > (r.end-r.pos)/17 { mod_fail(m,"invalid_abi: truncated squid:traps entries"); return; }
        for _ in cnt {
            let kind = r_u8(src, r);
            if kind < 1 || kind > 3 { mod_fail(m,"invalid_abi: unknown squid:traps kind"); return; }
            let unit = r_u32_le(src, r);
            let start = r_u32_le(src, r);
            let end = r_u32_le(src, r);
            let mlen = r_u32_le(src, r) as i64;
            if r.bad || mlen > r.end-r.pos { mod_fail(m,"invalid_abi: truncated squid:traps message"); return; }
            let message = src[r.pos..r.pos+mlen];
            var encoded: u8[>..] = [];
            each_utf8(message) { push_utf8(encoded,it); }
            if encoded[..] != message { mod_fail(m,"invalid_abi: invalid UTF-8 in squid:traps message"); return; }
            let msp = mod_push_str(m,message);
            r.pos += mlen;
            m.traps.push(WasmTrapSite { kind: kind, unit: unit, start: start, end: end, msg_span: msp });
        }
        if r.pos != r.end { mod_fail(m,"invalid_abi: trailing squid:traps bytes"); }
        return;
    }
    if name == "squid:kernels" || name == "squid:processes" {
        if !read_workers(src,r,m,name == "squid:kernels") { mod_fail(m,"invalid_abi: invalid worker manifest"); }
        return;
    }
    if name == "sourceMappingURL" {
        let span = r_str(src,r,m);
        if !r.bad && r.pos == r.end { m.source_url = span; }
    } else if name == "name" {
        // A custom section can precede the function section.
        names.push(r);
    }
}

// Debug metadata is optional. A damaged subsection must never consume the
// next subsection or prevent a well-formed program from running.
fn read_function_names(src: const u8[:], section: Rdr, m: WasmModule&) {
    var r = section;
    while r.pos < r.end {
        let id = r_u8(src,r);
        let size = r_uleb(src,r) as! i64;
        if r.bad || size < 0 || size > r.end-r.pos { return; }
        var part = Rdr {pos:r.pos,end:r.pos+size,bad:false};
        r.pos += size;
        if id != 1 { continue; }
        let count = r_uleb(src,part) as! i64;
        if part.bad || count < 0 || count > (part.end-part.pos)/2 { continue; }
        for _ in count {
            let index = r_uleb(src,part) as! i64;
            let name = r_str(src,part,m);
            if part.bad { break; }
            if index >= 0 && index < m.funcs.len && valid_utf8_bytes(mod_str(m,name)) {
                m.funcs[index].name_span = name;
            }
        }
    }
}

// Control frame used during function bytecode compilation.
struct CtrlFrame {
    kind: i64,          // 0=func, 1=block, 2=loop, 3=if
    block_type: i64 = -1,
    param_slots: i64 = 0,
    res_slots: i64 = 0,
    start_height: i64 = 0,  // operand stack height BEFORE params
    start_vlen: i64 = 0,    // vwidths.len BEFORE params
    loop_pc: i64 = 0,
    else_patch: i64 = -1,   // code idx of JMP_ZERO target (or -1)
    else_seen: bool = false,
    end_patches_head: i64 = -1,
    unreachable: bool = false,
}

struct PatchNode {
    code_idx: i64,
    next: i64,
}

root struct CompilerScratch {
    // Check compiler output with the same reader and index checks as the
    // interpreter. No VM slots, width stack or jump patches are needed.
    checking: bool = false,
    vwidths: u8[>..] = [],
    vheight: i64 = 0,
    ctrls: CtrlFrame[>..] = [],
    patches: PatchNode[>..] = [],
    local_off: i64[>..] = [],
    local_wide: u8[>..] = [],
}

fn cs_push_val(cs: CompilerScratch&, w: u8) {
    if cs.checking { return; }
    cs.vwidths.push(w);
    cs.vheight += w as i64;
}

fn cs_pop_val(cs: CompilerScratch&) -> u8 {
    if cs.checking { return 1; }
    let top_ctrl .= cs.ctrls[cs.ctrls.len - 1];
    if cs.vwidths.len <= top_ctrl.start_vlen {
        return 1;
    }
    let w = cs.vwidths[cs.vwidths.len - 1];
    cs.vwidths.pop();
    cs.vheight -= w as i64;
    return w;
}

fn cs_pop_n(cs: CompilerScratch&, n: i64) {
    for _ in n {
        let _ = cs_pop_val(cs);
    }
}

fn cs_emit(m: WasmModule&, v: u32) -> i64 {
    if m.metadata_only { return -1; }
    let idx = m.code.len;
    m.code.push(v);
    return idx;
}

fn cs_emit_u64(m: WasmModule&, v: u64) {
    if m.metadata_only { return; }
    m.code.push((v & 0xffff_ffff) as! u32);
    m.code.push((v >> 32) as! u32);
}

fn cs_add_end_patch(cs: CompilerScratch&, ctrl_idx: i64, code_idx: i64) {
    let head = cs.ctrls[ctrl_idx].end_patches_head;
    let node_idx = cs.patches.len;
    cs.patches.push(PatchNode { code_idx: code_idx, next: head });
    cs.ctrls[ctrl_idx].end_patches_head = node_idx;
}

fn cs_patch_all_ends(cs: CompilerScratch&, m: WasmModule&, ctrl_idx: i64, target_pc: u32) {
    var cur = cs.ctrls[ctrl_idx].end_patches_head;
    while cur >= 0 {
        let p = cs.patches[cur];
        m.code[p.code_idx] = target_pc;
        cur = p.next;
    }
    cs.ctrls[ctrl_idx].end_patches_head = -1;
}

fn cs_block_type(src: const u8[:], r: Rdr&, m: const WasmModule&) -> i64, i64, i64, i64, i64 {
    // Returns (param_cnt, param_slots, res_cnt, res_slots, type_idx_or_neg)
    if r.pos >= r.end { r.bad = true; return 0, 0, 0, 0, 0; }
    let first = src[r.pos];
    if first == 0x40 {
        r.pos += 1;
        return 0, 0, 0, 0, -1;
    }
    if first == VT_I32 || first == VT_I64 || first == VT_F32 || first == VT_F64 ||
       first == VT_V128 || first == VT_FUNCREF || first == VT_EXTERNREF {
        r.pos += 1;
        return 0, 0, 1, vt_width(first), -(first as i64);
    }
    let tidx = r_sleb(src, r, 33);
    if r.bad || tidx < 0 || tidx >= m.types.len {
        r.bad = true;
        return 0, 0, 0, 0, -1;
    }
    let ty = m.types[tidx];
    return ty.param_len, ty.param_slots, ty.res_len, ty.res_slots, tidx;
}

fn cs_push_block_results(cs: CompilerScratch&, m: const WasmModule&, bt_tag: i64, res_cnt: i64) {
    if bt_tag == -1 { return; }
    if bt_tag < -1 {
        let vt = (-bt_tag) as! u8;
        cs_push_val(cs, vt_width(vt) as! u8);
        return;
    }
    let ty = m.types[bt_tag];
    for i in ty.res_len {
        let vt = m.type_pool[ty.res_start + i];
        cs_push_val(cs, vt_width(vt) as! u8);
    }
}

fn cs_set_unreachable(cs: CompilerScratch&) {
    let idx = cs.ctrls.len - 1;
    cs.ctrls[idx].unreachable = true;
    let target_vlen = cs.ctrls[idx].start_vlen;
    while cs.vwidths.len > target_vlen {
        let w = cs.vwidths[cs.vwidths.len - 1];
        cs.vwidths.pop();
        cs.vheight -= w as i64;
    }
}

// Keep only calls and instructions that can trap. In particular there is
// no debug table for local accesses or constants, nor for validation alone.
fn wasm_site(m: WasmModule&, offset: i64) {
    if !m.metadata_only { m.sites.push(WasmSite {m.code.len as! u32,offset as! u32}); }
}

fn compile_func_body(
    src: const u8[:],
    body_start: i64,
    body_end: i64,
    func_idx: i64,
    m: WasmModule&,
    cs: CompilerScratch&,
) -> bool {
    let checking = cs.checking;
    var r = Rdr { pos: body_start, end: body_end, bad: false };
    cs.vwidths.clear();
    cs.vheight = 0;
    cs.ctrls.clear();
    cs.patches.clear();
    cs.local_off.clear();
    cs.local_wide.clear();

    let ty = m.types[m.funcs[func_idx].type_idx];
    var local_count = ty.param_len;
    var slot_cur: i64 = 0;
    if !checking {
        for i in ty.param_len {
            let vt = m.type_pool[ty.param_start + i];
            let w = vt_width(vt);
            cs.local_off.push(slot_cur);
            cs.local_wide.push(w as! u8);
            slot_cur += w;
        }
    }
    let param_slots = slot_cur;

    let local_decl_cnt = r_uleb(src, r) as! i64;
    if r.bad { mod_fail(m, "bad local decl count"); return false; }
    for _ in local_decl_cnt {
        let cnt = r_uleb(src, r) as! i64;
        let vt = r_u8(src, r);
        if r.bad || cnt < 0 || cnt > 0xffff_ffff - local_count {
            mod_fail(m, "bad local decl");
            return false;
        }
        local_count += cnt;
        if checking { continue; }
        let w = vt_width(vt);
        for _ in cnt {
            cs.local_off.push(slot_cur);
            cs.local_wide.push(w as! u8);
            slot_cur += w;
        }
    }
    let total_local_slots = slot_cur;

    let code_start = m.code.len;
    m.funcs[func_idx].code_start = code_start;
    m.funcs[func_idx].param_slots = param_slots;
    m.funcs[func_idx].local_slots = total_local_slots;
    m.funcs[func_idx].res_slots = ty.res_slots;

    // Push function control frame (operands start at total_local_slots).
    cs.vheight = total_local_slots;
    cs.ctrls.push(CtrlFrame {
        kind: 0,
        res_slots: ty.res_slots,
        start_height: total_local_slots,
        loop_pc: code_start,
    });

    while r.pos < r.end && cs.ctrls.len > 0 && !r.bad {
        let at = r.pos;
        let op = src[r.pos];
        r.pos += 1;
        if op >= 0x20 && op <= 0x22 {
            // Local access accounts for over half the instructions in the
            // Squid games. Decode the common one- and two-byte indices here.
            var lidx: i64 = 0;
            if r.pos < r.end && src[r.pos] < 128 {
                lidx = src[r.pos] as i64;
                r.pos += 1;
            } else if r.pos + 1 < r.end && src[r.pos + 1] < 128 {
                lidx = (src[r.pos] & 0x7f) as i64 + (src[r.pos + 1] as i64) * 128;
                r.pos += 2;
            } else { lidx = r_uleb(src, r) as! i64; }
            if lidx < 0 || lidx >= local_count { mod_fail(m, "local index OOB"); return false; }
            if checking { continue; }
            let off = cs.local_off[lidx];
            let w = cs.local_wide[lidx];
            if op == 0x20 {
                m.code.push(if w == 2 { OP_SYN_LGET2 } else { 0x20 });
                m.code.push(off as! u32);
                cs.vwidths.push(w);
                cs.vheight += w as i64;
            } else if op == 0x21 {
                let _ = cs_pop_val(cs);
                m.code.push(if w == 2 { OP_SYN_LSET2 } else { 0x21 });
                m.code.push(off as! u32);
            } else {
                m.code.push(if w == 2 { OP_SYN_LTEE2 } else { 0x22 });
                m.code.push(off as! u32);
            }
        } else if op >= 0x28 && op <= 0x3e {
            wasm_site(m,at);
            // Scalar loads and stores have the same two immediate operands.
            let _align = r_uleb(src, r);
            let offset = r_uleb(src, r) as! u32;
            if checking { continue; }
            let _ = cs_pop_val(cs);
            if op < 0x36 { cs_push_val(cs, 1); } else { let _ = cs_pop_val(cs); }
            m.code.push(op as u32);
            m.code.push(offset);
        } else if op == 0x41 || op == 0x43 {
            // i32.const, f32.const
            let v = if op == 0x41 { r_sleb(src, r, 32) as! u32 } else { r_u32_le(src, r) };
            if checking { continue; }
            m.code.push(op as u32);
            m.code.push(v);
            cs_push_val(cs, 1);
        } else if op == 0x42 || op == 0x44 {
            // i64.const, f64.const
            let v = if op == 0x42 { r_sleb(src, r, 64) as! u64 } else { r_u64_le(src, r) };
            if checking { continue; }
            m.code.push(op as u32);
            cs_emit_u64(m, v);
            cs_push_val(cs, 1);
        } else if op >= 0x45 && op <= 0xc4 {
            if checking { continue; }
            if (op >= 0x6d && op <= 0x70) || (op >= 0x7f && op <= 0x82) ||
               (op >= 0xa8 && op <= 0xab) || (op >= 0xae && op <= 0xb1) { wasm_site(m,at); }
            // Core numeric unary/binary ops (all 1-slot in, 1-slot out)
            let is_unary = op == 0x45 || op == 0x50 ||
                (op >= 0x67 && op <= 0x69) ||
                (op >= 0x79 && op <= 0x7b) ||
                (op >= 0x8b && op <= 0x91) ||
                (op >= 0x99 && op <= 0x9f) ||
                (op >= 0xa7 && op <= 0xc4);
            let _ = cs_pop_val(cs);
            if !is_unary { let _ = cs_pop_val(cs); }
            let _ = cs_emit(m, op as u32);
            cs_push_val(cs, 1);
        } else if op == 0x00 {
            wasm_site(m,at);
            // unreachable
            let _ = cs_emit(m, 0x00);
            cs_set_unreachable(cs);
        } else if op == 0x01 {
            // nop
        } else if op == 0x02 || op == 0x03 || op == 0x04 {
            // block (0x02), loop (0x03), if (0x04)
            let pcnt, pslots, rcnt, rslots, btag = cs_block_type(src, r, m);
            if r.bad { mod_fail(m, "invalid block type"); return false; }
            let kind = (op as i64) - 1;
            if checking {
                cs.ctrls.push(CtrlFrame { kind: kind });
                continue;
            }
            var else_patch: i64 = -1;
            if op == 0x04 {
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, OP_SYN_JMP_ZERO);
                else_patch = cs_emit(m, 0);
            }
            let start_h = if cs.vheight >= pslots { cs.vheight - pslots } else { total_local_slots };
            let start_vl = if cs.vwidths.len >= pcnt { cs.vwidths.len - pcnt } else { 0 };
            cs.ctrls.push(CtrlFrame {
                kind: kind,
                block_type: btag,
                param_slots: pslots,
                res_slots: rslots,
                start_height: start_h,
                start_vlen: start_vl,
                loop_pc: m.code.len,
                else_patch: else_patch,
            });
        } else if op == 0x05 {
            // else
            let ci = cs.ctrls.len - 1;
            if ci < 0 || cs.ctrls[ci].kind != 3 || cs.ctrls[ci].else_seen {
                mod_fail(m, "unexpected else");
                return false;
            }
            cs.ctrls[ci].else_seen = true;
            if checking { continue; }
            let _ = cs_emit(m, OP_SYN_JMP);
            let jmp_patch = cs_emit(m, 0);
            cs_add_end_patch(cs, ci, jmp_patch);
            let else_pc = m.code.len as! u32;
            if cs.ctrls[ci].else_patch >= 0 {
                m.code[cs.ctrls[ci].else_patch] = else_pc;
                cs.ctrls[ci].else_patch = -1;
            }
            cs.ctrls[ci].unreachable = false;
            // Restore operand stack to block entry + params
            let svl = cs.ctrls[ci].start_vlen;
            while cs.vwidths.len > svl {
                let w = cs.vwidths[cs.vwidths.len - 1];
                cs.vwidths.pop();
                cs.vheight -= w as i64;
            }
            let btag = cs.ctrls[ci].block_type;
            if btag >= 0 {
                let bty = m.types[btag];
                for pi in bty.param_len {
                    let vt = m.type_pool[bty.param_start + pi];
                    cs_push_val(cs, vt_width(vt) as! u8);
                }
            }
        } else if op == 0x0b {
            // end
            let ci = cs.ctrls.len - 1;
            if checking { cs.ctrls.pop(); continue; }
            let end_pc = m.code.len as! u32;
            if cs.ctrls[ci].kind == 3 && !cs.ctrls[ci].else_seen && cs.ctrls[ci].else_patch >= 0 {
                m.code[cs.ctrls[ci].else_patch] = end_pc;
            }
            cs_patch_all_ends(cs, m, ci, end_pc);
            let kind = cs.ctrls[ci].kind;
            let svl = cs.ctrls[ci].start_vlen;
            let sh = cs.ctrls[ci].start_height;
            let rslots = cs.ctrls[ci].res_slots;
            let btag = cs.ctrls[ci].block_type;
            cs.ctrls.pop();
            if kind == 0 {
                let _ = cs_emit(m, OP_SYN_RET);
                let _ = cs_emit(m, rslots as! u32);
                break;
            } else {
                while cs.vwidths.len > svl {
                    let w = cs.vwidths[cs.vwidths.len - 1];
                    cs.vwidths.pop();
                    cs.vheight -= w as i64;
                }
                cs.vheight = sh;
                cs_push_block_results(cs, m, btag, 0);
            }
        } else if op == 0x0c || op == 0x0d {
            // br (0x0c), br_if (0x0d)
            let depth = r_uleb(src, r) as! i64;
            if op == 0x0d { let _ = cs_pop_val(cs); }
            let target_ci = cs.ctrls.len - 1 - depth;
            if target_ci < 0 || target_ci >= cs.ctrls.len { mod_fail(m, "br depth out of range"); return false; }
            if checking { continue; }
            let tctrl = cs.ctrls[target_ci];
            let arity = if tctrl.kind == 2 { tctrl.param_slots } else { tctrl.res_slots };
            let _ = cs_emit(m, if op == 0x0c { OP_SYN_BR } else { OP_SYN_BR_IF });
            let pc_slot = cs_emit(m, if tctrl.kind == 2 { tctrl.loop_pc as! u32 } else { 0 });
            if tctrl.kind != 2 {
                cs_add_end_patch(cs, target_ci, pc_slot);
            }
            let _ = cs_emit(m, arity as! u32);
            let _ = cs_emit(m, tctrl.start_height as! u32);
            if op == 0x0c {
                cs_set_unreachable(cs);
            }
        } else if op == 0x0e {
            // br_table
            let cnt = r_uleb(src, r) as! i64;
            if cnt < 0 || cnt >= r.end - r.pos { mod_fail(m, "bad br_table length"); return false; }
            let _ = cs_pop_val(cs);
            let _ = cs_emit(m, OP_SYN_BR_TABLE);
            let _ = cs_emit(m, cnt as! u32);
            for _ in cnt + 1 {
                let d = r_uleb(src, r) as! i64;
                let target_ci = cs.ctrls.len - 1 - d;
                if target_ci < 0 || target_ci >= cs.ctrls.len { mod_fail(m, "br_table depth out of range"); return false; }
                if checking { continue; }
                let tctrl = cs.ctrls[target_ci];
                let arity = if tctrl.kind == 2 { tctrl.param_slots } else { tctrl.res_slots };
                let pc_slot = cs_emit(m, if tctrl.kind == 2 { tctrl.loop_pc as! u32 } else { 0 });
                if tctrl.kind != 2 {
                    cs_add_end_patch(cs, target_ci, pc_slot);
                }
                let _ = cs_emit(m, arity as! u32);
                let _ = cs_emit(m, tctrl.start_height as! u32);
            }
            cs_set_unreachable(cs);
        } else if op == 0x0f {
            // return
            let _ = cs_emit(m, OP_SYN_RET);
            let _ = cs_emit(m, ty.res_slots as! u32);
            cs_set_unreachable(cs);
        } else if op == 0x10 || op == 0x12 {
            wasm_site(m,at);
            // call (0x10), return_call (0x12)
            let fidx = r_uleb(src, r) as! i64;
            if fidx < 0 || fidx >= m.funcs.len { mod_fail(m, "call index OOB"); return false; }
            if checking { continue; }
            let cty = m.types[m.funcs[fidx].type_idx];
            cs_pop_n(cs, cty.param_len);
            let _ = cs_emit(m, if op == 0x10 { 0x10 } else { OP_SYN_CALL_RET });
            let _ = cs_emit(m, fidx as! u32);
            if op == 0x12 {
                cs_set_unreachable(cs);
            } else {
                for ri in cty.res_len {
                    let vt = m.type_pool[cty.res_start + ri];
                    cs_push_val(cs, vt_width(vt) as! u8);
                }
            }
        } else if op == 0x11 || op == 0x13 {
            wasm_site(m,at);
            // call_indirect (0x11), return_call_indirect (0x13)
            let tidx = r_uleb(src, r) as! i64;
            let tbl = r_uleb(src, r) as! i64;
            if tidx < 0 || tidx >= m.types.len { mod_fail(m, "call_indirect type OOB"); return false; }
            if checking { continue; }
            let cty = m.types[tidx];
            let _ = cs_pop_val(cs); // table index
            cs_pop_n(cs, cty.param_len);
            let _ = cs_emit(m, if op == 0x11 { 0x11 } else { OP_SYN_CALL_IND_RET });
            let _ = cs_emit(m, tidx as! u32);
            let _ = cs_emit(m, tbl as! u32);
            if op == 0x13 {
                cs_set_unreachable(cs);
            } else {
                for ri in cty.res_len {
                    let vt = m.type_pool[cty.res_start + ri];
                    cs_push_val(cs, vt_width(vt) as! u8);
                }
            }
        } else if op == 0x1a {
            // drop
            let w = cs_pop_val(cs);
            let _ = cs_emit(m, if w == 2 { OP_SYN_DROP2 } else { 0x1a });
        } else if op == 0x1b || op == 0x1c {
            // select / typed select
            var sel_w: u8 = 1;
            if op == 0x1c {
                let n = r_uleb(src, r) as! i64;
                if n != 1 { mod_fail(m, "bad typed select"); return false; }
                sel_w = vt_width(r_u8(src, r)) as! u8;
            }
            let _ = cs_pop_val(cs); // cond
            let w2 = cs_pop_val(cs);
            let w1 = cs_pop_val(cs);
            if op == 0x1b { sel_w = w1; if w2 == 2 { sel_w = 2; } }
            let _ = cs_emit(m, if sel_w == 2 { OP_SYN_SELECT2 } else { 0x1b });
            cs_push_val(cs, sel_w);
        } else if op == 0x23 || op == 0x24 {
            // global.get / global.set
            let gidx = r_uleb(src, r) as! i64;
            if gidx < 0 || gidx >= m.globals.len { mod_fail(m, "global index OOB"); return false; }
            if checking { continue; }
            let w = vt_width(m.globals[gidx].val_type) as! u8;
            if op == 0x23 {
                let _ = cs_emit(m, if w == 2 { OP_SYN_GGET2 } else { 0x23 });
                let _ = cs_emit(m, gidx as! u32);
                cs_push_val(cs, w);
            } else {
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, if w == 2 { OP_SYN_GSET2 } else { 0x24 });
                let _ = cs_emit(m, gidx as! u32);
            }
        } else if op == 0x25 || op == 0x26 {
            wasm_site(m,at);
            // table.get / table.set
            let tbl = r_uleb(src, r) as! u32;
            if op == 0x25 {
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x25);
                let _ = cs_emit(m, tbl);
                cs_push_val(cs, 1);
            } else {
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x26);
                let _ = cs_emit(m, tbl);
            }
        } else if op == 0x3f {
            // memory.size
            let _mem = r_uleb(src, r);
            let _ = cs_emit(m, 0x3f);
            cs_push_val(cs, 1);
        } else if op == 0x40 {
            // memory.grow
            let _mem = r_uleb(src, r);
            let _ = cs_pop_val(cs);
            let _ = cs_emit(m, 0x40);
            cs_push_val(cs, 1);
        } else if op == 0xd0 {
            // ref.null
            let _ht = r_u8(src, r);
            let _ = cs_emit(m, 0xd0);
            cs_push_val(cs, 1);
        } else if op == 0xd1 {
            // ref.is_null
            let _ = cs_pop_val(cs);
            let _ = cs_emit(m, 0xd1);
            cs_push_val(cs, 1);
        } else if op == 0xd2 {
            // ref.func
            let fidx = r_uleb(src, r) as! u32;
            let _ = cs_emit(m, 0xd2);
            let _ = cs_emit(m, fidx);
            cs_push_val(cs, 1);
        } else if op == 0xfc {
            wasm_site(m,at);
            let sub = r_uleb(src, r) as! u32;
            if sub <= 7 {
                // saturating truncations: 1 -> 1
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x100 + sub);
                cs_push_val(cs, 1);
            } else if sub == 8 {
                // memory.init seg, mem
                let seg = r_uleb(src, r) as! u32;
                let _mem = r_uleb(src, r);
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x108);
                let _ = cs_emit(m, seg);
            } else if sub == 9 {
                // data.drop seg
                let seg = r_uleb(src, r) as! u32;
                let _ = cs_emit(m, 0x109);
                let _ = cs_emit(m, seg);
            } else if sub == 10 {
                // memory.copy dst_mem, src_mem
                let _d = r_uleb(src, r);
                let _s = r_uleb(src, r);
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x10a);
            } else if sub == 11 {
                // memory.fill mem
                let _mem = r_uleb(src, r);
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x10b);
            } else if sub == 12 {
                // table.init elem, tbl
                let elem = r_uleb(src, r) as! u32;
                let tbl = r_uleb(src, r) as! u32;
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x10c);
                let _ = cs_emit(m, elem);
                let _ = cs_emit(m, tbl);
            } else if sub == 13 {
                // elem.drop elem
                let elem = r_uleb(src, r) as! u32;
                let _ = cs_emit(m, 0x10d);
                let _ = cs_emit(m, elem);
            } else if sub == 14 {
                // table.copy dst, src
                let dst = r_uleb(src, r) as! u32;
                let src_t = r_uleb(src, r) as! u32;
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x10e);
                let _ = cs_emit(m, dst);
                let _ = cs_emit(m, src_t);
            } else if sub == 15 {
                // table.grow tbl
                let tbl = r_uleb(src, r) as! u32;
                cs_pop_n(cs, 2);
                let _ = cs_emit(m, 0x10f);
                let _ = cs_emit(m, tbl);
                cs_push_val(cs, 1);
            } else if sub == 16 {
                // table.size tbl
                let tbl = r_uleb(src, r) as! u32;
                let _ = cs_emit(m, 0x110);
                let _ = cs_emit(m, tbl);
                cs_push_val(cs, 1);
            } else if sub == 17 {
                // table.fill tbl
                let tbl = r_uleb(src, r) as! u32;
                cs_pop_n(cs, 3);
                let _ = cs_emit(m, 0x111);
                let _ = cs_emit(m, tbl);
            } else {
                mod_fail(m, "unsupported 0xFC opcode");
                return false;
            }
        } else if op == 0xfd {
            wasm_site(m,at);
            // Use the strict operation when it is a permitted result of
            // relaxed SIMD. Normalize before computing operand widths.
            let raw = r_uleb(src,r);
            if raw > 275 || raw == 154 || raw == 162 || raw == 165 || raw == 166 ||
               raw == 175 || raw == 176 || (raw >= 178 && raw <= 180) || raw == 187 ||
               raw == 194 || raw == 197 || raw == 198 || raw == 207 || raw == 208 ||
               (raw >= 210 && raw <= 212) || raw == 226 || raw == 238 {
                mod_fail(m,"unsupported SIMD128 opcode"); return false;
            }
            var sub = raw as u32;
            if sub == 256 { sub = 14; } // swizzle
            else if sub == 257 || sub == 258 { sub -= 9; } // trunc_sat f32
            else if sub == 259 || sub == 260 { sub -= 7; } // trunc_sat f64
            else if sub >= 265 && sub <= 268 { sub = 82; } // bitselect
            else if sub == 269 || sub == 270 { sub -= 37; } // f32 min/max
            else if sub == 271 || sub == 272 { sub -= 27; } // f64 min/max
            else if sub == 273 { sub = 130; } // q15mulr_sat
            if sub <= 10 || sub == 92 || sub == 93 {
                // v128.load / loadNxM / load_splat / load32_zero / load64_zero: i32 -> v128
                let _align = r_uleb(src, r);
                let offset = r_uleb(src, r) as! u32;
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                let _ = cs_emit(m, offset);
                cs_push_val(cs, 2);
            } else if sub == 11 {
                // v128.store: i32, v128 -> ()
                let _align = r_uleb(src, r);
                let offset = r_uleb(src, r) as! u32;
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x20b);
                let _ = cs_emit(m, offset);
            } else if sub == 12 {
                // v128.const: () -> v128
                let lo = r_u64_le(src, r);
                let hi = r_u64_le(src, r);
                let _ = cs_emit(m, 0x20c);
                cs_emit_u64(m, lo);
                cs_emit_u64(m, hi);
                cs_push_val(cs, 2);
            } else if sub == 13 {
                // i8x16.shuffle: v128, v128 -> v128 + 16 lane bytes
                let lo = r_u64_le(src, r);
                let hi = r_u64_le(src, r);
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x20d);
                cs_emit_u64(m, lo);
                cs_emit_u64(m, hi);
                cs_push_val(cs, 2);
            } else if sub >= 84 && sub <= 87 {
                // v128.load{8,16,32,64}_lane: i32, v128 -> v128
                let _align = r_uleb(src, r);
                let offset = r_uleb(src, r) as! u32;
                let lane = r_u8(src, r) as u32;
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                let _ = cs_emit(m, offset);
                let _ = cs_emit(m, lane);
                cs_push_val(cs, 2);
            } else if sub >= 88 && sub <= 91 {
                // v128.store{8,16,32,64}_lane: i32, v128 -> ()
                let _align = r_uleb(src, r);
                let offset = r_uleb(src, r) as! u32;
                let lane = r_u8(src, r) as u32;
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                let _ = cs_emit(m, offset);
                let _ = cs_emit(m, lane);
            } else if sub >= 15 && sub <= 20 {
                // splat: scalar -> v128
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 2);
            } else if sub == 21 || sub == 22 || sub == 24 || sub == 25 || sub == 27 || sub == 29 || sub == 31 || sub == 33 {
                // extract_lane: v128 -> scalar
                let lane = r_u8(src, r) as u32;
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                let _ = cs_emit(m, lane);
                cs_push_val(cs, 1);
            } else if sub == 23 || sub == 26 || sub == 28 || sub == 30 || sub == 32 || sub == 34 {
                // replace_lane: v128, scalar -> v128
                let lane = r_u8(src, r) as u32;
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                let _ = cs_emit(m, lane);
                cs_push_val(cs, 2);
            } else if sub == 82 || (sub >= 261 && sub <= 264) || sub == 275 {
                // bitselect, relaxed multiply-add and dot-add take three vectors.
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 2);
            } else if sub == 83 || sub == 99 || sub == 100 || sub == 131 || sub == 132 || sub == 163 || sub == 164 || sub == 195 || sub == 196 {
                // v128.any_true, *.all_true, *.bitmask: v128 -> i32
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 1);
            } else if sub == 107 || sub == 108 || sub == 109 ||
                      sub == 139 || sub == 140 || sub == 141 ||
                      sub == 171 || sub == 172 || sub == 173 ||
                      sub == 203 || sub == 204 || sub == 205 {
                // shift (v128, i32) -> v128
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 2);
            } else if sub == 77 || sub == 96 || sub == 97 || sub == 98 ||
                      sub == 103 || sub == 104 || sub == 105 || sub == 106 ||
                      sub == 124 || sub == 125 || sub == 126 || sub == 127 ||
                      sub == 128 || sub == 129 || sub == 135 || sub == 136 || sub == 137 || sub == 138 ||
                      sub == 160 || sub == 161 || sub == 167 || sub == 168 || sub == 169 || sub == 170 ||
                      sub == 192 || sub == 193 || sub == 199 || sub == 200 || sub == 201 || sub == 202 ||
                      sub == 224 || sub == 225 || sub == 227 ||
                      sub == 236 || sub == 237 || sub == 239 ||
                      sub == 248 || sub == 249 || sub == 250 || sub == 251 || sub == 252 || sub == 253 || sub == 254 || sub == 255 ||
                      sub == 94 || sub == 95 || sub == 116 || sub == 117 || sub == 122 || sub == 148 {
                // Unary v128 -> v128
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 2);
            } else {
                // Binary v128, v128 -> v128
                let _ = cs_pop_val(cs);
                let _ = cs_pop_val(cs);
                let _ = cs_emit(m, 0x200 + sub);
                cs_push_val(cs, 2);
            }
        } else {
            mod_fail(m, "unsupported Wasm opcode");
            return false;
        }
    }
    // The final end must close the function at the declared boundary.
    if r.bad || cs.ctrls.len != 0 || r.pos != r.end {
        mod_fail(m, "invalid function body length");
        return false;
    }
    m.funcs[func_idx].code_end = m.code.len;
    return true;
}

fn game_exchange_import(m: const WasmModule&) -> bool {
    if m.imports.len == 0 || m.num_import_funcs != m.imports.len { return false; }
    // Linkers may emit several imports of the same exchange function.
    if m.abi_kind == ABI_SQUID && m.imports.len != 1 { return false; }
    for entry in m.imports { if !exchange_signature(m,entry) { return false; } }
    return true;
}

fn exchange_signature(m: const WasmModule&, entry: const WasmImport&) -> bool {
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

// The plain ABI gives pen:* precedence over equivalent Squid arena
// names. A plain mod must explicitly export pen:allocate.
fn arena_allocator(m: const WasmModule&) -> i64 {
    if m.abi_kind != ABI_SQUID {
        let f = mod_find_export(m,"pen:allocate",0);
        if f >= 0 || m.abi_kind == ABI_MOD { return f; }
    }
    return mod_find_export(m,"squid:allocate",0);
}

fn arena_reset(m: const WasmModule&) -> i64 {
    if m.abi_kind != ABI_SQUID {
        let f = mod_find_export(m,"pen:reset",0);
        if f >= 0 { return f; }
    }
    return mod_find_export(m,"squid:reset",0);
}

// Lifecycle exports take zero or one i32 and return zero or one i32.
fn hook_signature(m: const WasmModule&, idx: i64, param: bool, result: bool) -> bool {
    if idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import { return false; }
    let ty = m.types[m.funcs[idx].type_idx];
    if param {
        if ty.param_len != 1 || m.type_pool[ty.param_start] != VT_I32 { return false; }
    } else if ty.param_len != 0 { return false; }
    if result { return ty.res_len == 1 && m.type_pool[ty.res_start] == VT_I32; }
    return ty.res_len == 0;
}

fn worker_signature(m: const WasmModule&, span: StrSpan, param: u8, result: u8) -> bool {
    let name = mod_str(m,span);
    for f in m.signatures {
        if mod_str(m,f.name) != name { continue; }
        if f.parameter != param || f.result != result { return false; }
        let idx = mod_find_export(m,name,0);
        if idx < 0 || idx >= m.funcs.len || m.funcs[idx].is_import { return false; }
        let ty = m.types[m.funcs[idx].type_idx];
        // A Squid Unit crosses the Wasm boundary as an i32 placeholder.
        let arg = if param == VTYPE_F32 { VT_F32 } else { VT_I32 };
        let res = if result == VTYPE_F32 { VT_F32 } else { VT_I32 };
        return ty.param_len == 1 && m.type_pool[ty.param_start] == arg &&
               ty.res_len == 1 && m.type_pool[ty.res_start] == res;
    }
    return false;
}

fn check_lifecycle(m: WasmModule&) -> bool {
    let finish = mod_find_export(m, "squid:finish_invocation", 0);
    if m.has_invocation_finish != (finish >= 0) ||
       (m.has_invocation_finish && (m.abi_version != 8 || !hook_signature(m, finish, false, true))) {
        mod_fail(m, "invalid_abi: squid:finish_invocation must match squid:invocation on ABI 8");
        return false;
    }
    for k in m.kernels {
        if !worker_signature(m,k.name_span,k.in_schema.wire_tag,k.out_schema.wire_tag) ||
           (k.has_ctx && (!worker_signature(m,k.ctx_export_span,k.ctx_schema.wire_tag,VTYPE_UNIT) ||
                          !worker_signature(m,k.clear_export_span,VTYPE_UNIT,VTYPE_UNIT))) {
            mod_fail(m,"invalid_abi: kernel signature mismatch");
            return false;
        }
    }
    for p in m.processes {
        if !worker_signature(m,p.init_export_span,p.config.wire_tag,VTYPE_UNIT) ||
           !worker_signature(m,p.step_export_span,p.command.wire_tag,p.reply.wire_tag) {
            mod_fail(m,"invalid_abi: process signature mismatch");
            return false;
        }
    }
    if m.abi_kind != ABI_SQUID { return true; }
    if m.abi_version == 3 &&
       (!hook_signature(m, mod_find_export(m, "squid:ownership_enter", 0), false, false) ||
        !hook_signature(m, mod_find_export(m, "squid:ownership_leave", 0), true, false)) {
        mod_fail(m, "invalid_abi: missing or invalid ownership hooks");
        return false;
    }
    for span in m.custom_names {
        let name = mod_str(m, span);
        if str_eq(name, "squid:tasks") {
            mod_fail(m, "unsupported_abi: retired squid:tasks");
            return false;
        }
        if m.abi_version == 8 && (str_eq(name, "squid:ownership") || str_eq(name, "squid:cycles") ||
            str_eq(name, "squid:memory-profile") || str_eq(name, "squid:cleanup_data")) {
            mod_fail(m, "invalid_abi: counted runtime section on ABI 8");
            return false;
        }
        if m.abi_version != 8 && (str_eq(name, "squid:kernels") || str_eq(name, "squid:processes")) {
            mod_fail(m, "invalid_abi: kernels and processes require ABI 8");
            return false;
        }
    }
    return true;
}

fn decode_wasm_module(src: const u8[:], m: WasmModule&) -> bool {
    return decode_with_code(src,m,[],[]);
}

// A compiler reply must pass the body decoder before publication. External
// engines can skip the bodies because they validate their own executable.
// Only Compile produces a module that the interpreter can instantiate.
enum WasmCode { Compile, Check, Skip }

// Only reuse function bodies from this exact module. Reparse metadata and
// segment descriptions on every call so none of the VM's state is shared.
fn decode_with_code(src: const u8[:], m: WasmModule&, funcs: const WasmFunc[:], code: const u32[:],
                    mode: WasmCode = WasmCode.Compile) -> bool {
    clear_module(m);
    let skip_bodies = mode == WasmCode.Skip;
    m.metadata_only = mode != WasmCode.Compile;
    if src.len < 8 || src[0] != 0x00 || src[1] != 0x61 || src[2] != 0x73 || src[3] != 0x6d {
        mod_fail(m, "not a Wasm module (bad magic)");
        return false;
    }
    if src[4] != 1 || src[5] != 0 || src[6] != 0 || src[7] != 0 {
        mod_fail(m, "unsupported Wasm binary version");
        return false;
    }

    var names: Rdr[>..] = [];
    var cs = CompilerScratch { checking: mode == WasmCode.Check };
    var pos: i64 = 8;
    var func_code_idx: i64 = 0;

    while pos < src.len {
        var sr = Rdr { pos: pos, end: src.len, bad: false };
        let sid = r_u8(src, sr);
        let ssz = r_uleb(src, sr) as! i64;
        if sr.bad || ssz < 0 || sr.pos + ssz > src.len {
            mod_fail(m, "truncated Wasm section");
            return false;
        }
        let s_start = sr.pos;
        let s_end = s_start + ssz;
        pos = s_end;

        var r = Rdr { pos: s_start, end: s_end, bad: false };
        if sid == 0 {
            parse_custom_section(src, s_start, s_end, m, names);
            if m.err.len > 0 { return false; }
        } else if sid == 1 {
            // Type section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let form = r_u8(src, r);
                if r.bad || form != 0x60 { mod_fail(m, "unsupported type form"); return false; }
                let p_cnt = r_uleb(src, r) as! i64;
                let p_start = m.type_pool.len;
                var p_slots: i64 = 0;
                for _ in p_cnt {
                    let vt = r_u8(src, r);
                    m.type_pool.push(vt);
                    p_slots += vt_width(vt);
                }
                let r_cnt = r_uleb(src, r) as! i64;
                let r_start = m.type_pool.len;
                var r_slots: i64 = 0;
                for _ in r_cnt {
                    let vt = r_u8(src, r);
                    m.type_pool.push(vt);
                    r_slots += vt_width(vt);
                }
                if r.bad { mod_fail(m, "truncated type section"); return false; }
                m.types.push(WasmType {
                    param_start: p_start, param_len: p_cnt, param_slots: p_slots,
                    res_start: r_start, res_len: r_cnt, res_slots: r_slots,
                });
            }
        } else if sid == 2 {
            // Import section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let msp = r_str(src, r, m);
                let nsp = r_str(src, r, m);
                let kind = r_u8(src, r);
                var tidx: i64 = 0;
                if kind == 0 {
                    tidx = r_uleb(src, r) as! i64;
                    let imp_idx = m.imports.len;
                    m.imports.push(WasmImport { mod_span: msp, name_span: nsp, kind: kind, type_idx: tidx });
                    let ty = m.types[tidx];
                    m.funcs.push(WasmFunc {
                        type_idx: tidx, is_import: true, import_idx: imp_idx,
                        code_start: 0, code_end: 0,
                        param_slots: ty.param_slots, local_slots: ty.param_slots, res_slots: ty.res_slots,
                        name_span: nsp,
                    });
                    m.num_import_funcs += 1;
                } else if kind == 1 {
                    let et = r_u8(src, r);
                    let fl = r_u8(src, r);
                    let mn = r_uleb(src, r) as! i64;
                    var mx: i64 = 1048576;
                    if (fl & 1) != 0 { mx = r_uleb(src, r) as! i64; }
                    m.tables.push(WasmTableDef { elem_type: et, min: mn, max: mx, has_max: (fl & 1) != 0 });
                    m.imports.push(WasmImport { mod_span: msp, name_span: nsp, kind: kind, type_idx: 0 });
                } else if kind == 2 {
                    let fl = r_u8(src, r);
                    let mn = r_uleb(src, r) as! i64;
                    var mx: i64 = 65536;
                    if (fl & 1) != 0 { mx = r_uleb(src, r) as! i64; }
                    m.has_mem = true;
                    m.mem_min = mn;
                    m.mem_max = mx;
                    m.mem_has_max = (fl & 1) != 0;
                    m.imports.push(WasmImport { mod_span: msp, name_span: nsp, kind: kind, type_idx: 0 });
                } else if kind == 3 {
                    let vt = r_u8(src, r);
                    let mut_b = r_u8(src, r) != 0;
                    m.globals.push(WasmGlobalDef { val_type: vt, mutable: mut_b, init_lo: 0, init_hi: 0 });
                    m.imports.push(WasmImport { mod_span: msp, name_span: nsp, kind: kind, type_idx: 0 });
                } else {
                    mod_fail(m, "unsupported import kind");
                    return false;
                }
                if r.bad { mod_fail(m, "truncated import section"); return false; }
            }
            func_code_idx = m.num_import_funcs;
        } else if sid == 3 {
            // Function section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let tidx = r_uleb(src, r) as! i64;
                if r.bad || tidx < 0 || tidx >= m.types.len { mod_fail(m, "bad func typeidx"); return false; }
                let ty = m.types[tidx];
                m.funcs.push(WasmFunc {
                    type_idx: tidx, is_import: false, import_idx: -1,
                    code_start: 0, code_end: 0,
                    param_slots: ty.param_slots, local_slots: ty.param_slots, res_slots: ty.res_slots,
                    name_span: StrSpan { start: 0, len: 0 },
                });
            }
        } else if sid == 4 {
            // Table section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let et = r_u8(src, r);
                let fl = r_u8(src, r);
                let mn = r_uleb(src, r) as! i64;
                var mx: i64 = 1048576;
                if (fl & 1) != 0 { mx = r_uleb(src, r) as! i64; }
                if r.bad { mod_fail(m, "bad table section"); return false; }
                m.tables.push(WasmTableDef { elem_type: et, min: mn, max: mx, has_max: (fl & 1) != 0 });
            }
        } else if sid == 5 {
            // Memory section
            let cnt = r_uleb(src, r) as! i64;
            if cnt > 0 {
                let fl = r_u8(src, r);
                let mn = r_uleb(src, r) as! i64;
                var mx: i64 = 65536;
                if (fl & 1) != 0 { mx = r_uleb(src, r) as! i64; }
                if r.bad { mod_fail(m, "bad memory section"); return false; }
                m.has_mem = true;
                m.mem_min = mn;
                m.mem_max = mx;
                m.mem_has_max = (fl & 1) != 0;
            }
        } else if sid == 6 {
            // Global section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let vt = r_u8(src, r);
                let mut_b = r_u8(src, r) != 0;
                let lo, hi = eval_const_expr(src, r, m);
                if r.bad { mod_fail(m, "bad global section"); return false; }
                m.globals.push(WasmGlobalDef { val_type: vt, mutable: mut_b, init_lo: lo, init_hi: hi });
            }
        } else if sid == 7 {
            // Export section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let nsp = r_str(src, r, m);
                let kind = r_u8(src, r);
                let idx = r_uleb(src, r) as! i64;
                if r.bad { mod_fail(m, "bad export section"); return false; }
                m.exports.push(WasmExport { name_span: nsp, kind: kind, index: idx });
            }
        } else if sid == 8 {
            // Start section
            m.has_start = true;
            m.start_func = r_uleb(src, r) as! i64;
        } else if sid == 9 {
            // Element section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let flags = r_uleb(src, r) as! i64;
                var active = false;
                var tbl_idx: i64 = 0;
                var off: i64 = 0;
                let vstart = m.elem_vals.len;
                if flags == 0 {
                    active = true;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let fidx = r_uleb(src, r);
                        m.elem_vals.push(fidx + 1);
                    }
                } else if flags == 1 || flags == 3 {
                    let _ek = r_u8(src, r);
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let fidx = r_uleb(src, r);
                        m.elem_vals.push(fidx + 1);
                    }
                } else if flags == 2 {
                    active = true;
                    tbl_idx = r_uleb(src, r) as! i64;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                    let _ek = r_u8(src, r);
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let fidx = r_uleb(src, r);
                        m.elem_vals.push(fidx + 1);
                    }
                } else if flags == 4 {
                    active = true;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let vlo, _ = eval_const_expr(src, r, m);
                        m.elem_vals.push(vlo);
                    }
                } else if flags == 5 || flags == 7 {
                    let _rt = r_u8(src, r);
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let vlo, _ = eval_const_expr(src, r, m);
                        m.elem_vals.push(vlo);
                    }
                } else if flags == 6 {
                    active = true;
                    tbl_idx = r_uleb(src, r) as! i64;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                    let _rt = r_u8(src, r);
                    let n = r_uleb(src, r) as! i64;
                    for _ in n {
                        let vlo, _ = eval_const_expr(src, r, m);
                        m.elem_vals.push(vlo);
                    }
                } else {
                    mod_fail(m, "unsupported element segment flags");
                    return false;
                }
                if r.bad { mod_fail(m, "bad element section"); return false; }
                m.elem_segs.push(WasmElemSeg {
                    active: active, table_idx: tbl_idx, offset: off,
                    vals_start: vstart, vals_len: m.elem_vals.len - vstart,
                });
            }
        } else if sid == 10 {
            // Code section
            let cnt = r_uleb(src, r) as! i64;
            if code.len > 0 && !m.metadata_only {
                if r.bad || func_code_idx != 0 || cnt != funcs.len || cnt != m.funcs.len { return false; }
                m.funcs.clear();
                m.funcs.append(funcs);
                m.code.append(code);
                func_code_idx = cnt;
                continue;
            }
            for _ in cnt {
                let bsz = r_uleb(src, r) as! i64;
                if r.bad || bsz < 0 || r.pos + bsz > r.end {
                    mod_fail(m, "truncated code body");
                    return false;
                }
                let b_start = r.pos;
                let b_end = b_start + bsz;
                r.pos = b_end;
                if func_code_idx >= m.funcs.len {
                    mod_fail(m, "code count exceeds function count");
                    return false;
                }
                if !skip_bodies && !compile_func_body(src, b_start, b_end, func_code_idx, m, cs) {
                    return false;
                }
                func_code_idx += 1;
            }
            if r.bad || r.pos != r.end {
                mod_fail(m, "invalid code section length");
                return false;
            }
        } else if sid == 11 && !skip_bodies {
            // Data section
            let cnt = r_uleb(src, r) as! i64;
            for _ in cnt {
                let flags = r_uleb(src, r) as! i64;
                var active = false;
                var mem_idx: i64 = 0;
                var off: i64 = 0;
                if flags == 0 {
                    active = true;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                } else if flags == 1 {
                    active = false;
                } else if flags == 2 {
                    active = true;
                    mem_idx = r_uleb(src, r) as! i64;
                    let lo, _ = eval_const_expr(src, r, m);
                    off = (lo as! u32) as i64;
                } else {
                    mod_fail(m, "unsupported data segment flags");
                    return false;
                }
                let dlen = r_uleb(src, r) as! i64;
                if r.bad || dlen < 0 || r.pos + dlen > r.end {
                    mod_fail(m, "truncated data segment");
                    return false;
                }
                if cs.checking { r.pos += dlen; continue; }
                let dstart = m.data_bytes.len;
                m.data_bytes.append(src[r.pos..r.pos + dlen]);
                r.pos += dlen;
                m.data_segs.push(WasmDataSeg {
                    active: active, mem_idx: mem_idx, offset: off,
                    data_start: dstart, data_len: dlen,
                });
            }
        } else if sid == 12 {
            // DataCount section (already validated implicitly by data section)
        }
    }

    if func_code_idx != m.funcs.len {
        mod_fail(m, "missing function body");
        return false;
    }

    for section in names { read_function_names(src,section,m); }

    // Auto-detect pen:guest/1 or mod when no squid:abi custom section was present.
    if m.abi_kind == ABI_NONE {
        let has_pen_main = mod_find_export(m, "pen:main", 0) >= 0;
        let has_pen_alloc = mod_find_export(m, "pen:allocate", 0) >= 0 || mod_find_export(m, "squid:allocate", 0) >= 0;
        let has_mem_exp = mod_find_export(m, "memory", 2) >= 0 || mod_find_export(m, "squid:memory", 2) >= 0;
        let has_frame_exp = mod_find_export(m, "frame", 0) >= 0;
        var has_exchange_imp = false;
        for imp in m.imports {
            if imp.kind == 0 && str_eq(mod_str(m, imp.mod_span), "pen:guest/1") && str_eq(mod_str(m, imp.name_span), "exchange") {
                has_exchange_imp = true;
            }
        }
        if has_pen_main && has_pen_alloc && has_mem_exp && has_exchange_imp {
            m.abi_kind = ABI_PEN_GUEST_1;
            m.abi_version = 1;
        } else if has_frame_exp && mod_find_export(m,"pen:allocate",0) >= 0 && has_mem_exp && m.imports.len == 0 {
            m.abi_kind = ABI_MOD;
            m.abi_version = 1;
        }
    }

    if !check_lifecycle(m) { return false; }
    m.ok = true;
    return true;
}
