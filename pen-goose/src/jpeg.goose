// Eight-bit sequential and progressive Huffman JPEG. Keep each component's
// quantized blocks in scan order until the last refinement, then transform
// the planes once. No native codecs are required in either player.
import std;

const JPEG_ORDER: i64[64] = [
     0, 1, 8,16, 9, 2, 3,10, 17,24,32,25,18,11, 4, 5,
    12,19,26,33,40,48,41,34, 27,20,13, 6, 7,14,21,28,
    35,42,49,56,57,50,43,36, 29,22,15,23,30,37,44,51,
    58,59,52,45,38,31,39,46, 53,60,61,54,47,55,62,63,
];

struct JpegHuffman {
    ready: bool = false,
    fast: u16[512] = [0; 512],
    limit: i64[17] = [0; 17],
    delta: i64[17] = [0; 17],
    symbols: u8[256] = [0; 256],
}

struct JpegPlane {
    id: u8 = 0,
    h: i64 = 0,
    v: i64 = 0,
    table: i64 = 0,
    columns: i64 = 0,
    rows: i64 = 0,
    start: i64 = 0,
}

struct JpegFrame {
    width: i64 = 0,
    height: i64 = 0,
    h: i64 = 1,
    v: i64 = 1,
    columns: i64 = 0,
    rows: i64 = 0,
    count: i64 = 0,
    planes: JpegPlane[4] = [JpegPlane {}; 4],
    progressive: bool = false,
    adobe: i64 = -1,
    restart: i64 = 0,
    low: i64[256] = [-1; 256],
    quant: i32[256] = [0; 256],
    huffman: JpegHuffman[8] = [JpegHuffman {}; 8],
}

fn jpeg_u16(src: const u8[:], at: i64) -> i64 {
    return (src[at] as i64)*256+(src[at+1] as i64);
}

fn jpeg_frame(f: JpegFrame&, header: const u8[:], marker: u8, max_pixels: i64) -> i64 {
    if f.count != 0 || header.len < 6 || header[0] != 8 { return 0; }
    f.progressive = marker == 0xc2;
    f.height = jpeg_u16(header,1);
    f.width = jpeg_u16(header,3);
    f.count = header[5] as i64;
    if f.width*f.height == 0 || f.width*f.height > max_pixels { return 0; }
    if (f.count != 1 && f.count != 3 && f.count != 4) || header.len != 6+3*f.count { return 0; }
    var samples: i64 = 0;
    for i in f.count {
        let at = 6+3*i;
        var p = JpegPlane {id: header[at], table: header[at+2] as i64};
        for j in i { if f.planes[j].id == p.id { return 0; } }
        p.h = (header[at+1] >> 4) as i64;
        p.v = (header[at+1] & 15) as i64;
        if p.h < 1 || p.h > 4 || p.v < 1 || p.v > 4 || p.table > 3 { return 0; }
        if f.count == 1 { p.h = 1; p.v = 1; }
        f.h = max(f.h,p.h);
        f.v = max(f.v,p.v);
        samples += p.h*p.v;
        f.planes[i] = p;
    }
    if samples > 10 { return 0; }
    f.columns = (f.width+8*f.h-1)/(8*f.h);
    f.rows = (f.height+8*f.v-1)/(8*f.v);
    var size: i64 = 0;
    for i in f.count {
        if f.h % f.planes[i].h != 0 || f.v % f.planes[i].v != 0 { return 0; }
        f.planes[i].start = size;
        f.planes[i].columns = f.columns*f.planes[i].h;
        f.planes[i].rows = f.rows*f.planes[i].v;
        size += f.planes[i].columns*f.planes[i].rows*64;
    }
    if size > 128*1024*1024 { return 0; }
    return size;
}

