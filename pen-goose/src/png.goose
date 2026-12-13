// Pure-Goose PNG encoder (RGBA8, zlib stored blocks, CRC32 + Adler32) and
// PNG decoder (supports stored & dynamic/fixed DEFLATE + all 5 scanline filters)
// plus pixel-diff comparator for golden visual tests.
import std;
import math_ext;

fn png_put_be32(out: u8[>..]&, v: u32) {
    out.push(((v >> 24) & 0xff) as! u8);
    out.push(((v >> 16) & 0xff) as! u8);
    out.push(((v >> 8) & 0xff) as! u8);
    out.push((v & 0xff) as! u8);
}

fn png_read_be32(b: const u8[:], off: i64) -> u32 {
    return ((b[off] as u32) << 24) |
           ((b[off + 1] as u32) << 16) |
           ((b[off + 2] as u32) << 8) |
           (b[off + 3] as u32);
}

fn crc32_update(crc_in: u32, data: const u8[:]) -> u32 {
    var c = crc_in ^ 0xffff_ffff;
    for b in data {
        c = c ^ (b as u32);
        for _ in 8 {
            if (c & 1) != 0 {
                c = (c >> 1) ^ 0xedb88320;
            } else {
                c = c >> 1;
            }
        }
    }
    return c ^ 0xffff_ffff;
}

fn png_write_chunk(out: u8[>..]&, tag: const u8[:], payload: const u8[:]) {
    png_put_be32(out, payload.len as! u32);
    let start = out.len;
    out.append(tag);
    out.append(payload);
    let crc = crc32_update(0, out[start..out.len]);
    png_put_be32(out, crc);
}

// Encodes an RGBA8 image (width * height * 4 bytes) as a valid PNG byte buffer.
fn png_encode_rgba(width: i64, height: i64, rgba: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if width <= 0 || height <= 0 || rgba.len < width * height * 4 {
        return false;
    }
    // PNG signature
    out.push(137); out.push(80); out.push(78); out.push(71);
    out.push(13); out.push(10); out.push(26); out.push(10);

    // IHDR
    var ihdr: u8[>..] = [];
    png_put_be32(ihdr, width as! u32);
    png_put_be32(ihdr, height as! u32);
    ihdr.push(8); // bit depth
    ihdr.push(6); // RGBA
    ihdr.push(0); // compression
    ihdr.push(0); // filter
    ihdr.push(0); // interlace
    png_write_chunk(out, "IHDR", ihdr);

    // Build filtered scanlines (filter byte 0 = None per row) and compute Adler-32.
    let row_bytes = width * 4;
    let raw_len = height * (1 + row_bytes);
    var raw: u8[>..] = [];
    var adler_a: u32 = 1;
    var adler_b: u32 = 0;
    for y in height {
        raw.push(0);
        adler_a = (adler_a + 0) % 65521;
        adler_b = (adler_b + adler_a) % 65521;
        let src_off = y * row_bytes;
        for x in row_bytes {
            let b = rgba[src_off + x];
            raw.push(b);
            adler_a += b as u32;
            if adler_a >= 65521 { adler_a -= 65521; }
            adler_b += adler_a;
            if adler_b >= 65521 { adler_b -= 65521; }
        }
    }

    // Wrap raw scanlines in a valid zlib stream using uncompressed DEFLATE blocks (<= 65535 bytes each).
    var zbuf: u8[>..] = [];
    zbuf.push(0x78); // CMF: deflate, 32K window
    zbuf.push(0x01); // FLG: no dict, check bits (0x7801 % 31 == 0)
    var pos: i64 = 0;
    while pos < raw_len {
        var blk_len = raw_len - pos;
        var bfinal: u8 = 1;
        if blk_len > 65535 {
            blk_len = 65535;
            bfinal = 0;
        }
        zbuf.push(bfinal); // BTYPE=00 (stored)
        let ln = blk_len as! u32;
        let nln = ln ^ 0xffff;
        zbuf.push((ln & 0xff) as! u8);
        zbuf.push(((ln >> 8) & 0xff) as! u8);
        zbuf.push((nln & 0xff) as! u8);
        zbuf.push(((nln >> 8) & 0xff) as! u8);
        zbuf.append(raw[pos..pos + blk_len]);
        pos += blk_len;
    }
    let adler = (adler_b << 16) | adler_a;
    png_put_be32(zbuf, adler);

    png_write_chunk(out, "IDAT", zbuf);
    var empty: u8[>..] = [];
    png_write_chunk(out, "IEND", empty);
    return true;
}

