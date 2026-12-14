// Pen's synchronous wasm32 plugin interfaces. Normalize Standard32
// names once at load time so the ABI call paths share argument handling,
// post-return, deadlines and file/process grants with wit-bindgen.
import std;
import wasm_dec;
import text_util;

fn standard_namespace(ns: const u8[:], out: u8[>..]&) -> bool {
    if starts_with(ns,"cm32p2|_ex_") {
        out.append("[export]");
        out.append(ns[11..]);
    } else if starts_with(ns,"cm32p2|") {
        out.append(ns[7..]);
    } else { return false; }
    // Standard32 uses the compatibility track, the outer component
    // still carries the actual version.
    if ends_with(ns,"@0.4") || ends_with(ns,"@0.2") { out.append(".0"); }
    return true;
}

fn standard_export(name: const u8[:], out: u8[>..]&) -> bool {
    if name == "cm32p2_memory" { out.append("memory"); return true; }
    if name == "cm32p2_realloc" { out.append("cabi_realloc"); return true; }
    if !starts_with(name,"cm32p2|pen:plugin/") { return false; }
    var split: i64 = 7;
    while split < name.len && name[split] != '|' { split += 1; }
    if split >= name.len || !ends_with(name[..split],"@0.4") { return false; }
    let method = name[split+1..];
    let post = ends_with(method,"_post");
    if post { out.append("cabi_post_"); }
    out.append(name[7..split]);
    out.append(".0#");
    if post { out.append(method[..method.len-5]); }
    else if method == "session_dtor" { out.append("[dtor]session"); }
    else { out.append(method); }
    return true;
}

fn normalize_reactor(m: WasmModule&) -> bool {
    var name: u8[>..] = [];
    for i in m.exports.len {
        name.clear();
        let exp = m.exports[i];
        if standard_export(mod_str(m,exp.name_span),name) {
            if mod_find_export(m,name,exp.kind) >= 0 { return false; }
            let sp = mod_push_str(m,name);
            m.exports[i].name_span = sp;
        }
    }
    for i in m.imports.len {
        name.clear();
        let imp = m.imports[i];
        if !standard_namespace(mod_str(m,imp.mod_span),name) { continue; }
        let sp = mod_push_str(m,name);
        m.imports[i].mod_span = sp;
        let method = mod_str(m,imp.name_span);
        name.clear();
        if method == "session_new" { name.append("[resource-new]session"); }
        if method == "session_rep" { name.append("[resource-rep]session"); }
        if method == "session_drop" { name.append("[resource-drop]session"); }
        if method == "child_drop" { name.append("[resource-drop]child"); }
        if name.len > 0 {
            let resource = mod_push_str(m,name);
            m.imports[i].name_span = resource;
        }
    }
    return true;
}

// Look only at the core export table. An adapter before the implementation
// must not select the wrong module, nor require interpreting its code.
fn reactor_exports(src: const u8[:], iface: const u8[:]) -> bool {
    var r = Rdr { pos: 8, end: src.len, bad: false };
    var name: u8[>..] = [];
    while r.pos < r.end {
        let id = r_u8(src,r);
        let size = r_uleb(src,r);
        if r.bad || size > (r.end-r.pos) as u64 { return false; }
        let end = r.pos + (size as i64);
        if id == 7 {
            r.end = end;
            let count = r_uleb(src,r);
            if r.bad || count > size { return false; }
            for _ in count as i64 {
                let n = r_uleb(src,r);
                if r.bad || n > (end-r.pos) as u64 { return false; }
                let raw = src[r.pos..r.pos+n as i64];
                r.pos += n as i64;
                let kind = r_u8(src,r);
                let _ = r_uleb(src,r);
                if r.bad { return false; }
                if kind != 0 { continue; }
                name.clear();
                if !standard_export(raw,name) { name.append(raw); }
                if name.len > iface.len && name[iface.len] == '#' && starts_with(name,iface) { return true; }
            }
            return false;
        }
        r.pos = end;
    }
    return false;
}

// Remember actual instantiations. Helper modules can appear before or after
// the application, and an unused module can export the same ABI.
struct ReactorModule {
    first: i64,
    end: i64,
    instantiated: bool = false,
}

fn reactor_instances(src: const u8[:], modules: ReactorModule[>..]&) -> bool {
    var r = Rdr { pos: 0, end: src.len, bad: false };
    let count = r_uleb(src,r);
    if r.bad || count > src.len as u64 { return false; }
    for _ in count as i64 {
        let kind = r_u8(src,r);
        if kind == 0 {
            let index = r_uleb(src,r);
            if r.bad || index >= modules.len as u64 { return false; }
            modules[index as i64].instantiated = true;
        } else if kind != 1 { return false; }
        // Both instantiation arguments and inline instance exports are
        // encoded as a vector of (name, sort, index) triples.
        let args = r_uleb(src,r);
        if r.bad || args > (r.end-r.pos) as u64 { return false; }
        for _ in args as i64 {
            let size = r_uleb(src,r);
            if r.bad || size > (r.end-r.pos) as u64 { return false; }
            r.pos += size as i64;
            let sort = r_u8(src,r);
            if kind == 0 && sort != 0x12 { return false; }
            let _ = r_uleb(src,r);
            if r.bad { return false; }
        }
    }
    return r.pos == r.end;
}
