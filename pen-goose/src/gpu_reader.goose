// Both GPU devices read the renderer's copied command stream.
import std;
import binary;

struct GpuReader {
    bytes: const u8[:],
    pos: i64 = 0,
}

fn next_word(r: GpuReader&) -> u32 {
    if r.pos+4 > r.bytes.len { abort("truncated GPU instruction"); }
    let v = binary::u32le(r.bytes,r.pos);
    r.pos += 4;
    return v;
}

fn next_float(r: GpuReader&) -> f32 { return binary::f32_of_bits(next_word(r)); }

fn next_blob(r: GpuReader&) -> const u8[:] {
    let n = next_word(r) as i64;
    let at = r.pos;
    if n > r.bytes.len-at { abort("truncated GPU data"); }
    r.pos += n;
    return r.bytes[at..at+n];
}

fn next_count(r: GpuReader&, limit: i64) -> i64 {
    let n = next_word(r) as i64;
    if n > limit { abort("oversized GPU descriptor"); }
    return n;
}