// =========================================================================
// Minimal DEFLATE inflater + PNG decoder (RGBA8/RGB8) for golden visual diff
// =========================================================================

struct BitReader {
    pos: i64,
    bits: u64,
    nbits: i64,
    bad: bool,
}

fn br_read(src: const u8[:], br: BitReader&, n: i64) -> u32 {
    while br.nbits < n {
        if br.pos >= src.len { br.bad = true; return 0; }
        br.bits = br.bits | ((src[br.pos] as u64) << (br.nbits as! u64));
        br.pos += 1;
        br.nbits += 8;
    }
    let mask = ((1 as u64) << (n as! u64)) - 1;
    let v = (br.bits & mask) as! u32;
    br.bits = br.bits >> (n as! u64);
    br.nbits -= n;
    return v;
}

fn br_align(br: BitReader&) {
    let rem = br.nbits & 7;
    if rem > 0 {
        br.bits = br.bits >> (rem as! u64);
        br.nbits -= rem;
    }
}

struct HuffTable {
    counts: i64[16],
    syms: u16[320],
}

fn huff_build(lens: const u8[:], n: i64, ht: HuffTable&) -> bool {
    for i in 16 { ht.counts[i] = 0; }
    for i in n {
        let l = lens[i] as i64;
        if l > 15 { return false; }
        ht.counts[l] += 1;
    }
    ht.counts[0] = 0;
    var offs: i64[16] = [0; 16];
    for i in 1..15 {
        offs[i + 1] = offs[i] + ht.counts[i];
    }
    for i in n {
        let l = lens[i] as i64;
        if l != 0 {
            ht.syms[offs[l]] = i as! u16;
            offs[l] += 1;
        }
    }
    return true;
}

fn huff_decode(src: const u8[:], br: BitReader&, ht: const HuffTable&) -> i64 {
    var code: i64 = 0;
    var first: i64 = 0;
    var idx: i64 = 0;
    for ln in 1..16 {
        code = (code << 1) | (br_read(src, br, 1) as i64);
        if br.bad { return -1; }
        let cnt = ht.counts[ln];
        if code - cnt < first {
            return ht.syms[idx + (code - first)] as i64;
        }
        idx += cnt;
        first = (first + cnt) << 1;
    }
    return -1;
}

const LEN_BASE: i64[29] = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
const LEN_EX: i64[29] = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
const DIST_BASE: i64[30] = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
const DIST_EX: i64[30] = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
const CL_ORDER: i64[19] = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];

