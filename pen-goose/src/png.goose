// Pure-Goose PNG encoder (RGBA8, zlib stored blocks, CRC32 + Adler32) and
// PNG decoder (supports stored & dynamic/fixed DEFLATE + all 5 scanline filters)
// plus pixel-diff comparator for golden visual tests.
import std;
import engine;
import asset_yield;
import binary;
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
    if width <= 0 || height <= 0 || rgba.len < width*height*4 { return false; }
    var stream = PngStream {};
    png_begin(width,height,4,out);
    png_rows(stream,width*4,height,rgba,true,out);
    return true;
}

// One zlib stream may span multiple IDAT chunks. The offline baker
// writes a chunk per readback so only the current strip stays resident.
struct PngStream {
    started: bool = false,
    a: u32 = 1, b: u32 = 0,
}

fn png_begin(width: i64, height: i64, channels: i64, out: u8[>..]&) {
    out.clear();
    // PNG signature
    out.push(137); out.push(80); out.push(78); out.push(71);
    out.push(13); out.push(10); out.push(26); out.push(10);

    // IHDR
    var ihdr: u8[>..] = [];
    png_put_be32(ihdr, width as! u32);
    png_put_be32(ihdr, height as! u32);
    ihdr.push(8); // bit depth
    ihdr.push(if channels == 4 { 6 } else { 0 }); // RGBA or grayscale
    ihdr.push(0); // compression
    ihdr.push(0); // filter
    ihdr.push(0); // interlace
    png_write_chunk(out, "IHDR", ihdr);
}

fn png_rows(stream: PngStream&, row_bytes: i64, height: i64, pixels: const u8[:], last: bool, out: u8[>..]&) {
    // Build filtered scanlines (filter byte 0 = None per row) and compute Adler-32.
    let raw_len = height * (1 + row_bytes);
    var raw: u8[>..] = [];
    var adler_a = stream.a;
    var adler_b = stream.b;
    for y in height {
        raw.push(0);
        adler_b = (adler_b + adler_a) % 65521;
        let src_off = y * row_bytes;
        for x in row_bytes {
            let b = pixels[src_off + x];
            raw.push(b);
            adler_a += b as u32;
            if adler_a >= 65521 { adler_a -= 65521; }
            adler_b += adler_a;
            if adler_b >= 65521 { adler_b -= 65521; }
        }
    }

    // Wrap raw scanlines in a valid zlib stream using uncompressed DEFLATE blocks (<= 65535 bytes each).
    var zbuf: u8[>..] = [];
    if !stream.started {
        stream.started = true;
        zbuf.push(0x78);
        zbuf.push(0x01);
    }
    var pos: i64 = 0;
    while pos < raw_len {
        var blk_len = raw_len - pos;
        var bfinal: u8 = if last { 1 } else { 0 };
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
    stream.a = adler_a;
    stream.b = adler_b;
    if last { png_put_be32(zbuf,(adler_b << 16) | adler_a); }
    png_write_chunk(out,"IDAT",zbuf);
    if last { png_write_chunk(out,"IEND",""); }
}

// =========================================================================
// DEFLATE for PNG and GTEX. Both envelopes give an exact decoded size.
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
    fast: u16[512] = [0;512],
}

fn huff_build(lens: const u8[:], n: i64, ht: HuffTable&) -> bool {
    for i in 16 { ht.counts[i] = 0; }
    for i in n {
        let l = lens[i] as i64;
        if l > 15 { return false; }
        ht.counts[l] += 1;
    }
    ht.counts[0] = 0;
    var left: i64 = 1;
    for i in 1..16 {
        left = left * 2 - ht.counts[i];
        if left < 0 { return false; }
    }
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
    // Replicate each short code across all possible trailing bits.
    // Deflate sends each canonical code most significant bit first,
    // while the reader stores the next bit at the low end.
    for i in ht.fast.len { ht.fast[i] = 0; }
    var code: i64 = 0;
    var index: i64 = 0;
    for width in 1..10 {
        for _ in ht.counts[width] {
            var key: i64 = 0;
            var bits = code;
            for _ in width { key = (key<<1)|(bits&1); bits >>= 1; }
            let entry = (ht.syms[index]<<4)|(width as! u16);
            while key < ht.fast.len {
                ht.fast[key] = entry;
                key += 1 << (width as! u64);
            }
            index += 1;
            code += 1;
        }
        code <<= 1;
    }
    return true;
}