fn jpeg_quant(f: JpegFrame&, data: const u8[:]) -> bool {
    var at: i64 = 0;
    while at < data.len {
        let n = 1+((data[at] >> 4) as i64);
        let id = (data[at] & 15) as i64;
        at += 1;
        if id > 3 || n > 2 || at+64*n > data.len { return false; }
        for i in 64 {
            let value = if n == 1 { data[at] as i64 } else { jpeg_u16(data,at) };
            if value == 0 { return false; }
            f.quant[id*64+i] = value as! i32;
            at += n;
        }
    }
    return at > 0;
}

fn jpeg_tables(f: JpegFrame&, data: const u8[:]) -> bool {
    var at: i64 = 0;
    while at < data.len {
        if at+17 > data.len { return false; }
        let kind = data[at] >> 4;
        let id = data[at] & 15;
        if id > 3 || kind > 1 { return false; }
        var table = JpegHuffman {};
        var first: i64 = 0;
        var count: i64 = 0;
        for len in 1..17 {
            let n = data[at+len] as i64;
            if first+n >= 1 << (len as! u64) || count+n > 256 || at+17+count+n > data.len { return false; }
            table.limit[len] = first+n;
            table.delta[len] = count-first;
            for k in n {
                let sym = data[at+17+count+k];
                table.symbols[count+k] = sym;
                if len <= 9 {
                    let repeats: i64 = 1 << ((9-len) as! u64);
                    let pos = (first+k)*repeats;
                    for j in repeats { table.fast[pos+j] = ((len << 8)+(sym as i64)) as! u16; }
                }
            }
            first = (first+n)*2;
            count += n;
        }
        if count == 0 { return false; }
        table.ready = true;
        f.huffman[(kind as i64)*4+(id as i64)] = table;
        at += 17+count;
    }
    return at > 0;
}

struct JpegBits {
    pos: i64,
    value: u64 = 0,
    bits: i64 = 0,
    bad: bool = false,
}

fn jpeg_fill(raw: const u8[:], b: JpegBits&) {
    // Stuffed FF 00 contributes one byte. Leave a real marker unread
    // even if the last symbol needs fewer than nine bits of lookahead.
    while b.bits <= 48 && b.pos < raw.len {
        let v = raw[b.pos];
        if v == 255 {
            if b.pos+1 >= raw.len || raw[b.pos+1] != 0 { break; }
            b.pos += 1;
        }
        b.value = (b.value << 8) | (v as u64);
        b.bits += 8;
        b.pos += 1;
    }
}

fn jpeg_bits(raw: const u8[:], b: JpegBits&, n: i64) -> i64 {
    if b.bits < n {
        jpeg_fill(raw,b);
        if b.bits < n { b.bad = true; return 0; }
    }
    b.bits -= n;
    return ((b.value >> (b.bits as! u64)) & (((1 as u64) << (n as! u64))-1)) as! i64;
}

fn jpeg_signed(raw: const u8[:], b: JpegBits&, n: i64) -> i64 {
    if n == 0 { return 0; }
    let val = jpeg_bits(raw,b,n);
    let extent: i64 = 1 << (n as! u64);
    return if val*2 < extent { val+1-extent } else { val };
}

fn jpeg_code(raw: const u8[:], b: JpegBits&, table: const JpegHuffman&) -> i64 {
    if b.bits < 16 { jpeg_fill(raw,b); }
    var code: i64 = 0;
    var len: i64 = 1;
    if b.bits >= 9 {
        code = ((b.value >> ((b.bits-9) as! u64)) & 511) as! i64;
        let packed = table.fast[code];
        if packed != 0 {
            b.bits -= (packed >> 8) as i64;
            return (packed & 255) as i64;
        }
        b.bits -= 9;
        len = 10;
    }
    while len <= 16 && b.bits > 0 {
        b.bits -= 1;
        code = code*2+(((b.value >> (b.bits as! u64)) & 1) as! i64);
        if code < table.limit[len] { return table.symbols[code+table.delta[len]] as i64; }
        len += 1;
    }
    b.bad = true;
    return 0;
}