fn zlib_inflate(src: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if src.len < 6 { return false; }
    let cmf = src[0];
    let flg = src[1];
    if (cmf & 0x0f) != 8 || (((cmf as i64) * 256 + (flg as i64)) % 31) != 0 {
        return false;
    }
    var br = BitReader { pos: 2, bits: 0, nbits: 0, bad: false };
    if (flg & 0x20) != 0 { br.pos += 4; }

    var lit_ht = HuffTable { counts: [0; 16], syms: [0; 320] };
    var dist_ht = HuffTable { counts: [0; 16], syms: [0; 320] };

    loop {
        let bfinal = br_read(src, br, 1);
        let btype = br_read(src, br, 2);
        if br.bad { return false; }
        if btype == 0 {
            br_align(br);
            let ln = br_read(src, br, 16) as i64;
            let _nln = br_read(src, br, 16);
            if br.bad { return false; }
            for _ in ln {
                let b = br_read(src, br, 8) as! u8;
                if br.bad { return false; }
                out.push(b);
            }
        } else if btype == 1 || btype == 2 {
            var llens: u8[320] = [0; 320];
            var dlens: u8[32] = [0; 32];
            if btype == 1 {
                for i in 0..144 { llens[i] = 8; }
                for i in 144..256 { llens[i] = 9; }
                for i in 256..280 { llens[i] = 7; }
                for i in 280..288 { llens[i] = 8; }
                for i in 32 { dlens[i] = 5; }
                if !huff_build(llens, 288, lit_ht) || !huff_build(dlens, 32, dist_ht) { return false; }
            } else {
                let hlit = (br_read(src, br, 5) as i64) + 257;
                let hdist = (br_read(src, br, 5) as i64) + 1;
                let hclen = (br_read(src, br, 4) as i64) + 4;
                if br.bad || hlit > 286 || hdist > 30 { return false; }
                var clens: u8[19] = [0; 19];
                for i in hclen { clens[CL_ORDER[i]] = br_read(src, br, 3) as! u8; }
                var cl_ht = HuffTable { counts: [0; 16], syms: [0; 320] };
                if !huff_build(clens, 19, cl_ht) { return false; }
                var all_lens: u8[320] = [0; 320];
                let total = hlit + hdist;
                var idx: i64 = 0;
                while idx < total {
                    let sym = huff_decode(src, br, cl_ht);
                    if sym < 0 { return false; }
                    if sym < 16 {
                        all_lens[idx] = sym as! u8;
                        idx += 1;
                    } else if sym == 16 {
                        if idx == 0 { return false; }
                        let rep = (br_read(src, br, 2) as i64) + 3;
                        let prev = all_lens[idx - 1];
                        for _ in rep { if idx < total { all_lens[idx] = prev; idx += 1; } }
                    } else if sym == 17 {
                        let rep = (br_read(src, br, 3) as i64) + 3;
                        for _ in rep { if idx < total { all_lens[idx] = 0; idx += 1; } }
                    } else {
                        let rep = (br_read(src, br, 7) as i64) + 11;
                        for _ in rep { if idx < total { all_lens[idx] = 0; idx += 1; } }
                    }
                }
                for i in hlit { llens[i] = all_lens[i]; }
                for i in hdist { dlens[i] = all_lens[hlit + i]; }
                if !huff_build(llens, hlit, lit_ht) || !huff_build(dlens, hdist, dist_ht) { return false; }
            }
            loop {
                let sym = huff_decode(src, br, lit_ht);
                if sym < 0 { return false; }
                if sym < 256 {
                    out.push(sym as! u8);
                } else if sym == 256 {
                    break;
                } else {
                    let li = sym - 257;
                    if li < 0 || li >= 29 { return false; }
                    let length = LEN_BASE[li] + (br_read(src, br, LEN_EX[li]) as i64);
                    let di = huff_decode(src, br, dist_ht);
                    if di < 0 || di >= 30 { return false; }
                    let dist = DIST_BASE[di] + (br_read(src, br, DIST_EX[di]) as i64);
                    if br.bad || dist > out.len { return false; }
                    for _ in length {
                        let b = out[out.len - dist];
                        out.push(b);
                    }
                }
            }
        } else {
            return false;
        }
        if bfinal != 0 { break; }
    }
    return true;
}

fn paeth(a: i64, b: i64, c: i64) -> i64 {
    let p = a + b - c;
    var pa = p - a; if pa < 0 { pa = -pa; }
    var pb = p - b; if pb < 0 { pb = -pb; }
    var pc = p - c; if pc < 0 { pc = -pc; }
    if pa <= pb && pa <= pc { return a; }
    if pb <= pc { return b; }
    return c;
}

