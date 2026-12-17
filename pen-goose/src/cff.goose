// Compact Font Format directory, object indexes and per-glyph dictionaries.
// Offsets are relative to the CFF table, except for private Subrs offsets.
import std;
import font_tables;
import font_variation;

struct CffIndex {
    count: i64 = 0, offsets: i64 = 0, width: i64 = 0,
    base: i64 = 0, end: i64 = 0,
}

fn cff_uint(data: const u8[:],p: i64,n: i64) -> i64 {
    if p < 0 || p+n > data.len { return -1; }
    var value: i64 = 0;
    for j in n { value = value*256+data[p+j]; }
    return value;
}

fn cff_index(data: const u8[:],p: i64,v2: bool) -> CffIndex {
    let n: i64 = if v2 { 4 } else { 2 };
    let count = cff_uint(data,p,n);
    if count < 0 { return CffIndex {}; }
    if count == 0 { return CffIndex {end:p+n}; }
    if p+n >= data.len { return CffIndex {}; }
    let width = data[p+n] as i64;
    let offsets = p+n+1;
    let base = offsets+width*(count+1)-1;
    if width == 0 || width > 4 || base >= data.len || cff_uint(data,offsets,width) != 1 { return CffIndex {}; }
    let length = cff_uint(data,offsets+count*width,width);
    if length <= 0 || base+length > data.len { return CffIndex {}; }
    return CffIndex {count:count,offsets:offsets,width:width,base:base,end:base+length};
}

fn cff_range(data: const u8[:],index: CffIndex,id: i64) -> i64,i64 {
    if id < 0 || id >= index.count { return 0,0; }
    let p = index.offsets+id*index.width;
    let a = cff_uint(data,p,index.width);
    let b = cff_uint(data,p+index.width,index.width);
    if a < 1 || b < a || index.base+b > index.end { return 0,0; }
    return index.base+a,index.base+b;
}

// The compact integer encodings are common to DICTs and Type 2 programs.
fn cff_integer(data: const u8[:],p: i64&,op: i64) -> i64 {
    if op == 28 {
        p += 2;
        return tt_i(data,p-2);
    }
    if op == 29 {
        p += 4;
        return tt_i(data,p-4)*65536+tt_u(data,p-2);
    }
    if op < 247 { return op-139; }
    p += 1;
    if p > data.len { return 0; }
    if op < 251 { return (op-247)*256+data[p-1]+108; }
    return -(op-251)*256-(data[p-1] as i64)-108;
}

// A CFF FontMatrix works in ems. Retain the decimal scale separately:
// storing 0.001 directly in 16.16 loses several units per thousand.
struct CffMatrix {
    values: i64[6] = [65536,0,0,65536,0,0],
    units: i64 = 0,
}

fn cff_round(n: i64,d: i64) -> i64 {
    let v = (abs(n)+d/2)/d;
    return if n < 0 { -v } else { v };
}

fn cff_power(n: i64) -> i64 {
    var value: i64 = 1;
    for _ in n { value *= 10; }
    return value;
}

// A real is a sequence of decimal nibbles, with an optional exponent.
fn cff_decimal(data: const u8[:],p: i64&) -> i64,i64 {
    var number: i64 = 0; var exponent: i64 = 0;
    var sign: i64 = 1; var exp_sign: i64 = 1;
    var decimal = false; var exp_part = false;
    var power: i64 = 0;
    while p < data.len {
        let byte = data[p] as i64; p += 1;
        for i in 2 {
            let digit = (byte>>(4-4*i))&15;
            if digit == 15 {
                if number == 0 { return 0,0; }
                power += exponent*exp_sign;
                var divisor: i64 = 1;
                while number/divisor > 32767 { divisor *= 10; power += 1; }
                return sign*cff_round(number*65536,divisor),power;
            }
            if digit == 14 { sign = -1; }
            else if digit == 10 { decimal = true; }
            else if digit == 11 || digit == 12 {
                exp_part = true;
                if digit == 12 { exp_sign = -1; }
            } else if digit < 10 {
                if exp_part { exponent = min(1000,exponent*10+digit); }
                else if number < 100000000 {
                    number = number*10+digit;
                    if decimal { power -= 1; }
                } else if !decimal { power += 1; }
            }
        }
    }
    return 0,0;
}

