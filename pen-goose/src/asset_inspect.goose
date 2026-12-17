// Match the loaders' file inspection rules. PNG, JPEG and KTX2 expose
// dimensions in their headers. GTEX validation also reads every mip.
import std;
import binary;
import png;
import jpeg;
import texture;
import asset_checks;
import gpu_wire;
import check_payload;

struct TextureDetails {
    width: i64 = 0,
    height: i64 = 0,
    levels: i64 = 0,
    sampled: i64 = 0,
    single: bool = false,
}

fn ktx_name(format: u32) -> const u8[:] {
    let ids: u32[13] = [0,37,43,139,141,145,146,147,148,151,152,157,158];
    let names: const u8[:][13] = ["basis","rgba8","rgba8 srgb","bc4","bc5","bc7","bc7 srgb","etc2 rgb",
                                   "etc2 rgb","etc2 rgba","etc2 rgba","astc 4x4","astc 4x4 srgb"];
    for id,i in ids { if format == id { return names[i]; } }
    return "";
}

fn inspect_jpeg(raw: const u8[:], info: TextureDetails&, name: u8[>..]&) -> bool {
    var at: i64 = 2;
    while at+4 <= raw.len {
        if raw[at] != 255 { name.append("JPEG markers are damaged"); return false; }
        let marker = raw[at+1];
        if marker == 255 { at += 1; continue; }
        if marker >= 0xc0 && marker <= 0xc2 {
            if at+9 > raw.len { name.append("JPEG frame header ends early"); return false; }
            info.width = jpeg_u16(raw,at+7);
            info.height = jpeg_u16(raw,at+5);
            if info.width == 0 || info.height == 0 { name.append("JPEG is empty"); return false; }
            name.append(if marker == 0xc2 { "jpeg progressive" } else { "jpeg" });
            return true;
        }
        if marker >= 0xc3 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc {
            name.append("lossless and arithmetic-coded JPEG are not read"); return false;
        }
        at += 2+jpeg_u16(raw,at+2);
    }
    name.append("JPEG has no frame header");
    return false;
}

fn inspect_texture(device: bool, raw: u8[:], info: TextureDetails&, name: u8[>..]&) -> bool {
    info.levels = 1;
    if raw.len >= 8 && png_read_be32(raw,0) == 0x89504e47 && png_read_be32(raw,4) == 0x0d0a1a0a {
        if raw.len < 29 || raw[12..16] != "IHDR" { name.append("PNG has no header"); return false; }
        info.width = png_read_be32(raw,16) as i64;
        info.height = png_read_be32(raw,20) as i64;
        if info.width == 0 || info.height == 0 { name.append("PNG is empty"); return false; }
        let names: const u8[:][7] = ["grey","","RGB","indexed","grey and alpha","","RGBA"];
        let color = raw[25] as i64;
        if color >= names.len || names[color].len == 0 {
            name.append(str("PNG has an unknown colour type ",color)); return false;
        }
        name.append(str("png ",names[color]," ",raw[24] as i64,"-bit"));
        if raw[28] == 1 { name.append(", interlaced"); }
    } else if raw.len >= 2 && raw[0] == 255 && raw[1] == 216 {
        if !inspect_jpeg(raw,info,name) { return false; }
    } else if starts_with(raw,"GTEX") {
        if !validate_payload(device,G_CHECK_GTEX,raw) { name.append("invalid packed texture or mip chain"); return false; }
        let kinds: const u8[:][6] = ["exact","color","cutout","data","normals","raw"];
        name.append(str("gtex ",kinds[raw[6]]));
        let w,h,levels = gtex_dimensions(raw);
        info.width = w;
        info.height = h;
        info.levels = levels;
        info.sampled = levels;
        info.single = raw[6] == 0 || raw[6] == 5;
    } else if is_ktx2(raw) {
        if raw.len < 80 { name.append("KTX2 header ends early"); return false; }
        info.width = binary::u32le(raw,20) as i64;
        if info.width == 0 { name.append("KTX2 texture is empty"); return false; }
        info.height = max(1,binary::u32le(raw,24) as i64);
        info.sampled = binary::u32le(raw,40) as i64;
        info.levels = max(1,info.sampled);
        let format = binary::u32le(raw,12);
        let label = ktx_name(format);
        name.append("ktx2 ");
        if label.len == 0 { name.append(str("vkFormat ",format)); }
        else { name.append(label); }
    } else {
        name.append("not an image the renderer reads (PNG, JPEG, KTX2 or GTEX)");
        return false;
    }
    if info.sampled == 0 { info.sampled = mip_count(info.width,info.height); }
    return true;
}

fn lint_texture(c: AssetChecks&, key: const u8[:], raw: u8[:], material: const u8[:]) {
    var info = TextureDetails {};
    var name: u8[>..] = [];
    if !inspect_texture(c.native_checks,raw,info,name) {
        asset_finding(c,LINT_FORMAT,key,name,true);
        return;
    }
    let side = max(info.width,info.height);
    let dimensions = str(info.width," x ",info.height," ",name);
    if side > 8192 {
        asset_finding(c,LINT_OVERSIZED,key,str(dimensions,": WebGPU need not load more than 8192 a side"),true);
    } else if side > c.max_texture {
        asset_finding(c,LINT_OVERSIZED,key,str(dimensions,", over ",c.max_texture," a side (maxTextureSize)"),false);
    }
    if material.len > 0 && side > 256 && info.sampled == 1 && !info.single {
        asset_finding(c,LINT_MIPS,key,str(dimensions," has one level, and ",material," draws it on meshes: it shimmers when small"),false);
    }
}

fn inspect_audio(raw: const u8[:], ogg: bool, error: u8[>..]&) {
    if ogg {
        if !starts_with(raw,"OggS") { error.append("not an Ogg file"); return; }
        if raw.len < 27 || raw.len < 35+(raw[26] as i64) { error.append("Ogg page ends early"); return; }
        let data = raw[27+(raw[26] as i64)..];
        if data[0] == 1 && data[1..7] == "vorbis" { error.append("Ogg Vorbis: pen plays Ogg Opus"); }
        else if !starts_with(data,"OpusHead") { error.append("Ogg of an unknown codec: pen plays Ogg Opus"); }
        return;
    }
    if raw.len < 12 || raw[..4] != "RIFF" || raw[8..12] != "WAVE" { error.append("not a WAV file"); return; }
    var at: i64 = 12;
    while at+8 <= raw.len {
        let n = binary::u32le(raw,at+4) as i64;
        if raw[at..at+4] == "fmt " {
            if at+24 > raw.len { error.append("WAV format chunk ends early"); return; }
            let format = binary::u16le(raw,at+8) as i64;
            let ch = binary::u16le(raw,at+10) as i64;
            if format != 1 && format != 3 && format != 65534 {
                error.append(str("WAV of format ",format,": pen plays PCM and float samples"));
            } else if ch != 1 && ch != 2 { error.append(str("WAV of ",ch," channels: pen plays mono and stereo")); }
            return;
        }
        at += 8+n+(n&1);
    }
    error.append("WAV has no format chunk");
}
