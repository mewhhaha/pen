// The pixel store keeps texels or compressed blocks in upload order. GTEX
// and KTX2 carry their own levels. Byte offsets survive store growth.
import binary;
import png;
import jpeg;
import texture_recipe;
import texture_formats;
import math_ext;

struct TextureInfo {
    width: i64 = 0,
    height: i64 = 0,
    channels: i64 = 0,
    compression: u32 = 0,
    srgb: bool = false,
    levels: i64 = 0,
    generate_mips: bool = false,
    offsets: i64[15] = [0; 15],
    attempted: bool = false,
}

fn mip_size(n: i64, level: i64) -> i64 {
    let v = n >> (level as! u64);
    return if v < 1 { 1 } else { v };
}

fn mip_count(w: i64, h: i64) -> i64 {
    var size = if w > h { w } else { h };
    var count: i64 = 1;
    while size > 1 { size /= 2; count += 1; }
    return count;
}

fn is_ktx2(raw: const u8[:]) -> bool {
    let magic: u8[12] = [0xab,'K','T','X',' ','2','0',0xbb,13,10,26,10];
    return raw.len >= 12 && raw[..12] == magic;
}

// The index is in resolution order, independent of where the levels appear
// in the file. Decode in the same order as GTEX, down to level zero last.
fn read_ktx2(raw: const u8[:], pixels: u8[>..]&, tex: TextureInfo&, families: u32) -> bool {
    if raw.len < 80 { return false; }
    let format = binary::u32le(raw,12);
    let family = ktx_family(format);
    if binary::u32le(raw,16) != 1 { return false; }
    if family == 0 {
        if format != 37 && format != 43 { return false; }
    } else if (family & families) == 0 { return false; }
    let w = binary::u32le(raw,20) as i64;
    let h = binary::u32le(raw,24) as i64;
    if w < 1 || h < 1 || w > 16384 || h > 16384 { return false; }
    if binary::u32le(raw,28) != 0 || binary::u32le(raw,32) > 1 || binary::u32le(raw,36) != 1 { return false; }
    let levels = binary::u32le(raw,40) as i64;
    let scheme = binary::u32le(raw,44);
    if levels < 1 || levels > mip_count(w,h) || raw.len < 80+levels*24 || (scheme != 0 && scheme != 3) { return false; }
    var decoded: u8[>..] = [];
    for i in levels {
        let level = levels-1-i;
        let pos = 80+level*24;
        let offset = binary::u64le(raw,pos);
        let length = binary::u64le(raw,pos+8);
        let width = mip_size(w,level);
        let height = mip_size(h,level);
        let size = if family == 0 { width*height*4 } else { ((width+3)/4)*((height+3)/4)*16 };
        if size > 256*1024*1024 || binary::u64le(raw,pos+16) != size as! u64 { return false; }
        if offset > raw.len as! u64 || length > (raw.len as! u64)-offset { return false; }
        let stored = raw[(offset as! i64)..(offset+length) as! i64];
        tex.offsets[level] = pixels.len;
        if scheme == 3 {
            if stored.len > size+1024+size/64 || !zlib_inflate(stored,size,decoded) { return false; }
            pixels.append(decoded);
        } else {
            if stored.len != size { return false; }
            pixels.append(stored);
        }
    }
    tex.width = w;
    tex.height = h;
    tex.channels = 4;
    tex.compression = family;
    tex.srgb = format == 43 || format == 146 || format == 152 || format == 158;
    tex.levels = levels;
    return true;
}

// Call only after checking the fixed 16-byte header.
fn gtex_dimensions(raw: const u8[:]) -> i64, i64, i64 {
    return binary::u32le(raw,8) as i64,binary::u32le(raw,12) as i64,raw[7] as i64;
}

fn read_gtex(raw: const u8[:], pixels: u8[>..]&, tex: TextureInfo&) -> bool {
    if raw.len < 16 || (raw[4] != 2 && raw[4] != 3) { return false; }
    let channels = raw[5] as i64;
    let kind = raw[6];
    let w,h,levels = gtex_dimensions(raw);
    if w < 1 || h < 1 || w > 16384 || h > 16384 || kind > 5 { return false; }
    if channels != 1 && channels != 2 && channels != 4 { return false; }
    if (kind == 1 || kind == 2) && channels != 4 { return false; }
    let count = if kind == 0 || kind == 5 { 1 } else { mip_count(w,h) };
    if levels != count { return false; }

    if raw[4] == 3 {
        var offset = pixels.len;
        if !generate_texture(raw[16..],w,h,kind,channels,pixels) { return false; }
        for i in levels {
            let level = levels-1-i;
            tex.offsets[level] = offset;
            offset += mip_size(w,level)*mip_size(h,level)*channels;
        }
    } else {
        var pos: i64 = 16;
        var level_bytes: u8[>..] = [];
        for i in levels {
            let level = levels - i - 1;
            let length = mip_size(w,level) * mip_size(h,level) * channels;
            if pos + 4 > raw.len { return false; }
            let size = binary::u32le(raw,pos) as i64;
            pos += 4;
            if size > length + 1024 + length/64 || pos + size > raw.len { return false; }
            if !zlib_inflate(raw[pos..pos+size],length,level_bytes) { return false; }
            tex.offsets[level] = pixels.len;
            pixels.append(level_bytes);
            pos += size;
        }
        if pos != raw.len { return false; }
    }
    tex.width = w;
    tex.height = h;
    tex.channels = channels;
    tex.srgb = channels == 4 && kind < 3;
    tex.levels = levels;
    return true;
}

fn decode_image(raw: const u8[:], rgba: u8[>..]&) -> i64, i64, bool {
    if is_jpeg(raw) { return jpeg_decode(raw,rgba,64*1024*1024,false); }
    return png_decode_rgba(raw,rgba);
}

fn load_texture(raw: const u8[:], pixels: u8[>..]&, families: u32) -> TextureInfo {
    var tex = TextureInfo { attempted: true };
    let start = pixels.len;
    if is_ktx2(raw) {
        if !read_ktx2(raw,pixels,tex,families) { pixels.resize(start,0); }
    } else if raw.len >= 4 && raw[..4] == "GTEX" {
        if !read_gtex(raw,pixels,tex) { pixels.resize(start,0); }
    } else {
        var rgba: u8[>..] = [];
        let w,h,ok = decode_image(raw,rgba);
        if ok {
            tex.width = w;
            tex.height = h;
            tex.channels = 4;
            tex.srgb = true;
            tex.levels = 1;
            tex.generate_mips = true;
            tex.offsets[0] = pixels.len;
            pixels.append(rgba);
        }
    }
    return tex;
}

// Compressed rows contain 16-byte 4x4 blocks. Copies use the physical
// extent even for levels smaller than one block.
fn texel_layout(tex: const TextureInfo&, level: i64) -> i64, i64, i64, i64 {
    let side: i64 = if tex.compression == 0 { 1 } else { 4 };
    let w = (mip_size(tex.width,level)+side-1)/side*side;
    let h = (mip_size(tex.height,level)+side-1)/side;
    return side,w,h,w*tex.channels;
}
