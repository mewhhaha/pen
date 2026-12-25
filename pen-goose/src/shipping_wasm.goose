// Shipping affects the copy in the package only. The compiler plugin's
// original module, the development runtime and loose exports stay intact.
import std;
import os;
import base64;
import wasm_dec;
import sha256;
import launcher;
import shipping_map;
import source_map;

const SHIP_STAMP: const u8[:] = "pen:optimization";
const SHIP_MAP: const u8[:] = "sourceMappingURL";
const SHIP_URL: const u8[:] = "data:application/json;base64,";

struct ShipSection {
    start: i64, name: i64, payload: i64, end: i64,
}

// Section lengths are u32, with up to five bytes including padding.
fn ship_size(src: const u8[:], r: Rdr&) -> u64 {
    let start = r.pos;
    let size = r_uleb(src,r);
    if r.pos-start > 5 || size > 0xffffffff { r.bad = true; }
    return size;
}

fn ship_sections(src: const u8[:], sections: ShipSection[>..]&) -> bool {
    if src.len < 8 || src[..8] != "\x00asm\x01\x00\x00\x00" { return false; }
    var marker = false;
    var mapped = false;
    var r = Rdr {8,src.len,false};
    while r.pos < r.end {
        let start = r.pos;
        let id = r_u8(src,r);
        let len = ship_size(src,r);
        if r.bad || len > (r.end-r.pos) as u64 { return false; }
        let end = r.pos+(len as i64);
        if id == 0 {
            var name = Rdr {r.pos,end,false};
            let count = ship_size(src,name);
            if name.bad || count > (end-name.pos) as u64 { return false; }
            let payload = name.pos+(count as i64);
            let key = src[name.pos..payload];
            if key == SHIP_STAMP {
                if marker { return false; }
                marker = true;
            }
            if key == SHIP_MAP {
                if mapped { return false; }
                mapped = true;
            }
            sections.push(ShipSection {start,name.pos,payload,end});
        } else if id == 10 && (marker || mapped) {
            // Moving these sections must never move a mapped instruction.
            write_stderr("build: optimization metadata precedes code\n");
            return false;
        }
        r.pos = end;
    }
    return true;
}

fn ship_leb(out: u8[>..]&, value: i64) {
    var n = value;
    while n >= 128 { out.push(((n&127)|128) as u8); n >>= 7; }
    out.push(n as u8);
}

fn ship_append(out: u8[>..]&, name: const u8[:], data: const u8[:]) {
    // Both custom section names fit in one LEB byte.
    out.push(0);
    ship_leb(out,1+name.len+data.len);
    ship_leb(out,name.len);
    out.append(name);
    out.append(data);
}

fn ship_marker(settings: const u8[:], module_bytes: const u8[:]) -> u8[>..] {
    var marker = str(settings,"\n");
    let digest = sha256_bytes(module_bytes);
    append_sha256_hex(marker,digest);
    return marker;
}

// Copy framing exactly, even when a compiler padded a section's length.
fn ship_strip(src: const u8[:], sections: const ShipSection[:], remove_map: bool,
              out: u8[>..]&) {
    var start: i64 = 0;
    for s in sections {
        let name = src[s.name..s.payload];
        if name != SHIP_STAMP && (!remove_map || name != SHIP_MAP) { continue; }
        out.append(src[start..s.start]);
        start = s.end;
    }
    out.append(src[start..]);
}

fn ship_metadata(before: const u8[:], original: const ShipSection[:], after: const u8[:],
                 optimized: const ShipSection[:]) -> bool {
    for s in original {
        let name = before[s.name..s.payload];
        if !starts_with(name,"squid:") { continue; }
        var matched = false;
        for t in optimized {
            if after[t.name..t.payload] == name && before[s.payload..s.end] == after[t.payload..t.end] {
                matched = true;
                break;
            }
        }
        if !matched { write_stderr(str("build: wasm-opt changed ",name,"\n")); return false; }
    }
    return true;
}

// Binaryen may renumber functions and types. Compare the public contract
// by export name, kind and parameter/result types, never by index.
fn ship_exports(a: const WasmModule&, b: const WasmModule&) -> bool {
    if a.abi_kind != b.abi_kind || a.abi_version != b.abi_version || a.exports.len != b.exports.len { return false; }
    for ex in a.exports {
        let i = ex.index;
        let j = mod_find_export(b,mod_str(a,ex.name_span),ex.kind);
        if j < 0 { return false; }
        if ex.kind != 0 { continue; }
        if i < 0 || i >= a.funcs.len || j >= b.funcs.len { return false; }
        let x = a.types[a.funcs[i].type_idx];
        let y = b.types[b.funcs[j].type_idx];
        if a.type_pool[x.param_start..x.param_start+x.param_len] != b.type_pool[y.param_start..y.param_start+y.param_len] ||
           a.type_pool[x.res_start..x.res_start+x.res_len] != b.type_pool[y.res_start..y.res_start+y.res_len] { return false; }
    }
    return true;
}