struct JpegScan {
    count: i64,
    first: i64,
    last: i64,
    high: i64,
    low: i64,
    component: i64[4] = [0; 4],
    dc: i64[4] = [0; 4],
    ac: i64[4] = [0; 4],
    predictor: i64[4] = [0; 4],
    eob: i64 = 0,
}

fn jpeg_ac(raw: const u8[:], bits: JpegBits&, tree: const JpegHuffman&, scan: JpegScan&, coeffs: i16[:]) -> bool {
    if scan.eob > 0 { scan.eob -= 1; return true; }
    var k = max(1,scan.first);
    while k <= scan.last {
        let symbol = jpeg_code(raw,bits,tree);
        let run = symbol >> 4;
        let size = symbol & 15;
        if size == 0 {
            if run == 15 { k += 16; continue; }
            if run != 0 && scan.first == 0 { return false; }
            scan.eob = (1 << (run as! u64))-1+jpeg_bits(raw,bits,run);
            return !bits.bad;
        }
        k += run;
        if size > 10 || k > scan.last { return false; }
        coeffs[k] = (jpeg_signed(raw,bits,size) << (scan.low as! u64)) as! i16;
        k += 1;
    }
    return k == scan.last+1 && !bits.bad;
}

// Refinement runs count only coefficients that are still zero. Existing
// coefficients each consume one bit, including during an end-of-band run.
fn jpeg_refine(raw: const u8[:], bits: JpegBits&, tree: const JpegHuffman&, s: JpegScan&, coeffs: i16[:]) -> bool {
    let step: i64 = 1 << (s.low as! u64);
    var k = s.first;
    while k <= s.last {
        var zeros: i64 = 0;
        var extra: i64 = 0;
        if s.eob == 0 {
            let code = jpeg_code(raw,bits,tree);
            zeros = code >> 4;
            if (code & 15) == 1 {
                extra = if jpeg_bits(raw,bits,1) != 0 { step } else { -step };
            } else if (code & 15) != 0 { return false; }
            else if zeros < 15 {
                s.eob = (1 << (zeros as! u64))+jpeg_bits(raw,bits,zeros);
            }
        }
        var placed = false;
        while k <= s.last {
            let value = coeffs[k] as i64;
            if value != 0 {
                if jpeg_bits(raw,bits,1) != 0 {
                    coeffs[k] = if value < 0 { (value-step) as! i16 } else { (value+step) as! i16 };
                }
            } else if s.eob == 0 {
                if zeros == 0 {
                    coeffs[k] = extra as! i16;
                    placed = true;
                    k += 1;
                    break;
                }
                zeros -= 1;
            }
            k += 1;
        }
        if s.eob > 0 { s.eob -= 1; break; }
        if !placed { return false; }
    }
    return !bits.bad;
}

fn jpeg_block(raw: const u8[:], bits: JpegBits&, f: const JpegFrame&, s: JpegScan&, i: i64, coeffs: i16[:]) -> bool {
    if s.first == 0 {
        if s.high != 0 {
            coeffs[0] = ((coeffs[0] as i64) | (jpeg_bits(raw,bits,1) << (s.low as! u64))) as! i16;
        } else {
            let n = jpeg_code(raw,bits,f.huffman[s.dc[i]]);
            if n > 11 { return false; }
            s.predictor[i] += jpeg_signed(raw,bits,n);
            coeffs[0] = (s.predictor[i] << (s.low as! u64)) as! i16;
        }
        if s.last == 0 { return !bits.bad; }
    }
    let ac = s.ac[i];
    if s.high == 0 { return jpeg_ac(raw,bits,f.huffman[ac],s,coeffs); }
    return jpeg_refine(raw,bits,f.huffman[ac],s,coeffs);
}

