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

struct Sha256Digest {
    bytes: u8[32],
}

struct Sha256State {
    words: u32[8] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                     0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19],
    size: u64 = 0,
}

fn sha256_bytes(data: const u8[:]) -> Sha256Digest {
    var state = Sha256State {};
    sha256_blocks(state,data,true);
    return sha256_result(state);
}

// Supply complete 64-byte blocks until the last call. Only the last
// block is padded, with the length of the entire file in bits.
fn sha256_blocks(state: Sha256State&,data: const u8[:],final: bool) {
    var h0 = state.words[0];
    var h1 = state.words[1];
    var h2 = state.words[2];
    var h3 = state.words[3];
    var h4 = state.words[4];
    var h5 = state.words[5];
    var h6 = state.words[6];
    var h7 = state.words[7];
    let msg_len = data.len;
    state.size += msg_len as u64;
    let bit_len = state.size*8;
    // Padded length: multiple of 64 bytes with 0x80 + 8-byte big-endian length.
    var total = if final { msg_len+9 } else { msg_len };
    let rem = total % 64;
    if rem != 0 { total += 64 - rem; }

    var w: u32[64] = [0; 64];
    var blk: u8[64] = [0; 64];

    var pos: i64 = 0;
    while pos < total {
        // Read complete blocks directly. Only the final one or two
        // blocks need the 0x80 byte, zero padding and bit count.
        if pos+64 <= msg_len {
            for i in 16 { w[i] = binary::u32be(data,pos+i*4); }
        } else {
            for i in 64 {
                let idx = pos+i;
                if idx < msg_len { blk[i] = data[idx]; }
                else if idx == msg_len { blk[i] = 0x80; }
                else if idx >= total-8 {
                    let shift = ((total-1-idx)*8) as! u64;
                    blk[i] = ((bit_len >> shift) & 0xff) as! u8;
                } else { blk[i] = 0; }
            }
            for i in 16 { w[i] = binary::u32be(blk,i*4); }
        }
        // Goose unsigned arithmetic wraps at the word width.
        for i in 16..64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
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
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            let ch = g ^ (e & (f ^ g));
            let t1 = hh + s1 + ch + SHA256_K[i] + w[i];
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            let maj = (a & b) ^ ((a ^ b) & c);
            let t2 = s0 + maj;
            hh = g;
            g = f;
            f = e;
            e = d + t1;
            d = c;
            c = b;
            b = a;
            a = t1 + t2;
        }
        h0 = h0 + a;
        h1 = h1 + b;
        h2 = h2 + c;
        h3 = h3 + d;
        h4 = h4 + e;
        h5 = h5 + f;
        h6 = h6 + g;
        h7 = h7 + hh;
        pos += 64;
    }

    state.words = [h0,h1,h2,h3,h4,h5,h6,h7];
}

fn sha256_result(state: const Sha256State&) -> Sha256Digest {
    var out = Sha256Digest { bytes: [0; 32] };
    for i in 8 {
        let v = state.words[i];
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
    return fnv1a_word(h_in,binary::bits_of_f32(lane));
}

fn fnv1a_word(h_in: u64, bits: u32) -> u64 {
    var h = h_in;
    h = (h ^ (bits & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 8) & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 16) & 0xff) as u64) * 0x0100000001b3;
    h = (h ^ ((bits >> 24) & 0xff) as u64) * 0x0100000001b3;
    return h;
}
