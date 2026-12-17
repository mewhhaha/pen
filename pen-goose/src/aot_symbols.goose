// wtime library ABI 1 reports a trap code but no call stack. For games
// with embedded maps or inlining disabled, record offsets in the worker's
// private compilation input. No debug data uses the guest's linear memory.
// Appending definitions preserves all original indices.
import std;
import os;
import wasm_dec;
import trace_module;
import aot_wire;
import source_map;

fn debug_global(out: u8[>..]&, op: u8, slot: i64) {
    out.push(op);
    format_uleb(out,slot);
}

fn debug_depth(out: u8[>..]&, depth: i64, increment: bool) {
    debug_global(out,0x23,depth);
    out.append([0x42,1]); // i64.const 1
    out.push(if increment { 0x7c } else { 0x7d });
    debug_global(out,0x24,depth);
}

// Signed LEB encoding of a nonnegative i32 or i64 constant.
fn debug_constant(out: u8[>..]&, op: u8, value: i64) {
    out.push(op);
    format_uleb(out,value);
    if (out[out.len-1]&64) != 0 { out[out.len-1] |= 128; out.push(0); }
}

// A single private (i64) -> i64 function swaps a site into the ring
// at the active depth. A caller saves the displaced value in its own local,
// so deep recursion cannot destroy the stack for a later, shallower trap.
fn debug_swap(out: u8[>..]&, base: i64) {
    out.push(0); // no locals
    for _ in AOT_FRAME_COUNT { out.append([2,0x40]); }
    debug_global(out,0x23,base);
    out.push(0xa7); // i32.wrap_i64
    debug_constant(out,0x41,AOT_FRAME_COUNT);
    out.append([0x70,0x0e]); // i32.rem_u, br_table
    format_uleb(out,AOT_FRAME_COUNT);
    for i in AOT_FRAME_COUNT { format_uleb(out,i); }
    out.push(0);
    for i in AOT_FRAME_COUNT {
        out.push(0x0b); // end block
        debug_global(out,0x23,base+2+i);
        out.append([0x20,0]); // local.get 0
        debug_global(out,0x24,base+2+i);
        out.push(0x0f);
    }
    out.push(0x0b);
}

// A short subtree of direct calls can keep one caller per level. Each
// child uses a strictly lower level. Indirect calls, imports, recursion
// and longer paths still use the ring. Include tail edges when bounding
// depth, even though a tail call does not leave a caller behind.
struct DebugCall {
    caller: i64,
    callee: i64,
}

fn debug_levels(src: const u8[:], m: const WasmModule&, levels: i64[>..]&) {
    levels.resize(m.num_import_funcs,AOT_DIRECT_LEVELS);
    levels.resize(m.funcs.len,0);
    var calls: DebugCall[>..] = [];
    var caller = m.num_import_funcs;
    for site in m.sites {
        let op = src[site.offset as i64];
        if op < 0x10 || op > 0x13 { continue; }
        let word = site.word as i64;
        while word >= m.funcs[caller].code_end { caller += 1; }
        if op == 0x11 || op == 0x13 { levels[caller] = AOT_DIRECT_LEVELS; }
        else { calls.push(DebugCall {caller,m.code[word+1] as i64}); }
    }
    // After k passes every path of k or more edges is marked at least k.
    for _ in AOT_DIRECT_LEVELS {
        for call in calls {
            if levels[call.caller] < AOT_DIRECT_LEVELS && levels[call.caller] <= levels[call.callee] {
                levels[call.caller] = min(AOT_DIRECT_LEVELS,levels[call.callee]+1);
            }
        }
    }
}

fn debug_level(m: const WasmModule&, levels: const i64[:], cursor: i64, op: u8) -> i64 {
    if op != 0x10 { return AOT_DIRECT_LEVELS; }
    return levels[m.code[(m.sites[cursor].word as i64)+1] as i64];
}

