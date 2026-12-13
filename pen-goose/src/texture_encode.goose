// KTX2 offline encoding. All offsets are absolute file byte offsets,
// independent of the smallest-first order of the stored levels.
import std;
import os;
import binary;
import texture;
import texture_formats;
import texture_mips;
import deflate;
import block_fit;
import astc;
import bc7;
import etc2;

fn texture_blocks(rgba: const u8[:], w: i64, h: i64, family: u32, bytes: u8[>..]&) {
    var tab = AstcTables {};
    if family == KTX_ASTC { astc_tables(tab); }
    for y in (h+3)/4 {
        for x in (w+3)/4 {
            var t = TexelBlock {};
            var opaque = true;
            for i in 16 {
                let pos = 4*(min(y*4+i/4,h-1)*w+min(x*4+i%4,w-1));
                for k in 4 { t.data[4*i+k] = rgba[pos+k] as i64; }
                if rgba[pos+3] != 255 { opaque = false; }
            }
            if family == KTX_ASTC { astc_block(t,opaque,tab,bytes); }
            if family == KTX_BC { bc7_block(t,opaque,bytes); }
            if family == KTX_ETC { etc2_block(t,bytes); }
        }
    }
}

fn texture_error(message: const u8[:]) -> i64 {
    write_stderr(str("texture: ",message,"\n"));
    return 1;
}

fn ktx_descriptor(out: u8[>..]&, family: u32, srgb: bool) {
    let count = if family == 0 { 4 } else if family == KTX_ETC { 2 } else { 1 };
    let model: u8 = if family == KTX_BC { 134 } else if family == KTX_ETC { 161 }
                    else if family == KTX_ASTC { 162 } else { 1 };
    let size = 24+count*16;
    binary::write_u32le(out,(size+4) as u32);
    binary::write_u32le(out,0);
    binary::write_u16le(out,2);
    binary::write_u16le(out,size as u16);
    out.push(model); out.push(1); out.push(if srgb { 2 } else { 1 }); out.push(0);
    binary::write_u32le(out,if family == 0 { 0 } else { 0x303 });
    binary::write_u64le(out,if family == 0 { 4 } else { 16 });
    let bits = if family == 0 { 8 } else if family == KTX_ETC { 64 } else { 128 };
    for i in count {
        let alpha: u8 = if srgb { 31 } else { 15 };
        var channel: u8 = 0;
        if family == 0 { channel = if i == 3 { alpha } else { i as u8 }; }
        if family == KTX_ETC { channel = if i == 0 { alpha } else { 2 }; }
        binary::write_u16le(out,(i*bits) as u16);
        out.push((bits-1) as u8);
        out.push(channel);
        binary::write_u64le(out,0);
        binary::write_u32le(out,if family == 0 { 255 } else { 0xffffffff });
    }
}

fn ktx_index(out: u8[:], at: i64, v: i64) {
    for k in 8 { out[at+k] = (v>>(8*k)) as! u8; }
}

fn ktx_file(tex: const TextureInfo&, pixels: const u8[:], family: u32, vk: u32, out: u8[>..]&) {
    let magic: u8[12] = [0xab,'K','T','X',' ','2','0',0xbb,13,10,26,10];
    out.append(magic);
    let header: u32[9] = [vk,1,tex.width as u32,tex.height as u32,0,0,1,tex.levels as u32,3];
    for v in header { binary::write_u32le(out,v); }
    let start = 80+24*tex.levels;
    var dfd: u8[>..] = [];
    ktx_descriptor(dfd,family,tex.srgb);
    var kvd: u8[>..] = [];
    let writer = "KTXwriter\0pen-texture\0";
    binary::write_u32le(kvd,writer.len as u32);
    kvd.append(writer);
    while kvd.len%4 != 0 { kvd.push(0); }
    binary::write_u32le(out,start as u32);
    binary::write_u32le(out,dfd.len as u32);
    binary::write_u32le(out,(start+dfd.len) as u32);
    binary::write_u32le(out,kvd.len as u32);
    out.resize(start,0);
    out.append(dfd); out.append(kvd);
    for i in tex.levels {
        let level = tex.levels-1-i;
        let w = mip_size(tex.width,level);
        let h = mip_size(tex.height,level);
        let index = 80+level*24;
        let off = tex.offsets[level];
        let rgba = pixels[off..off+4*w*h];
        let base = out.len;
        var size = rgba.len;
        if family == 0 { zlib_deflate(rgba,out); }
        else {
            var bytes: u8[>..] = [];
            texture_blocks(rgba,w,h,family,bytes);
            size = bytes.len;
            zlib_deflate(bytes,out);
        }
        ktx_index(out,index,base);
        ktx_index(out,index+8,out.len-base);
        ktx_index(out,index+16,size);
    }
}