fn ship_map_in(data: const u8[:], file: const u8[:]) -> bool {
    var r = Rdr {0,data.len,false};
    let size = ship_size(data,r);
    if r.bad || size != (data.len-r.pos) as u64 { return false; }
    if !starts_with(data[r.pos..],"data:") {
        write_stderr("build: use --no-optimize for an external source map\n"); return false;
    }
    var map: u8[>..] = [];
    var shifted: u8[>..] = [];
    var locations = SourceMap {};
    if !source_map_bytes(data[r.pos..],map) || !read_source_map(map,locations) {
        write_stderr("build: invalid embedded source map\n");
        return false;
    }
    return shift_map(map,1,shifted) && write_file(file,shifted);
}

fn ship_map_out(file: const u8[:], module_bytes: u8[>..]&) -> bool {
    var map: u8[>..] = [];
    var shifted: u8[>..] = [];
    if !read_file(file,map) || !shift_map(map,-1,shifted) { return false; }
    var url: u8[>..] = [];
    url.append(SHIP_URL);
    base64::encode(url,shifted);
    var payload: u8[>..] = [];
    ship_leb(payload,url.len);
    payload.append(url);
    ship_append(module_bytes,SHIP_MAP,payload);
    return true;
}

fn ship_optimize(source: const u8[:], selected: u8[>..]&) -> bool {
    var dir: u8[>..] = [];
    if !env("PEN_SHIP_WORK",dir) || dir.len == 0 { return true; }
    child_request("wasm-version",1,1);
    let count = child_reply();
    if count == 0 {
        write_stderr("build: wasm-opt not installed, keeping the compiler's Wasm\n");
        return true;
    }
    var version: u8[>..] = [];
    if count < 0 || count > 4096 || !child_payload(version,count) { return false; }
    let settings = str(trim(version),"; -O3 --all-features --disable-gc --debuginfo");
    var bytes: u8[>..] = [];
    var sections: ShipSection[>..] = [];
    if !read_file(source,bytes) || !ship_sections(bytes,sections) { return false; }
    for s in sections {
        if bytes[s.name..s.payload] == SHIP_STAMP {
            var without: u8[>..] = [];
            ship_strip(bytes,sections,false,without);
            if bytes[s.payload..s.end] == ship_marker(settings,without)[..] { return true; }
        }
    }
    var original = WasmModule {};
    if !decode_wasm_module(bytes,original) { write_stderr(str("build: ",original.err,"\n")); return false; }
    var mapped = false;
    for s in sections {
        if bytes[s.name..s.payload] == SHIP_MAP {
            if !ship_map_in(bytes[s.payload..s.end],str(dir,"/input.map")) { return false; }
            mapped = true;
        }
    }
    if !write_file(str(dir,"/input.wasm"),bytes) { return false; }
    child_request("wasm-opt",if mapped { 2 } else { 1 },1);
    if child_reply() != 0 { return false; }
    var optimized: u8[>..] = [];
    var after: ShipSection[>..] = [];
    if !read_file(str(dir,"/output.wasm"),optimized) || !ship_sections(optimized,after) ||
       !ship_metadata(bytes,sections,optimized,after) { return false; }
    var has_map = false;
    for s in after {
        if optimized[s.name..s.payload] == SHIP_MAP { has_map = true; }
    }
    if mapped != has_map { write_stderr("build: wasm-opt changed source map presence\n"); return false; }
    var shipping: u8[>..] = [];
    ship_strip(optimized,after,mapped,shipping);
    if mapped && !ship_map_out(str(dir,"/output.map"),shipping) { return false; }
    let stamp = ship_marker(settings,shipping);
    ship_append(shipping,SHIP_STAMP,stamp);
    var module = WasmModule {};
    if !decode_wasm_module(shipping,module) {
        write_stderr(str("build: invalid optimized module: ",module.err,"\n")); return false;
    }
    if !ship_exports(original,module) {
        write_stderr("build: wasm-opt changed the guest ABI\n"); return false;
    }
    format(selected,dir,"/shipping.wasm");
    write_stderr(str(if ends_with(source,"/devtools.wasm") { "devtools.wasm" } else { "game.wasm" },": wasm-opt -O3 ",bytes.len," -> ",shipping.len," bytes (",settings,")\n"));
    return write_file(selected,shipping);
}