fn debug_body(src: const u8[:], start: i64, end: i64, m: const WasmModule&,
              levels: const i64[:], index: i64, next: i64&, body: u8[>..]&) -> bool {
    var pos = start;
    let base = m.globals.len;
    var saved = m.types[m.funcs[index].type_idx].param_len;
    // Only functions using the ring need a scratch local.
    // Wasm indices count v128 values once, unlike the interpreter slots.
    var scan = next;
    while scan < m.sites.len && m.sites[scan].offset as i64 < end {
        let op = src[m.sites[scan].offset as i64];
        if (op == 0x10 || op == 0x11) && debug_level(m,levels,scan,op) >= AOT_DIRECT_LEVELS {
            var decl = Rdr {pos:start,end:end,bad:false};
            let count = r_uleb(src,decl) as! i64;
            let first = decl.pos;
            for _ in count {
                saved += r_uleb(src,decl) as! i64;
                let _ = r_u8(src,decl);
            }
            if decl.bad || saved >= 0xffffffff { return false; }
            format_uleb(body,count+1);
            body.append(src[first..decl.pos]);
            body.append([1,0x7e]); // one i64
            pos = decl.pos;
            break;
        }
        scan += 1;
    }
    while next < m.sites.len {
        let offset = m.sites[next].offset as i64;
        if offset >= end { break; }
        if offset < pos { return false; }
        next += 1;
        body.append(src[pos..offset]);
        debug_constant(body,0x42,(index<<32)|offset);
        debug_global(body,0x24,base+1);
        pos = offset;
        let op = src[pos];
        // A tail call replaces its caller. Only ordinary calls add frames.
        if op == 0x10 || op == 0x11 {
            var r = Rdr {pos:pos+1,end:end,bad:false};
            let _ = r_uleb(src,r);
            if op == 0x11 { let _ = r_uleb(src,r); }
            if r.bad { return false; }
            let level = debug_level(m,levels,next-1,op);
            if level < AOT_DIRECT_LEVELS {
                let slot = base+2+AOT_FRAME_COUNT+level;
                debug_global(body,0x23,base+1);
                debug_global(body,0x24,slot);
                body.append(src[pos..r.pos]);
                body.append([0x42,0]);
                debug_global(body,0x24,slot);
                pos = r.pos;
                continue;
            }
            debug_depth(body,base,true);
            debug_global(body,0x23,base+1);
            body.push(0x10);
            format_uleb(body,m.funcs.len);
            body.push(0x21); // local.set saved
            format_uleb(body,saved);
            body.append(src[pos..r.pos]);
            // Only entries more than one ring deep displace active callers.
            debug_global(body,0x23,base);
            debug_constant(body,0x42,AOT_FRAME_COUNT);
            body.append([0x56,4,0x40,0x20]); // if depth > capacity, local.get
            format_uleb(body,saved);
            body.push(0x10);
            format_uleb(body,m.funcs.len);
            body.append([0x1a,0x0b]); // drop, end
            debug_depth(body,base,false);
            pos = r.pos;
        }
    }
    body.append(src[pos..end]);
    return true;
}

fn debug_code(src: const u8[:], r: Rdr&, count: i64, m: const WasmModule&, out: u8[>..]&) -> bool {
    if count != m.funcs.len-m.num_import_funcs { return false; }
    var levels: i64[>..] = [];
    debug_levels(src,m,levels);
    var next: i64 = 0;
    var body: u8[>..] = [];
    for i in count {
        let size = r_uleb(src,r);
        if r.bad || size > (r.end-r.pos) as u64 { return false; }
        let end = r.pos+(size as! i64);
        body.clear();
        if !debug_body(src,r.pos,end,m,levels,i+m.num_import_funcs,next,body) { return false; }
        format_uleb(out,body.len);
        out.append(body);
        r.pos = end;
    }
    if r.pos != r.end || next != m.sites.len { return false; }
    body.clear();
    debug_swap(body,m.globals.len);
    format_uleb(out,body.len);
    out.append(body);
    return true;
}

