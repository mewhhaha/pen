// The pixel store keeps channels in the same format as the GPU. GTEX v2
// supplies the complete mip chain, smallest first. Offsets survive growth.
import binary;
import png;
import math_ext;

struct TextureInfo {
    width: i64 = 0,
    height: i64 = 0,
    channels: i64 = 0,
    srgb: bool = false,
    levels: i64 = 0,
    offsets: i64[15] = [0; 15],
    attempted: bool = false,
}

fn mip_size(n: i64, level: i64) -> i64 {
    let v = n >> (level as! u64);
    return if v < 1 { 1 } else { v };
}

fn read_gtex(raw: const u8[:], pixels: u8[>..]&, tex: TextureInfo&) -> bool {
    if raw.len < 16 || raw[4] != 2 { return false; }
    let channels = raw[5] as i64;
    let kind = raw[6];
    let levels = raw[7] as i64;
    let w = binary::u32le(raw,8) as i64;
    let h = binary::u32le(raw,12) as i64;
    if w < 1 || h < 1 || w > 16384 || h > 16384 || kind > 5 { return false; }
    if channels != 1 && channels != 2 && channels != 4 { return false; }
    if (kind == 1 || kind == 2) && channels != 4 { return false; }
    var count: i64 = 1;
    if kind != 0 && kind != 5 {
        var size = if w > h { w } else { h };
        while size > 1 { size /= 2; count += 1; }
    }
    if levels != count { return false; }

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
    tex.width = w;
    tex.height = h;
    tex.channels = channels;
    tex.srgb = channels == 4 && kind < 3;
    tex.levels = levels;
    return true;
}

fn load_texture(raw: const u8[:], pixels: u8[>..]&) -> TextureInfo {
    var tex = TextureInfo { attempted: true };
    if raw.len >= 4 && raw[..4] == "GTEX" {
        let start = pixels.len;
        if !read_gtex(raw,pixels,tex) { pixels.resize(start,0); }
    } else {
        var rgba: u8[>..] = [];
        let w,h,ok = png_decode_rgba(raw,rgba);
        if ok {
            tex.width = w;
            tex.height = h;
            tex.channels = 4;
            tex.srgb = true;
            tex.levels = 1;
            tex.offsets[0] = pixels.len;
            pixels.append(rgba);
        }
    }
    return tex;
}