fn cff_matrix(data: const u8[:],start: i64) -> CffMatrix {
    var p = start;
    var matrix = CffMatrix {};
    var powers: i64[6] = [0;6];
    var high: i64 = -100; var low: i64 = 100;
    for i in 6 {
        if p >= data.len { return CffMatrix {}; }
        let op = data[p] as i64; p += 1;
        if op == 30 {
            let v,power = cff_decimal(data,p);
            matrix.values[i] = v;
            powers[i] = power;
        } else {
            let value = cff_integer(data,p,op);
            if abs(value) > 32767 { return CffMatrix {}; }
            matrix.values[i] = value*65536;
        }
        if matrix.values[i] != 0 { high = max(high,powers[i]); low = min(low,powers[i]); }
    }
    if high > 0 || high < -9 || high-low > 9 { return CffMatrix {}; }
    matrix.units = cff_power(-high);
    for &v,i in matrix.values {
        if v != 0 { v = cff_round(v,cff_power(high-powers[i])); }
    }
    let a = matrix.values[0] as f64; let b = matrix.values[1] as f64;
    let c = matrix.values[2] as f64; let d = matrix.values[3] as f64;
    if 32.0*abs(a*d-b*c) <= a*a+b*b+c*c+d*d { return CffMatrix {}; }
    return matrix;
}

fn cff_normalize(m: CffMatrix) -> CffMatrix {
    if m.units == 0 { return m; }
    let factor = abs(if m.values[3] != 0 { m.values[3] } else { m.values[1] });
    if factor == 0 { return CffMatrix {}; }
    var out = m;
    out.units = cff_round(m.units*65536,factor);
    for &v,i in out.values {
        v = cff_round(v*65536,factor);
        if v < -2147483647 || v > 2147483647 { return CffMatrix {}; }
        if i >= 4 { v >>= 16; }
    }
    return out;
}

fn cff_combine(top: CffMatrix,sub: CffMatrix) -> CffMatrix {
    if sub.units == 0 { return top; }
    if top.units == 0 { return cff_normalize(sub); }
    let units = min(top.units,sub.units);
    var out = CffMatrix {units:max(top.units,sub.units)};
    for &v,i in out.values {
        let col = i&1; let row = i-col;
        v = cff_round(top.values[col]*sub.values[row],units*65536)
            +cff_round(top.values[col+2]*sub.values[row+1],units*65536);
    }
    return cff_normalize(out);
}

struct CffDict {
    matrix: CffMatrix = CffMatrix {},
    charset: i64 = 0, chars: i64 = 0, private_at: i64 = 0, size: i64 = 0,
    fd: i64 = 0, select: i64 = 0, subrs: i64 = 0,
    store: i64 = 0, vs: i64 = 0,
}

fn cff_dict(data: const u8[:],start: i64,end: i64,d: CffDict&) -> bool {
    if start < 0 || end < start || end > data.len { return false; }
    var p = start; var operands = start;
    var last: i64 = 0; var prev: i64 = 0;
    while p < end {
        var op = data[p] as i64; p += 1;
        if op == 28 || op == 29 || op >= 32 {
            prev = last;
            last = cff_integer(data,p,op);
            if p > end { return false; }
            continue;
        }
        if op == 30 {
            // Real operands in hint parameters and the font matrix.
            while true {
                if p >= end { return false; }
                let b = data[p]; p += 1;
                if b&15 == 15 || b>>4 == 15 { break; }
            }
            continue;
        }
        if op == 12 {
            if p >= end { return false; }
            op = 1200+(data[p] as i64); p += 1;
        }
        if op == 15 { d.charset = last; }
        if op == 17 { d.chars = last; }
        if op == 18 { d.private_at = last; d.size = prev; }
        if op == 19 { d.subrs = last; }
        if op == 22 { d.vs = last; }
        if op == 24 { d.store = last; }
        if op == 1207 { d.matrix = cff_matrix(data[..p-2],operands); }
        operands = p;
        if op == 1236 { d.fd = last; }
        if op == 1237 { d.select = last; }
        prev = 0; last = 0;
    }
    return true;
}

struct CffFace {
    v2: bool = false, chars: CffIndex = CffIndex {}, globals: CffIndex = CffIndex {},
    fonts: CffIndex = CffIndex {}, top: CffDict = CffDict {},
}

