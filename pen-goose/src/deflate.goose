// RFC 1950/1951 writer for packaged assets. The match history is limited
// to one 32 KiB window and the search effort per input byte is bounded.
import std;
import binary;
import png;

struct DeflateBits {
    word: u32 = 0,
    used: u32 = 0,
}

fn emit_bits(out: u8[>..]&, bits: DeflateBits&, value: u32, length: u32) {
    bits.word |= value<<bits.used;
    bits.used += length;
    while bits.used >= 8 {
        out.push((bits.word&255) as! u8);
        bits.word >>= 8;
        bits.used -= 8;
    }
}

fn reverse_code(v: u32, width: u32) -> u32 {
    var x = ((v&0x5555)<<1)|((v>>1)&0x5555);
    x = ((x&0x3333)<<2)|((x>>2)&0x3333);
    x = ((x&0x0f0f)<<4)|((x>>4)&0x0f0f);
    x = ((x&0x00ff)<<8)|(x>>8);
    return x>>(16-width);
}

fn fixed_code(out: u8[>..]&, bits: DeflateBits&, code: u32) {
    if code < 144 { emit_bits(out,bits,reverse_code(48+code,8),8); }
    else if code < 256 { emit_bits(out,bits,reverse_code(400+code-144,9),9); }
    else if code < 280 { emit_bits(out,bits,reverse_code(code-256,7),7); }
    else { emit_bits(out,bits,reverse_code(192+code-280,8),8); }
}

fn emit_match(out: u8[>..]&, bits: DeflateBits&, length: i64, distance: i64) {
    var li: i64 = 28;
    if length < 258 {
        li = 0;
        while LEN_BASE[li+1] <= length { li += 1; }
    }
    fixed_code(out,bits,(257+li) as! u32);
    emit_bits(out,bits,(length-LEN_BASE[li]) as! u32,LEN_EX[li] as! u32);
    var di: i64 = 0;
    while di < 29 && DIST_BASE[di+1] <= distance { di += 1; }
    emit_bits(out,bits,reverse_code(di as! u32,5),5);
    emit_bits(out,bits,(distance-DIST_BASE[di]) as! u32,DIST_EX[di] as! u32);
}

fn match_key(raw: const u8[:], at: i64) -> i64 {
    let v = (raw[at] as u32)|((raw[at+1] as u32)<<8)|((raw[at+2] as u32)<<16);
    return ((v*0x1e35a7bd)>>16) as i64;
}

fn deflate_fixed(raw: const u8[:], out: u8[>..]&) {
    var bits = DeflateBits {};
    deflate_block(raw,out,bits,true);
}

// Keep the trailing bits between chunks. Each block starts a fresh
// match history, so a large archive needs only one input chunk.
fn deflate_block(raw: const u8[:], out: u8[>..]&, bits: DeflateBits&, final: bool) {
    emit_bits(out,bits,if final { 3 } else { 2 },3);
    lz_matches(raw) { start,at,length,distance =>
        for byte in raw[start..at] { fixed_code(out,bits,byte as u32); }
        if length > 0 { emit_match(out,bits,length,distance); }
    };
    fixed_code(out,bits,256);
    if final && bits.used > 0 { out.push(bits.word as! u8); }
}

// Emit runs of literals followed by one backreference. The last run
// can have just literals. Both web encodings share the same search.
fn lz_matches<Emit>(raw: const u8[:]) {
    var start: i64 = 0;
    var head: i32[>..] = [];
    var previous: i32[>..] = [];
    head.resize(65536,-1);
    previous.resize(32768,-1);
    var at: i64 = 0;
    while at+2 < raw.len {
        let key = match_key(raw,at);
        var candidate = head[key] as i64;
        let limit = if at+258 < raw.len { 258 } else { raw.len-at };
        var best: i64 = 2;
        var distance: i64 = 0;
        var tries: i64 = 32;
        while candidate >= 0 && at-candidate <= 32768 && tries > 0 {
            if raw[candidate+best] == raw[at+best] && raw[candidate] == raw[at] && raw[candidate+1] == raw[at+1] {
                var n: i64 = 2;
                while n < limit && raw[candidate+n] == raw[at+n] { n += 1; }
                if n > best {
                    best = n;
                    distance = at-candidate;
                    if best >= limit || best >= 128 { break; }
                    if best >= 32 && tries > 4 { tries = 4; }
                }
            }
            tries -= 1;
            candidate = previous[candidate&32767] as i64;
        }
        if best < 3 || (best == 3 && distance > 4096) {
            best = 1;
        } else {
            Emit(start,at,best,distance);
            start = at+best;
        }
        let end = at+best;
        while at < end && at+2 < raw.len {
            let hash = match_key(raw,at);
            previous[at&32767] = head[hash];
            head[hash] = at as! i32;
            at += 1;
        }
        at = end;
    }
    if start < raw.len { Emit(start,raw.len,0 as i64,0 as i64); }
}

// Switch between fixed codes and stored blocks without losing a partial
// byte from the previous block. Only the final chunk can set BFINAL.
fn deflate_chunk(raw: const u8[:], out: u8[>..]&, bits: DeflateBits&, final: bool) {
    let save = bits;
    let start = out.len;
    if raw.len < 2147483648 {
        deflate_block(raw,out,bits,final);
        if out.len-start <= raw.len+5*((raw.len+65534)/65535) { return; }
        bits = save;
        out.resize(start,0);
    }
    var at: i64 = 0;
    loop {
        let n = if raw.len-at > 65535 { 65535 } else { raw.len-at };
        emit_bits(out,bits,if final && at+n == raw.len { 1 } else { 0 },3);
        if bits.used > 0 { emit_bits(out,bits,0,8-bits.used); }
        binary::write_u16le(out,n as! u16);
        binary::write_u16le(out,(65535-n) as! u16);
        out.append(raw[at..at+n]);
        at += n;
        if at == raw.len { break; }
    }
}

fn zlib_deflate(raw: const u8[:], out: u8[>..]&) {
    out.push(120);
    out.push(1);
    var bits = DeflateBits {};
    deflate_chunk(raw,out,bits,true);
    var a: u32 = 1;
    var b: u32 = 0;
    adler_update(a,b,raw);
    png_put_be32(out,(b<<16)|a);
}