fn debug_section(out: u8[>..]&, id: u8, section: const u8[:]) {
    out.push(id);
    format_uleb(out,section.len);
    out.append(section);
}

fn debug_globals(section: u8[>..]&) {
    for _ in AOT_DEBUG_GLOBALS { section.append([0x7e,1,0x42,0,0x0b]); }
}

// An application can already have an export with one of these names.
// Leave every such module untouched and ignore its own values on failure.
fn debug_eligible(meta: const WasmModule&) -> bool {
    for e in meta.exports { if starts_with(mod_str(meta,e.name_span),AOT_DEBUG_PREFIX) { return false; } }
    return true;
}

fn debug_module(src: const u8[:], meta: const WasmModule&, out: u8[>..]&) -> bool {
    if !debug_eligible(meta) { return false; }
    var raw: u8[>..] = [];
    var map = SourceMap {};
    // Match the native host's request for full frames during debugging.
    // Avoid instrumenting ordinary unmapped release modules by default.
    if meta.source_url.len == 0 || !source_map_bytes(mod_str(meta,meta.source_url),raw) ||
       !read_source_map(raw,map) {
        var option: u8[>..] = [];
        if !env("SQUID_INLINING",option) || option[..] != "0" { return false; }
    }

    // Reuse the interpreter's decoder for instruction boundaries. No game
    // is instantiated or called a second time to obtain a backtrace.
    if !meta.metadata_only { return debug_encode(src,meta,out); }
    var m = WasmModule {};
    if !decode_wasm_module(src,m) { return false; }
    return debug_encode(src,m,out);
}

fn debug_encode(src: const u8[:], m: const WasmModule&, out: u8[>..]&) -> bool {
    if m.sites.len == 0 || m.funcs.len >= 0x80000000 { return false; }
    var r = Rdr { pos:8,end:src.len,bad:false };
    out.append(src[..8]);
    var globals = false;
    var seen: i64 = 0;
    while r.pos < r.end {
        let start = r.pos;
        let id = r_u8(src,r);
        let size = r_uleb(src,r);
        if r.bad || size > (r.end-r.pos) as u64 { return false; }
        let end = r.pos+(size as! i64);
        var section: u8[>..] = [];
        var part = Rdr {pos:r.pos,end:end,bad:false};
        r.pos = end;
        // A test worker reads names and the original source map from
        // this private file. The captured offsets always address the
        // plugin's original module, never the inserted instructions.
        if id != 1 && id != 3 && id != 6 && id != 7 && id != 10 {
            out.append(src[start..end]);
            continue;
        }
        let count = r_uleb(src,part) as! i64;
        if part.bad || count < 0 || count > 0x7fffffff { return false; }
        if id == 7 && !globals {
            if m.globals.len != 0 { return false; }
            format_uleb(section,AOT_DEBUG_GLOBALS);
            debug_globals(section);
            debug_section(out,6,section);
            section.clear();
        }
        format_uleb(section,count+(if id == 6 || id == 7 { AOT_DEBUG_GLOBALS } else { 1 }));
        if id != 10 { section.append(src[part.pos..end]); }
        if id == 1 {
            if count != m.types.len { return false; }
            section.append([0x60,1,0x7e,1,0x7e]); // swap (i64) -> i64
            seen |= 1;
        } else if id == 3 {
            format_uleb(section,m.types.len);
            seen |= 2;
        } else if id == 6 {
            if count != m.globals.len { return false; }
            debug_globals(section);
            globals = true;
        } else if id == 7 {
            trace_export(section,AOT_DEBUG_DEPTH,m.globals.len);
            trace_export(section,AOT_DEBUG_SITE,m.globals.len+1);
            for i in AOT_FRAME_COUNT+AOT_DIRECT_LEVELS { trace_export(section,str(AOT_DEBUG_PREFIX,i),m.globals.len+2+i); }
            seen |= 4;
        } else {
            if !debug_code(src,part,count,m,section) { return false; }
            seen |= 8;
        }
        debug_section(out,id,section);
    }
    return seen == 15;
}