// Decodes an 8-bit RGB or RGBA PNG into RGBA8 pixels. Returns (width, height, ok).
fn png_decode_rgba(bytes: const u8[:], rgba_out: u8[>..]&) -> i64, i64, bool {
    rgba_out.clear();
    if bytes.len < 33 || bytes[0] != 137 || bytes[1] != 80 || bytes[2] != 78 || bytes[3] != 71 {
        return 0, 0, false;
    }
    var width: i64 = 0;
    var height: i64 = 0;
    var ctype: u8 = 0;
    var idat: u8[>..] = [];
    var pos: i64 = 8;
    while pos + 12 <= bytes.len {
        let clen = png_read_be32(bytes, pos) as i64;
        let t0 = bytes[pos + 4]; let t1 = bytes[pos + 5]; let t2 = bytes[pos + 6]; let t3 = bytes[pos + 7];
        pos += 8;
        if pos + clen + 4 > bytes.len { break; }
        if t0 == 'I' && t1 == 'H' && t2 == 'D' && t3 == 'R' && clen >= 13 {
            width = png_read_be32(bytes, pos) as i64;
            height = png_read_be32(bytes, pos + 4) as i64;
            let depth = bytes[pos + 8];
            ctype = bytes[pos + 9];
            if depth != 8 || (ctype != 2 && ctype != 6) { return 0, 0, false; }
        } else if t0 == 'I' && t1 == 'D' && t2 == 'A' && t3 == 'T' {
            idat.append(bytes[pos..pos + clen]);
        } else if t0 == 'I' && t1 == 'E' && t2 == 'N' && t3 == 'D' {
            break;
        }
        pos += clen + 4;
    }
    if width <= 0 || height <= 0 || idat.len == 0 { return 0, 0, false; }
    var raw: u8[>..] = [];
    if !zlib_inflate(idat, raw) { return 0, 0, false; }
    let bpp: i64 = if ctype == 6 { 4 } else { 3 };
    let stride = width * bpp;
    if raw.len < height * (1 + stride) { return 0, 0, false; }

    var prev: u8[>..] = [];
    prev.resize(stride, 0);
    var cur: u8[>..] = [];
    cur.resize(stride, 0);

    var rpos: i64 = 0;
    for _ in height {
        let flt = raw[rpos]; rpos += 1;
        for i in stride {
            let x = raw[rpos + i] as i64;
            let a = if i >= bpp { cur[i - bpp] as i64 } else { 0 };
            let b = prev[i] as i64;
            let c = if i >= bpp { prev[i - bpp] as i64 } else { 0 };
            var v = x;
            if flt == 1 { v = (x + a) & 0xff; }
            else if flt == 2 { v = (x + b) & 0xff; }
            else if flt == 3 { v = (x + ((a + b) >> 1)) & 0xff; }
            else if flt == 4 { v = (x + paeth(a, b, c)) & 0xff; }
            cur[i] = v as! u8;
        }
        rpos += stride;
        for x in width {
            let off = x * bpp;
            rgba_out.push(cur[off]);
            rgba_out.push(cur[off + 1]);
            rgba_out.push(cur[off + 2]);
            rgba_out.push(if bpp == 4 { cur[off + 3] } else { 255 });
        }
        for i in stride { prev[i] = cur[i]; }
    }
    return width, height, true;
}

struct ImageDiff {
    same_size: bool,
    max_channel_diff: i64,
    mean_abs_diff: f64,
    mismatched_pixels: i64,
}

fn diff_rgba_images(w1: i64, h1: i64, a: const u8[:], w2: i64, h2: i64, b: const u8[:], tol: i64) -> ImageDiff {
    if w1 != w2 || h1 != h2 {
        return ImageDiff { same_size: false, max_channel_diff: 255, mean_abs_diff: 255.0, mismatched_pixels: w1 * h1 };
    }
    let npix = w1 * h1;
    var max_d: i64 = 0;
    var sum_d: i64 = 0;
    var bad_px: i64 = 0;
    for i in npix {
        let o = i * 4;
        var pmax: i64 = 0;
        for c in 4 {
            var d = (a[o + c] as i64) - (b[o + c] as i64);
            if d < 0 { d = -d; }
            sum_d += d;
            if d > pmax { pmax = d; }
        }
        if pmax > max_d { max_d = pmax; }
        if pmax > tol { bad_px += 1; }
    }
    let mean = if npix > 0 { (sum_d as f64) / ((npix * 4) as f64) } else { 0.0 };
    return ImageDiff { same_size: true, max_channel_diff: max_d, mean_abs_diff: mean, mismatched_pixels: bad_px };
}
