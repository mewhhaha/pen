// File tracing counts requests at the guest's declared allocation hook.
// The worker compiles a private module. Appending globals leaves existing
// indices unchanged, including those in instructions and constant expressions.
import std;
import wasm_dec;
import aot_wire;

fn trace_export(out: u8[>..]&, name: const u8[:], index: i64) {
    format_uleb(out,name.len);
    out.append(name);
    out.push(3);
    format_uleb(out,index);
}

fn trace_allocator_body(body: const u8[:], first: i64, out: u8[>..]&) -> bool {
    var r = Rdr { pos:0, end:body.len, bad:false };
    let groups = r_uleb(body,r);
    if groups > body.len as u64 { return false; }
    for _ in groups as! i64 {
        let _ = r_uleb(body,r);
        let kind = r_u8(body,r);
        if kind == 0x63 || kind == 0x64 { let _ = r_uleb(body,r); }
    }
    if r.bad || r.pos >= r.end { return false; }
    out.append(body[..r.pos]);
    // if (size) { bytes += u64(size); allocations += 1; }
    out.append([0x20,0,0x04,0x40,0x23]);
    format_uleb(out,first);
    out.append([0x20,0,0xad,0x7c,0x24]);
    format_uleb(out,first);
    out.push(0x23);
    format_uleb(out,first+1);
    out.append([0x42,1,0x7c,0x24]);
    format_uleb(out,first+1);
    out.push(0x0b);
    out.append(body[r.pos..]);
    return true;
}

fn trace_code(src: const u8[:], function: i64, first: i64, out: u8[>..]&) -> bool {
    var r = Rdr { pos:0, end:src.len, bad:false };
    let count = r_uleb(src,r);
    if function < 0 || count <= function as u64 { return false; }
    for i in function+1 {
        let start = r.pos;
        let size = r_uleb(src,r);
        if r.bad || size > (r.end-r.pos) as u64 { return false; }
        let end = r.pos+(size as! i64);
        if i == function {
            var body: u8[>..] = [];
            if !trace_allocator_body(src[r.pos..end],first,body) { return false; }
            out.append(src[..start]);
            format_uleb(out,body.len);
            out.append(body);
            out.append(src[end..]);
            return true;
        }
        r.pos = end;
    }
    return false;
}

fn trace_module(src: const u8[:], m: const WasmModule&, out: u8[>..]&, extra: i64 = 0) -> bool {
    let first = m.globals.len+extra;
    let hook = mod_find_export(m,"squid:allocation",0);
    if src.len < 8 || hook < m.num_import_funcs || m.globals.len == 0 || !hook_signature(m,hook,true,true) { return false; }
    for e in m.exports {
        let key = mod_str(m,e.name_span);
        if key == TRACE_BYTES || key == TRACE_ALLOCATIONS { return false; }
    }
    var r = Rdr { pos:8, end:src.len, bad:false };
    out.append(src[..8]);
    var seen: i64 = 0;
    while r.pos < r.end {
        let start = r.pos;
        let id = r_u8(src,r);
        let size = r_uleb(src,r);
        if r.bad || size > (r.end-r.pos) as u64 { return false; }
        let end = r.pos+(size as! i64);
        var section: u8[>..] = [];
        if id == 6 || id == 7 {
            let count = r_uleb(src,r);
            if r.bad || r.pos > end || count > 0xfffffffd { return false; }
            format_uleb(section,(count as! i64)+2);
            section.append(src[r.pos..end]);
            if id == 6 {
                if count != first as u64 { return false; }
                for _ in 2 { section.append([0x7e,1,0x42,0,0x0b]); }
                seen |= 1;
            } else {
                trace_export(section,TRACE_BYTES,first);
                trace_export(section,TRACE_ALLOCATIONS,first+1);
                seen |= 2;
            }
        } else if id == 10 {
            if !trace_code(src[r.pos..end],hook-m.num_import_funcs,first,section) { return false; }
            seen |= 4;
        } else {
            // Rewritten instructions no longer have the original offsets.
            if id == 0 {
                let n = r_uleb(src,r);
                if r.bad || r.pos > end || n > (end-r.pos) as u64 { return false; }
                if src[r.pos..r.pos+(n as! i64)] == "sourceMappingURL" { r.pos = end; continue; }
            }
            out.append(src[start..end]);
            r.pos = end;
            continue;
        }
        out.push(id);
        format_uleb(out,section.len);
        out.append(section);
        r.pos = end;
    }
    return seen == 7;
}
