// Engine-independent guest diagnostics. Frames are always innermost first.
import std;
import wasm_dec;
import source_map;

struct GuestSite {
    function: i64,
    offset: i64 = -1,
}

// Each saved PC points past the instruction. Calls and memory operations
// have operands in the bytecode, so look up the preceding opcode word.
fn site_offset(m: const WasmModule&, function: i64, pc: i64) -> i64 {
    if function < 0 || function >= m.funcs.len { return -1; }
    var lo: i64 = 0;
    var hi = m.sites.len;
    while lo < hi {
        let middle = (lo+hi)/2;
        if m.sites[middle].word as i64 < pc { lo = middle+1; }
        else { hi = middle; }
    }
    if lo == 0 || m.sites[lo-1].word as i64 < m.funcs[function].code_start { return -1; }
    return m.sites[lo-1].offset as i64;
}

fn guest_label(out: u8[>..]&, m: const WasmModule&, index: i64) {
    if index >= 0 && index < m.funcs.len {
        let name = m.funcs[index].name_span;
        if name.len != 0 { out.append(mod_str(m,name)); return; }
        for item in m.exports {
            if item.kind == 0 && item.index == index {
                out.append(mod_str(m,item.name_span));
                return;
            }
        }
    }
    format(out,"<wasm function ",index,">");
}

fn guest_address(out: u8[>..]&, address: i64) {
    var digits: u8[16] = [0;16];
    var value = address;
    var pos: i64 = 16;
    loop {
        pos -= 1;
        digits[pos] = "0123456789abcdef"[value&15];
        value >>= 4;
        if value == 0 { break; }
    }
    if pos > 10 { for _ in pos-10 { out.push(' '); } }
    out.append("0x");
    out.append(digits[pos..]);
    out.append(" - ");
}

fn guest_backtrace(out: u8[>..]&, m: const WasmModule&, frames: const GuestSite[:]) {
    if frames.len == 0 { return; }
    var locations = SourceMap {};
    var raw: u8[>..] = [];
    let mapped = m.source_url.len != 0 && source_map_bytes(mod_str(m,m.source_url),raw) &&
                 read_source_map(raw,locations);
    out.append("\nguest backtrace:");
    for frame,i in frames {
        out.append("\n  ");
        if i < 10 { out.append("  "); } else if i < 100 { out.push(' '); }
        format(out,i,": ");
        if frame.offset >= 0 { guest_address(out,frame.offset); }
        guest_label(out,m,frame.function);
        if mapped && frame.offset >= 0 { source_line(out,locations,frame.offset); }
    }
}