fn cff_face(data: const u8[:],face: CffFace&) -> bool {
    if data.len < 5 || (data[0] != 1 && data[0] != 2) { return false; }
    face.v2 = data[0] == 2;
    let header = data[2] as i64;
    if face.v2 {
        let end = header+tt_u(data,3);
        if !cff_dict(data,header,end,face.top) { return false; }
        face.globals = cff_index(data,end,true);
    } else {
        let names = cff_index(data,header,false);
        let dicts = cff_index(data,names.end,false);
        let a,b = cff_range(data,dicts,0);
        if names.count == 0 || a == 0 || !cff_dict(data,a,b,face.top) { return false; }
        let strings = cff_index(data,dicts.end,false);
        if strings.end == 0 { return false; }
        face.globals = cff_index(data,strings.end,false);
    }
    if face.globals.end == 0 || face.top.chars <= 0 { return false; }
    face.top.matrix = cff_normalize(face.top.matrix);
    face.chars = cff_index(data,face.top.chars,face.v2);
    if face.top.fd != 0 {
        face.fonts = cff_index(data,face.top.fd,face.v2);
        if face.fonts.count == 0 { return false; }
    }
    return face.chars.count > 0;
}

fn cff_select(data: const u8[:],p: i64,id: i64) -> i64 {
    if p == 0 { return 0; }
    if p < 0 || p >= data.len { return -1; }
    let format = data[p];
    if format == 0 { return cff_uint(data,p+1+id,1); }
    if format != 3 && format != 4 { return -1; }
    let n: i64 = if format == 4 { 4 } else { 2 };
    let width = n+n/2;
    let count = cff_uint(data,p+1,n);
    let start = p+1+n;
    if count <= 0 || start+count*width+n > data.len { return -1; }
    var lo: i64 = 0; var hi = count;
    while lo < hi {
        let mid = (lo+hi)/2;
        if cff_uint(data,start+mid*width,n) <= id { lo = mid+1; } else { hi = mid; }
    }
    if lo == 0 || id >= cff_uint(data,start+lo*width,n) { return -1; }
    return cff_uint(data,start+(lo-1)*width+n,n/2);
}

fn cff_private(data: const u8[:],face: const CffFace&,id: i64,result: CffDict&) -> bool {
    var font = face.top;
    font.matrix = CffMatrix {};
    if face.fonts.count > 0 {
        let index = cff_select(data,face.top.select,id);
        let a,b = cff_range(data,face.fonts,index);
        if a == 0 || !cff_dict(data,a,b,font) { return false; }
    }
    if !cff_dict(data,font.private_at,font.private_at+font.size,result) { return false; }
    result.matrix = cff_combine(face.top.matrix,font.matrix);
    if result.subrs != 0 { result.subrs += font.private_at; }
    return true;
}

// Endchar composites use Adobe StandardEncoding, even in fonts with a
// custom encoding. Convert the character code to a standard string id
// and use the font's charset to find the corresponding charstring.
fn cff_component(data: const u8[:],face: const CffFace&,code: i64) -> i64 {
    let high: u8[96] = [
          0, 96, 97, 98, 99,100,101,102,103,104,105,106,107,108,109,110,
          0,111,112,113,114,  0,115,116,117,118,119,120,121,122,  0,123,
          0,124,125,126,127,128,129,130,131,  0,132,133,  0,134,135,136,
        137,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
          0,138,  0,139,  0,  0,  0,  0,140,141,142,143,  0,  0,  0,  0,
          0,144,  0,  0,  0,145,  0,  0,146,147,148,149,  0,  0,  0,  0,
    ];
    if code < 0 || code > 255 { return -1; }
    var sid: i64 = 0;
    if code >= 32 && code <= 126 { sid = code-31; }
    if code >= 160 { sid = high[code-160]; }
    var p = face.top.charset;
    if sid == 0 || p == 0 { return sid; }
    if p == 1 || p == 2 {
        // Only these standard strings also occur in the Expert charsets.
        if sid == 1 { return 1; }
        let offset: i64 = if p == 1 { 12 } else { 8 };
        if sid >= 13 && sid <= 15 { return offset+sid-13; }
        if sid == 99 { return offset+3; }
        if sid == 27 || sid == 28 { return offset+14+sid-27; }
        if sid == 109 || sid == 110 { return (if p == 1 { 46 } else { 41 })+sid-109; }
        return -1;
    }
    if p < 0 || p >= data.len || data[p] > 2 { return -1; }
    let width = data[p] as i64; p += 1;
    var id: i64 = 1;
    while id < face.chars.count && p+2+width <= data.len {
        let start = tt_u(data,p);
        let last = cff_uint(data,p+2,width);
        if sid >= start && sid <= start+last { return id+sid-start; }
        p += 2+width;
        id += last+1;
    }
    return -1;
}