fn jpeg_scan(raw: const u8[:], header: const u8[:], start: i64, f: JpegFrame&, coeff: i16[:]) -> i64 {
    if header.len < 6 { return 0; }
    let count = header[0] as i64;
    let end = 1+2*count;
    if count < 1 || count > f.count || header.len != end+3 { return 0; }
    var s = JpegScan {count: count, first: header[end] as i64, last: header[end+1] as i64,
                      high: (header[end+2] >> 4) as i64, low: (header[end+2] & 15) as i64};
    if f.progressive {
        if s.first > s.last || s.last > 63 || s.low > 13 || (s.high != 0 && s.high != s.low+1) { return 0; }
        if (s.first == 0 && s.last != 0) || (s.first != 0 && count != 1) { return 0; }
    } else if s.first != 0 || s.last != 63 || s.low != 0 || s.high != 0 { return 0; }

    for i in count {
        var index: i64 = -1;
        for j in f.count { if f.planes[j].id == header[1+i*2] { index = j; } }
        if index < 0 || f.quant[f.planes[index].table*64] == 0 { return 0; }
        s.component[i] = index;
        s.dc[i] = (header[2+i*2] >> 4) as i64;
        s.ac[i] = 4+((header[2+i*2] & 15) as i64);
        if s.dc[i] >= 4 || s.ac[i] >= 8 { return 0; }
        if s.first == 0 && s.high == 0 && !f.huffman[s.dc[i]].ready { return 0; }
        if s.last != 0 && !f.huffman[s.ac[i]].ready { return 0; }
        if s.first != 0 && f.low[index*64] < 0 { return 0; }
        for k in s.first..s.last+1 {
            let prev = f.low[index*64+k];
            if (s.high == 0 && prev != -1) || (s.high != 0 && prev != s.high) { return 0; }
            f.low[index*64+k] = s.low;
        }
    }

    var cols = f.columns;
    var rows = f.rows;
    if count == 1 {
        let p = f.planes[s.component[0]];
        cols = (f.width*p.h+8*f.h-1)/(8*f.h);
        rows = (f.height*p.v+8*f.v-1)/(8*f.v);
    }
    var bits = JpegBits {pos: start};
    var rst: i64 = 0;
    var units: i64 = 0;
    for y in rows {
        for x in cols {
            if f.restart > 0 && units == f.restart {
                if bits.bits > 7 || s.eob != 0 || bits.pos >= raw.len || raw[bits.pos] != 255 { return 0; }
                while bits.pos < raw.len && raw[bits.pos] == 255 { bits.pos += 1; }
                if bits.pos >= raw.len || (raw[bits.pos] as i64) != 0xd0+rst { return 0; }
                rst = (rst+1)&7;
                bits.pos += 1;
                bits.bits = 0;
                for i in count { s.predictor[i] = 0; }
                units = 0;
            }
            for i in count {
                let p = f.planes[s.component[i]];
                let h = if count == 1 { 1 } else { p.h };
                let v = if count == 1 { 1 } else { p.v };
                for dy in v {
                    var offset = p.start+((y*v+dy)*p.columns+x*h)*64;
                    for _ in h {
                        if !jpeg_block(raw,bits,f,s,i,coeff[offset..offset+64]) { return 0; }
                        offset += 64;
                    }
                }
            }
            units += 1;
        }
    }
    if bits.bits > 7 || s.eob != 0 { return 0; }
    return bits.pos;
}