fn huff_decode(src: const u8[:], br: BitReader&, ht: const HuffTable&) -> i64 {
    // Peek without consuming bytes from a following stored block.
    // The final byte and codes longer than nine bits use the bit reader.
    if br.pos+2 <= src.len {
        let next = br.bits | ((binary::u16le(src,br.pos) as u64) << (br.nbits as! u64));
        let entry = ht.fast[(next&511) as i64];
        if entry != 0 {
            let _ = br_read(src,br,(entry&15) as i64);
            return (entry>>4) as i64;
        }
    }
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

fn zlib_inflate(src: const u8[:], expected: i64, out: u8[>..]&) -> bool {
    return inflate_limit(src,expected,out) && out.len == expected;
}

// 5552 is the largest run of 0xff bytes for which both Adler-32
// accumulators still fit in u32 before the next modular reduction.
fn adler_update(a: u32&, b: u32&, data: const u8[:]) {
    var start: i64 = 0;
    var x = a;
    var y = b;
    while start < data.len {
        let end = if data.len-start > 5552 { start+5552 } else { data.len };
        for byte in data[start..end] { x += byte as u32; y += x; }
        x %= 65521;
        y %= 65521;
        start = end;
    }
    a = x;
    b = y;
}

fn valid_zlib_header(src: const u8[:]) -> bool {
    if src.len < 2 { return false; }
    let cmf = src[0];
    let flg = src[1];
    if (cmf & 0x0f) != 8 || cmf > 120 || (flg & 0x20) != 0 || (((cmf as i64) * 256 + (flg as i64)) % 31) != 0 {
        return false;
    }
    return true;
}

fn inflate_limit(src: const u8[:], expected: i64, out: u8[>..]&) -> bool {
    out.clear();
    if src.len < 6 { return false; }
    if !valid_zlib_header(src) { return false; }
    if !inflate_raw(src[2..src.len-4],expected,out) { return false; }
    var a: u32 = 1;
    var b: u32 = 0;
    adler_update(a,b,out);
    return png_read_be32(src, src.len-4) == ((b << 16) | a);
}

// Raw DEFLATE payload shared by PNG, zlib and gzipped plugin programs.
fn inflate_raw(src: const u8[:], expected: i64, out: u8[>..]&) -> bool {
    out.clear();
    var stream = InflateStream {};
    return inflate_step(src,expected,out,stream,true,0) && stream.done;
}

// A file reader can resume in the middle of a compressed block. Preserve
// the bit reservoir and both code tables across input and output windows.
struct InflateStream {
    reader: BitReader = BitReader { pos: 0, bits: 0, nbits: 0, bad: false },
    literals: HuffTable = HuffTable { counts: [0;16], syms: [0;320] },
    distances: HuffTable = HuffTable { counts: [0;16], syms: [0;320] },
    coded: bool = false,
    final: bool = false,
    done: bool = false,
}

fn inflate_step(src: const u8[:], expected: i64, out: u8[>..]&, stream: InflateStream&,
                last: bool, flush_at: i64) -> bool {
    var br = stream.reader;
    var checkpoint: i64 = 32768;
    while !stream.done {
        if flush_at > 0 && out.len >= flush_at { break; }
        if !stream.coded {
            // Reserve enough input for the largest stored block and
            // its header, or the dynamic code lengths of a new block.
            if !last && src.len-br.pos < 65541 { break; }
            stream.final = br_read(src,br,1) != 0;
            let btype = br_read(src, br, 2);
            if br.bad { return false; }
            if btype == 0 {
                br_align(br);
                let ln = br_read(src, br, 16) as i64;
                let nln = br_read(src, br, 16) as i64;
                if br.bad || ln + nln != 65535 || ln > expected - out.len || br.pos + ln > src.len { return false; }
                out.append(src[br.pos..br.pos + ln]);
                br.pos += ln;
                const if WEB_GUEST { asset_checkpoint(); }
            } else if btype == 1 || btype == 2 {
                var llens: u8[320] = [0; 320];
                var dlens: u8[32] = [0; 32];
                if btype == 1 {
                    for i in 0..144 { llens[i] = 8; }
                    for i in 144..256 { llens[i] = 9; }
                    for i in 256..280 { llens[i] = 7; }
                    for i in 280..288 { llens[i] = 8; }
                    for i in 32 { dlens[i] = 5; }
                    if !huff_build(llens, 288, stream.literals) || !huff_build(dlens, 32, stream.distances) { return false; }
                } else {
                    let hlit = (br_read(src, br, 5) as i64) + 257;
                    let hdist = (br_read(src, br, 5) as i64) + 1;
                    let hclen = (br_read(src, br, 4) as i64) + 4;
                    if br.bad || hlit > 286 || hdist > 32 { return false; }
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
                            if idx + rep > total { return false; }
                            for _ in rep { all_lens[idx] = prev; idx += 1; }
                        } else if sym == 17 {
                            let rep = (br_read(src, br, 3) as i64) + 3;
                            idx += rep;
                        } else {
                            let rep = (br_read(src, br, 7) as i64) + 11;
                            idx += rep;
                        }
                    }
                    if idx != total || all_lens[256] == 0 { return false; }
                    for i in hlit { llens[i] = all_lens[i]; }
                    for i in hdist { dlens[i] = all_lens[hlit + i]; }
                    if !huff_build(llens, hlit, stream.literals) || !huff_build(dlens, hdist, stream.distances) { return false; }
                }
                stream.coded = true;
            } else { return false; }
        }
        if stream.coded {
            loop {
                // One symbol consumes at most 48 bits including a length
                // and distance. Suspend only at a complete symbol.
                if (!last && src.len-br.pos < 8) || (flush_at > 0 && out.len >= flush_at) {
                    stream.reader = br;
                    return !br.bad;
                }
                const if WEB_GUEST {
                    if out.len >= checkpoint { asset_checkpoint(); checkpoint = out.len+32768; }
                }
                let sym = huff_decode(src, br, stream.literals);
                if sym < 0 { return false; }
                if sym < 256 {
                    if out.len >= expected { return false; }
                    out.push(sym as! u8);
                } else if sym == 256 {
                    break;
                } else {
                    let li = sym - 257;
                    if li < 0 || li >= 29 { return false; }
                    let length = LEN_BASE[li] + (br_read(src, br, LEN_EX[li]) as i64);
                    let di = huff_decode(src, br, stream.distances);
                    if di < 0 || di >= 30 { return false; }
                    let dist = DIST_BASE[di] + (br_read(src, br, DIST_EX[di]) as i64);
                    if br.bad || dist > out.len || length > expected - out.len { return false; }
                    for _ in length {
                        let b = out[out.len - dist];
                        out.push(b);
                    }
                }
            }
            stream.coded = false;
        }
        stream.done = stream.final;
    }
    stream.reader = br;
    return !br.bad && (!stream.done || (last && br.pos == src.len));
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

