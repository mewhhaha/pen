// SHA-256 and FNV-1a 64-bit hashing utilities for packet verification,
// artifact digests, and deterministic replay checks.
import std;
import binary;

const SHA256_K: u32[64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn rotr_u32(x: u32, n: u32) -> u32 {
    return (x >> n) | (x << (32 - n));
}

struct Sha256Digest {
    bytes: u8[32],
}

fn sha256_bytes(data: const u8[:]) -> Sha256Digest {
    var h0: u32 = 0x6a09e667;
    var h1: u32 = 0xbb67ae85;
    var h2: u32 = 0x3c6ef372;
    var h3: u32 = 0xa54ff53a;
    var h4: u32 = 0x510e527f;
    var h5: u32 = 0x9b05688c;
    var h6: u32 = 0x1f83d9ab;
    var h7: u32 = 0x5be0cd19;

    let msg_len = data.len;
    let bit_len = (msg_len as u64) * 8;
    // Padded length: multiple of 64 bytes with 0x80 + 8-byte big-endian length.
    var total = msg_len + 9;
    let rem = total % 64;
    if rem != 0 { total += 64 - rem; }

    var w: u32[64] = [0; 64];
    var blk: u8[64] = [0; 64];

    var pos: i64 = 0;
    while pos < total {
        for i in 64 {
            let idx = pos + i;
            if idx < msg_len {
                blk[i] = data[idx];
            } else if idx == msg_len {
                blk[i] = 0x80;
            } else if idx >= total - 8 {
                let shift = ((total - 1 - idx) * 8) as! u64;
                blk[i] = ((bit_len >> shift) & 0xff) as! u8;
            } else {
                blk[i] = 0;
            }
        }
        for i in 16 {
            let j = i * 4;
            w[i] = ((blk[j] as u32) << 24) |
                   ((blk[j + 1] as u32) << 16) |
                   ((blk[j + 2] as u32) << 8) |
                   (blk[j + 3] as u32);
        }
        for i in 16..64 {
            let s0 = rotr_u32(w[i - 15], 7) ^ rotr_u32(w[i - 15], 18) ^ (w[i - 15] >> 3);
            let s1 = rotr_u32(w[i - 2], 17) ^ rotr_u32(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = ((w[i - 16] as u64 + s0 as u64 + w[i - 7] as u64 + s1 as u64) & 0xffff_ffff) as! u32;
        }
        var a = h0;
        var b = h1;
        var c = h2;
        var d = h3;
        var e = h4;
        var f = h5;
        var g = h6;
        var hh = h7;
        for i in 64 {
            let s1 = rotr_u32(e, 6) ^ rotr_u32(e, 11) ^ rotr_u32(e, 25);
            let ch = (e & f) ^ ((e ^ 0xffff_ffff) & g);
            let t1 = ((hh as u64 + s1 as u64 + ch as u64 + SHA256_K[i] as u64 + w[i] as u64) & 0xffff_ffff) as! u32;
            let s0 = rotr_u32(a, 2) ^ rotr_u32(a, 13) ^ rotr_u32(a, 22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = ((s0 as u64 + maj as u64) & 0xffff_ffff) as! u32;
            hh = g;
            g = f;
            f = e;
            e = ((d as u64 + t1 as u64) & 0xffff_ffff) as! u32;
            d = c;
            c = b;
            b = a;
            a = ((t1 as u64 + t2 as u64) & 0xffff_ffff) as! u32;
        }
        h0 = ((h0 as u64 + a as u64) & 0xffff_ffff) as! u32;
        h1 = ((h1 as u64 + b as u64) & 0xffff_ffff) as! u32;
        h2 = ((h2 as u64 + c as u64) & 0xffff_ffff) as! u32;
        h3 = ((h3 as u64 + d as u64) & 0xffff_ffff) as! u32;
        h4 = ((h4 as u64 + e as u64) & 0xffff_ffff) as! u32;
        h5 = ((h5 as u64 + f as u64) & 0xffff_ffff) as! u32;
        h6 = ((h6 as u64 + g as u64) & 0xffff_ffff) as! u32;
        h7 = ((h7 as u64 + hh as u64) & 0xffff_ffff) as! u32;
        pos += 64;
    }

    var out = Sha256Digest { bytes: [0; 32] };
    let hs: u32[8] = [h0, h1, h2, h3, h4, h5, h6, h7];
    for i in 8 {
        let v = hs[i];
        out.bytes[i * 4] = ((v >> 24) & 0xff) as! u8;
        out.bytes[i * 4 + 1] = ((v >> 16) & 0xff) as! u8;
        out.bytes[i * 4 + 2] = ((v >> 8) & 0xff) as! u8;
        out.bytes[i * 4 + 3] = (v & 0xff) as! u8;
    }
    return out;
}

const HEX_CHARS: const u8[:] = "0123456789abcdef";

fn append_hex_u8(out: u8[>..]&, b: u8) {
    out.push(HEX_CHARS[(b >> 4) as i64]);
    out.push(HEX_CHARS[(b & 0x0f) as i64]);
}

fn append_sha256_hex(out: u8[>..]&, d: const Sha256Digest&) {
    for i in 32 {
        append_hex_u8(out, d.bytes[i]);
    }
}

fn sha256_f32_le(lanes: const f32[:]) -> Sha256Digest {
    var buf: u8[>..] = [];
    for v in lanes {
        let bits = binary::bits_of_f32(v);
        buf.push((bits & 0xff) as! u8);
        buf.push(((bits >> 8) & 0xff) as! u8);
        buf.push(((bits >> 16) & 0xff) as! u8);
        buf.push(((bits >> 24) & 0xff) as! u8);
    }
    return sha256_bytes(buf);
}

fn append_hex_u64(out: u8[>..]&, v: u64) {
    for i in 16 {
        let shift = ((15 - i) * 4) as! u64;
        out.push(HEX_CHARS[((v >> shift) & 0x0f) as! i64]);
    }
}

// FNV-1a 64-bit hash over little-endian f32 bits, matching pen_protocol::boundary.
fn fnv1a_init() -> u64 {
    return 0xcbf29ce484222325;
}

fn fnv1a_lane(h_in: u64, lane: f32) -> u64 {
    let bits = binary::bits_of_f32(lane);
    var h = h_in;
    h = (h ^ (bits & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 8) & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 16) & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 24) & 0xff) as u64) * 0x0100000001b3;
    return h;
}
