// Only the host opens the asset. The native Goose decoder receives bytes
// and replies with either copied numeric attributes or image metadata.
import std;
import os;
import binary;
import gpu_wire;
import window_wire;
import texture;

fn send_asset(op: u32, raw: const u8[:]) {
    send_word(op);
    send_word(raw.len as u32);
    write_stdout(raw);
    flush_stdout();
}

fn request_instances(raw: const u8[:], data: f32[>..]&) -> bool {
    send_word(WINDOW_GPU);
    send_asset(G_EXPAND_INSTANCES,raw);
    var buf: u8[>..] = [];
    if !read_exact(buf,4) { return false; }
    let n = binary::u32le(buf,0) as i64;
    if n == 0 || n%80 != 0 || n > 100000*80 { return false; }
    buf.clear();
    format_uleb(buf,n);
    if !read_until_size(buf,buf.len+n) { return false; }
    let items,valid = from_bytes<f32[]>(buf);
    if !valid { return false; }
    data.append(items);
    return true;
}

// Between chunks of a frame, stage one image for G_DECODED_TEXELS.
fn request_texture(raw: const u8[:]) -> TextureInfo {
    send_asset(G_DECODE_TEXTURE,raw);
    var reply: u8[>..] = [];
    if !read_exact(reply,28) { return TextureInfo {}; }
    let tex = TextureInfo {
        width: binary::u32le(reply,0) as i64, height: binary::u32le(reply,4) as i64,
        channels: binary::u32le(reply,8) as i64, compression: binary::u32le(reply,12),
        srgb: binary::u32le(reply,16) != 0, levels: binary::u32le(reply,20) as i64,
        generate_mips: binary::u32le(reply,24) != 0, attempted: true
    };
    if tex.width < 1 || tex.height < 1 || tex.levels > tex.offsets.len { return TextureInfo {}; }
    return tex;
}