// Image samples are big-endian and may share a byte within a pass.
fn png_sample(row: const u8[:], sample: i64, bits: i64) -> i64 {
    if bits == 8 { return row[sample] as i64; }
    if bits == 16 { return (row[sample * 2] as i64) * 256 + (row[sample * 2 + 1] as i64); }
    let start = sample * bits;
    return ((row[start / 8] as i64) >> ((8 - start % 8 - bits) as! u64)) & ((1 << (bits as! u64)) - 1);
}

struct PngPass {
    x: i64, y: i64, dx: i64, dy: i64,
    width: i64 = 0, rows: i64 = 0, stride: i64 = 0,
}

// Prediction is independent for each pass. Recover samples in place so
// the previous scanline stays available without allocating two extra rows.
fn png_predict(raw: u8[:], at: i64, stride: i64, y: i64, bpp: i64) -> bool {
    let filter = raw[at-1];
    if filter == 0 { return true; }
    if filter > 4 { return false; }
    for i in stride {
        let pos = at+i;
        let a = if i >= bpp { raw[pos-bpp] as i64 } else { 0 };
        let b = if y > 0 { raw[pos-stride-1] as i64 } else { 0 };
        let c = if y > 0 && i >= bpp { raw[pos-stride-1-bpp] as i64 } else { 0 };
        var prediction = a;
        if filter == 2 { prediction = b; }
        else if filter == 3 { prediction = (a+b)/2; }
        else if filter == 4 { prediction = paeth(a,b,c); }
        raw[pos] = ((raw[pos] as i64)+prediction) as! u8;
    }
    return true;
}

