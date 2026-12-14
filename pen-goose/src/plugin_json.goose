// Plugin arguments use the compact JSON representation of a manifest
// value. The checkout reader has already validated the entire document.
// Keep insertion order, unescape strings and preserve full-width integers.
import std;
import json;
import math_ext;

fn plugin_number(token: const u8[:], out: u8[>..]&) -> bool {
    let negative = token[0] == '-';
    var i: i64 = if negative { 1 } else { 0 };
    var mantissa: u64 = 0;
    var decimal = false;
    var exponent: i64 = 0;
    var full = false;
    while i < token.len && token[i] != 'e' && token[i] != 'E' {
        let c = token[i];
        i += 1;
        if c == '.' { decimal = true; continue; }
        let digit = (c-'0') as u64;
        if full || mantissa > (0xffffffffffffffff-digit)/10 {
            full = true;
            if !decimal { exponent += 1; }
        } else {
            mantissa = mantissa*10+digit;
            if decimal { exponent -= 1; }
        }
    }
    if i == token.len && !decimal && !full &&
       (!negative || (mantissa > 0 && mantissa <= 0x8000000000000000)) {
        out.append(token);
        return true;
    }
    if i < token.len {
        i += 1;
        let minus = token[i] == '-';
        if minus || token[i] == '+' { i += 1; }
        var scale: i64 = 0;
        while i < token.len {
            scale = min(1000000000,10*scale+((token[i]-'0') as i64));
            i += 1;
        }
        exponent += if minus { -scale } else { scale };
    }
    // Match the reference reader's u64 significand and decimal scaling
    // before writing the shortest representation of the resulting f64.
    var value = mantissa as f64;
    if value != 0.0 && exponent > 308 { return false; }
    while exponent < -308 && value != 0.0 {
        value /= 1.0e308;
        exponent += 308;
    }
    if exponent != 0 && value != 0.0 {
        let factor, ok = parse_flt(str("1e",abs(exponent)));
        if !ok { return false; }
        if exponent < 0 { value /= factor; }
        else { value *= factor; }
    }
    if !is_finite_f64(value) { return false; }
    if negative { out.push('-'); }
    let start = out.len;
    json::format_number(out,value);
    if value >= 1.0e16 {
        for j in start..out.len {
            if out[j] == 'e' {
                out.push(0);
                var k = out.len-1;
                while k > j+1 { out[k] = out[k-1]; k -= 1; }
                out[j+1] = '+';
                break;
            }
        }
    }
    return true;
}

fn plugin_json(raw: const u8[:], out: u8[>..]&) -> bool {
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    while r.pos < raw.len {
        let c = json::peek(r);
        if r.pos >= raw.len { break; }
        if c == '"' {
            scratch.clear();
            let text = json::read_string(r,scratch);
            json::format_string(out,text);
        } else if c == '-' || (c >= '0' && c <= '9') {
            let at = r.pos;
            let _ = json::read_number(r);
            if r.error.len != 0 || !plugin_number(raw[at..r.pos],out) { return false; }
        } else {
            out.push(c);
            r.pos += 1;
        }
        if r.error.len != 0 { return false; }
    }
    return true;
}