// A separable 8-point inverse DCT, split into symmetric and antisymmetric
// terms. The basis uses Pen's 12-bit fixed point rounding. Transpose each
// pass on write, leaving the second pass in ordinary raster order.
fn jpeg_transform(src: const i32[:], dest: i32[:], bias: i32, shift: u32) {
    for x in 8 {
        let a = src[x+8];
        let b = src[x+24];
        let c = src[x+40];
        let d = src[x+56];
        let t0 = ((src[x]+src[x+32]) << 12)+bias;
        let t1 = ((src[x]-src[x+32]) << 12)+bias;
        let t2 = 5352*src[x+16]+2217*src[x+48];
        let t3 = 2217*src[x+16]-5350*src[x+48];
        let u0 = 5683*a+4816*b+3219*c+1131*d;
        let u1 = 4816*a-1129*b-5681*c-3218*d;
        let u2 = 3219*a-5681*b+1132*c+4816*d;
        let u3 = 1131*a-3218*b+4816*c-5680*d;
        dest[x*8]   = (t0+t2+u0) >> shift;
        dest[x*8+1] = (t1+t3+u1) >> shift;
        dest[x*8+2] = (t1-t3+u2) >> shift;
        dest[x*8+3] = (t0-t2+u3) >> shift;
        dest[x*8+4] = (t0-t2-u3) >> shift;
        dest[x*8+5] = (t1-t3-u2) >> shift;
        dest[x*8+6] = (t1+t3-u1) >> shift;
        dest[x*8+7] = (t0+t2-u0) >> shift;
    }
}

fn jpeg_byte(value: i32) -> u8 {
    if value < 0 { return 0; }
    if value > 255 { return 255; }
    return value as! u8;
}

fn jpeg_idct(p: JpegPlane, coeff: const i16[:], quant: const i32[:], plane: u8[:]) {
    var values: i32[64] = [0; 64];
    var scratch: i32[64] = [0; 64];
    let stride = p.columns*8;
    var at = p.start;
    for y in p.rows {
        for x in p.columns {
            let pos = p.start+y*8*stride+x*8;
            var ac: i32 = 0;
            for k in 64 {
                let v = (coeff[at+k] as i32)*quant[k];
                values[JPEG_ORDER[k]] = v;
                if k > 0 { ac = ac | v; }
            }
            if ac == 0 {
                let intensity = jpeg_byte((values[0]+1028) >> 3);
                for dy in 8 { for dx in 8 { plane[pos+dy*stride+dx] = intensity; } }
            } else {
                jpeg_transform(values,scratch,512,10);
                jpeg_transform(scratch,values,16843264,17);
                for dy in 8 { for dx in 8 { plane[pos+dy*stride+dx] = jpeg_byte(values[dy*8+dx]); } }
            }
            at += 64;
        }
    }
}

fn jpeg_blend(near: u8, far: u8) -> u8 {
    return (((near as i32)*3+(far as i32)+2) >> 2) as! u8;
}

// Linear, centre-sited interpolation of chroma. Round the vertical
// interpolation before the horizontal one, including at the frame edges.
fn jpeg_row(plane: const u8[:], p: JpegPlane, y: i64, h: i64, v: i64, scratch: u8[:], out: u8[:]) {
    let stride = p.columns*8;
    let row = p.start+(y/v)*stride;
    if h == 1 && v == 1 {
        for i in out.len { out[i] = plane[row+i]; }
        return;
    }
    if v == 2 {
        let other = p.start+min(p.rows*8-1,max(0,y/2+2*(y&1)-1))*stride;
        for i in stride { scratch[i] = jpeg_blend(plane[row+i],plane[other+i]); }
    } else {
        for i in stride { scratch[i] = plane[row+i]; }
    }
    if h == 2 {
        for i in out.len {
            let idx = i/2;
            let other = min(stride-1,max(0,idx+2*(i&1)-1));
            out[i] = jpeg_blend(scratch[idx],scratch[other]);
        }
    } else {
        for i in out.len { out[i] = scratch[i/h]; }
    }
}

fn jpeg_ink(c: u8, k: u8) -> u8 {
    let product = (c as i32)*(k as i32)+128;
    return ((product+(product >> 8)) >> 8) as! u8;
}