// Decodes grayscale, indexed, RGB and alpha images into RGBA8.
fn png_decode_rgba(bytes: const u8[:], rgba_out: u8[>..]&) -> i64, i64, bool {
    rgba_out.clear();
    if bytes.len < 33 || png_read_be32(bytes,0) != 0x89504e47 || png_read_be32(bytes,4) != 0x0d0a1a0a {
        return 0, 0, false;
    }
    var width: i64 = 0;
    var height: i64 = 0;
    var interlaced = false;
    var ctype: u8 = 0;
    var bits: i64 = 0;
    var channels: i64 = 0;
    var palette: u8[>..] = [];
    var trans: u8[>..] = [];
    var ended = false;
    var idat: u8[>..] = [];
    var pos: i64 = 8;
    while pos + 12 <= bytes.len {
        let clen = png_read_be32(bytes, pos) as i64;
        let t0 = bytes[pos + 4]; let t1 = bytes[pos + 5]; let t2 = bytes[pos + 6]; let t3 = bytes[pos + 7];
        pos += 8;
        if pos + clen + 4 > bytes.len || crc32_update(0,bytes[pos-4..pos+clen]) != png_read_be32(bytes,pos+clen) {
            return 0, 0, false;
        }
        if t0 == 'I' && t1 == 'H' && t2 == 'D' && t3 == 'R' && clen == 13 && pos == 16 {
            width = png_read_be32(bytes, pos) as i64;
            height = png_read_be32(bytes, pos + 4) as i64;
            bits = bytes[pos + 8] as i64;
            ctype = bytes[pos + 9];
            if bits != 1 && bits != 2 && bits != 4 && bits != 8 && bits != 16 { return 0, 0, false; }
            if ctype == 0 || (ctype == 3 && bits <= 8) { channels = 1; }
            else if ctype == 2 && bits >= 8 { channels = 3; }
            else if ctype == 4 && bits >= 8 { channels = 2; }
            else if ctype == 6 && bits >= 8 { channels = 4; }
            else { return 0, 0, false; }
            if bytes[pos+10] != 0 || bytes[pos+11] != 0 || bytes[pos+12] > 1 { return 0, 0, false; }
            interlaced = bytes[pos+12] == 1;
        } else if bytes[pos-4..pos] == "PLTE" && clen <= 768 && clen % 3 == 0 {
            palette.append(bytes[pos..pos+clen]);
        } else if bytes[pos-4..pos] == "tRNS" && clen <= 256 {
            trans.append(bytes[pos..pos+clen]);
        } else if t0 == 'I' && t1 == 'D' && t2 == 'A' && t3 == 'T' {
            idat.append(bytes[pos..pos + clen]);
        } else if t0 == 'I' && t1 == 'E' && t2 == 'N' && t3 == 'D' {
            ended = clen == 0;
            break;
        } else if (t0 & 32) == 0 {
            return 0, 0, false;
        }
        pos += clen + 4;
    }
    if !ended || width <= 0 || height <= 0 || width > 16384 || height > 16384 || idat.len == 0 { return 0, 0, false; }
    var raw: u8[>..] = [];
    let bpp = (channels * bits + 7) / 8;
    // Adam7 uses the first seven grids. The last grid describes ordinary
    // scanlines, so both layouts share filtering, palette and tRNS logic.
    var grids: PngPass[8] = [
        PngPass {0,0,8,8}, PngPass {4,0,8,8}, PngPass {0,4,4,8}, PngPass {2,0,4,4},
        PngPass {0,2,2,4}, PngPass {1,0,2,2}, PngPass {0,1,1,2}, PngPass {0,0,1,1},
    ];
    let first = if interlaced { 0 } else { 7 };
    let end = if interlaced { 7 } else { 8 };
    var size: i64 = 0;
    for i in first..end {
        let grid = grids[i];
        if grid.x >= width || grid.y >= height { continue; }
        grids[i].width = (width-grid.x+grid.dx-1)/grid.dx;
        grids[i].rows = (height-grid.y+grid.dy-1)/grid.dy;
        grids[i].stride = (grids[i].width*channels*bits+7)/8;
        size += grids[i].rows*(grids[i].stride+1);
    }
    if !zlib_inflate(idat,size,raw) { return 0,0,false; }
    let maximum: i64 = (1 << (bits as! u64)) - 1;
    rgba_out.resize(width*height*4,0);
    var rpos: i64 = 0;
    for pass in grids[first..end] {
        for y in pass.rows {
            rpos += 1;
            if !png_predict(raw,rpos,pass.stride,y,bpp) { return 0,0,false; }
            let cur = raw[rpos..rpos+pass.stride];
            rpos += pass.stride;
            let output_row = (pass.y+y*pass.dy)*width;
            if ctype == 6 && bits == 8 && pass.dx == 1 {
                copy_from(rgba_out[output_row*4..output_row*4+pass.stride],cur);
                continue;
            }
            for x in pass.width {
                let dest = (output_row+pass.x+x*pass.dx)*4;
                let off = x * channels;
                let r = png_sample(cur, off, bits);
                if ctype == 3 {
                    if r * 3 + 3 > palette.len { return 0, 0, false; }
                    for j in 3 { rgba_out[dest+j] = palette[r*3+j]; }
                    rgba_out[dest+3] = if r < trans.len { trans[r] } else { 255 };
                    continue;
                }
                let g = if channels < 3 { r } else { png_sample(cur, off+1, bits) };
                let b = if channels < 3 { r } else { png_sample(cur, off+2, bits) };
                var a = maximum;
                if channels == 2 || channels == 4 { a = png_sample(cur, off+channels-1, bits); }
                else if ctype == 0 && trans.len == 2 && png_sample(trans,0,16) == r { a = 0; }
                else if ctype == 2 && trans.len == 6 && png_sample(trans,0,16) == r &&
                        png_sample(trans,1,16) == g && png_sample(trans,2,16) == b { a = 0; }
                rgba_out[dest+0] = ((r*255 + maximum/2) / maximum) as! u8;
                rgba_out[dest+1] = ((g*255 + maximum/2) / maximum) as! u8;
                rgba_out[dest+2] = ((b*255 + maximum/2) / maximum) as! u8;
                rgba_out[dest+3] = ((a*255 + maximum/2) / maximum) as! u8;
            }
        }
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