fn texture_pyramid(tex: TextureInfo&, pixels: u8[>..]&) {
    if tex.levels == 1 { return; }
    var tables = MipTables {};
    if tex.srgb { mip_tables(tables); }
    for i in tex.levels-1 {
        let w = mip_size(tex.width,i);
        let h = mip_size(tex.height,i);
        let at = pixels.len;
        tex.offsets[i+1] = at;
        pixels.resize(at+4*max(1,w/2)*max(1,h/2),0);
        next_mip(tables,pixels[tex.offsets[i]..at],w,h,tex.srgb,pixels[at..]);
    }
}

fn write_texture(src: const u8[:], name: const u8[:], color: bool, mips: bool) -> i64 {
    if !ktx_base(name) { return texture_error("expected an output ending in .ktx2 without a family suffix"); }
    let base = name[..name.len-5];
    var raw: u8[>..] = [];
    var pixels: u8[>..] = [];
    if !read_file(src,raw) { return texture_error(str("cannot read ",src)); }
    let w,h,ok = decode_image(raw,pixels);
    if !ok || w < 1 || h < 1 || w > 16384 || h > 16384 || pixels.len != 4*w*h {
        return texture_error(str("cannot decode ",src));
    }
    let then = clock_ns();
    var tex = TextureInfo { width: w, height: h, srgb: color, levels: if mips { mip_count(w,h) } else { 1 } };
    texture_pyramid(tex,pixels);
    let aligned = w%4 == 0 && h%4 == 0;
    let formats: u32[8] = [145,146,157,158,151,152,37,43];
    let labels: const u8[:][8] = ["Bc7Unorm","Bc7Srgb","Astc4x4Unorm","Astc4x4Srgb",
                                   "Etc2Rgba8Unorm","Etc2Rgba8Srgb","Rgba8Unorm","Rgba8Srgb"];
    for family,i in KTX_FAMILIES {
        if family != 0 && !aligned { continue; }
        let path = str(base,KTX_SUFFIX[i]);
        let key = 2*i+(color as i64);
        var out: u8[>..] = [];
        ktx_file(tex,pixels,family,formats[key],out);
        if !write_file_atomic(path,out) { return texture_error(str("cannot write ",path)); }
        print(path,": ",labels[key],", ",(out.len+1023)/1024," KB");
    }
    // A previous block-aligned texture can take precedence over a fresh
    // RGBA file. Wait for successful publication before dropping variants.
    if !aligned {
        for i in 3 {
            let path = str(base,KTX_SUFFIX[i]);
            if is_dir(path) || (file_exists(path) && !delete_file(path)) {
                return texture_error(str("cannot remove ",path));
            }
        }
    }
    var seconds: u8[>..] = [];
    format_flt(seconds,((clock_ns()-then) as f64)/1000000000.0,2);
    print("texture: ",w," x ",h," in ",seconds," s");
    return 0;
}

fn texture_command() -> i64 {
    let argv = args();
    var source: u8[>..] = [];
    var name: u8[>..] = [];
    var color = true;
    var mips = true;
    var i: i64 = 2;
    while i < argv.len {
        let key = argv[i]; i += 1;
        if key == "--linear" { color = false; }
        else if key == "--flat" { mips = false; }
        else if key == "--help" || key == "-h" {
            print("pen texture IMAGE [--out NAME.ktx2] [--linear] [--flat]"); return 0;
        } else if key == "--out" && i < argv.len && name.len == 0 {
            name.append(argv[i]); i += 1;
        } else if starts_with(key,"-") || source.len != 0 {
            return texture_error(str("unexpected argument ",key));
        } else { source.append(key); }
    }
    if source.len == 0 { return texture_error("missing source image"); }
    if name.len == 0 {
        var end = source.len;
        var first: i64 = 0;
        for c,j in source {
            if c == '/' { first = j+1; end = source.len; }
            if c == '.' && j > first { end = j; }
        }
        name.append(source[..end]); name.append(".ktx2");
    }
    return write_texture(source,name,color,mips);
}