fn jpeg_pixels(f: const JpegFrame&, coeff: const i16[:], rgba: u8[>..]&) {
    var plane: u8[>..] = [];
    plane.resize(coeff.len,0);
    for j in f.count {
        let p = f.planes[j];
        jpeg_idct(p,coeff,f.quant[p.table*64..p.table*64+64],plane);
    }
    let width = f.width;
    var scratch: u8[>..] = [];
    scratch.resize(f.columns*f.h*8,0);
    var row: u8[>..] = [];
    row.resize(4*width,0);
    let convert = (f.count == 3 && f.adobe != 0) || (f.count == 4 && f.adobe == 2);
    rgba.resize(width*f.height*4,255);
    for y in f.height {
        for j in f.count {
            let p = f.planes[j];
            jpeg_row(plane,p,y,f.h/p.h,f.v/p.v,scratch,row[j*width..(j+1)*width]);
        }
        for x in width {
            let dst = (y*width+x)*4;
            var r = row[x];
            var g = row[width+x];
            var b = row[2*width+x];
            if f.count == 1 {
                g = r;
                b = r;
            } else if convert {
                let luminance = (r as i32)*16384+8191;
                let cb = (g as i32)-128;
                let cr = (b as i32)-128;
                r = jpeg_byte((luminance+22970*cr) >> 14);
                g = jpeg_byte((luminance-11700*cr-5638*cb) >> 14);
                b = jpeg_byte((luminance+29032*cb) >> 14);
            }
            if f.count == 4 {
                if convert { r = 255-r; g = 255-g; b = 255-b; }
                let k = row[3*width+x];
                r = jpeg_ink(r,k);
                g = jpeg_ink(g,k);
                b = jpeg_ink(b,k);
            }
            rgba[dst] = r;
            rgba[dst+1] = g;
            rgba[dst+2] = b;
            rgba[dst+3] = 255;
        }
    }
}

fn is_jpeg(raw: const u8[:]) -> bool {
    return raw.len >= 3 && raw[0] == 255 && raw[1] == 216 && raw[2] == 255;
}

fn jpeg_decode(raw: const u8[:], rgba: u8[>..]&, max_pixels: i64, dimensions_only: bool) -> i64, i64, bool {
    if !is_jpeg(raw) { return 0,0,false; }
    var f = JpegFrame {};
    var coeff: i16[>..] = [];
    var at: i64 = 2;
    var scans: i64 = 0;
    while at < raw.len && raw[at] == 255 {
        while at < raw.len && raw[at] == 255 { at += 1; }
        if at >= raw.len { break; }
        let marker = raw[at];
        at += 1;
        if marker == 0xd9 {
            if scans == 0 { break; }
            for i in f.count { if f.low[i*64] < 0 { return 0,0,false; } }
            jpeg_pixels(f,coeff,rgba);
            return f.width,f.height,true;
        }
        if at+2 > raw.len { break; }
        let n = jpeg_u16(raw,at);
        if n < 2 || at+n > raw.len { break; }
        let segment = raw[at+2..at+n];
        at += n;
        if marker >= 0xc0 && marker <= 0xc2 {
            let size = jpeg_frame(f,segment,marker,max_pixels);
            if size <= 0 { break; }
            if dimensions_only { return f.width,f.height,true; }
            coeff.resize(size,0);
        } else if marker == 0xc4 {
            if !jpeg_tables(f,segment) { break; }
        } else if marker == 0xdb {
            if !jpeg_quant(f,segment) { break; }
        } else if marker == 0xdd {
            if segment.len != 2 { break; }
            f.restart = jpeg_u16(segment,0);
        } else if marker == 0xda {
            scans += 1;
            if scans > 256 { break; }
            at = jpeg_scan(raw,segment,at,f,coeff);
            if at == 0 { break; }
        } else if marker == 0xee && segment.len >= 12 && segment[..5] == "Adobe" {
            f.adobe = segment[11] as i64;
        } else if marker != 0xfe && (marker < 0xe0 || marker > 0xef) {
            break;
        }
    }
    return 0,0,false;
}
