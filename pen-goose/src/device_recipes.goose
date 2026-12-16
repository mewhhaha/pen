// The device uses the same Goose decoders and recipe budgets as the host.
import os;
import std;
import binary;
import window_wire;
import gpu_wire;
import texture;
import instance_recipe;
import check_payload;

fn device_read_asset(input: u8[>..]&) -> bool {
    if !read_exact(input,4) { return false; }
    let n = binary::u32le(input,0) as i64;
    return n <= G_CHUNK && read_exact(input,n);
}

fn device_instances(input: u8[>..]&) -> bool {
    if !device_read_asset(input) { return false; }
    var items: f32[>..] = [];
    if !generate_instances(input,items) { send_word(0); return true; }
    send_word((4*items.len) as u32);
    write_stdout(bytes_of(items[..]));
    flush_stdout();
    return true;
}

// This storage belongs to one frame and is reused across images. A failed
// decode clears the previous result. A new frame always starts empty.
root struct StagedTexture {
    tex: TextureInfo = TextureInfo {},
    pixels: u8[>..] = [],
}

fn stage_texture(input: u8[>..]&, families: u32, stage: StagedTexture&) -> bool {
    if !device_read_asset(input) { return false; }
    stage.pixels.clear();
    let tex = load_texture(input,stage.pixels,families);
    stage.tex = tex;
    let meta: u32[7] = [tex.width as u32,tex.height as u32,tex.channels as u32,tex.compression,
                        tex.srgb as u32,tex.levels as u32,tex.generate_mips as u32];
    write_stdout(bytes_of(meta[..]));
    flush_stdout();
    return true;
}

fn device_check_payload(op: u32, input: u8[>..]&) -> bool {
    if !device_read_asset(input) { return false; }
    send_word(if check_payload(op,input) { 1 } else { 0 });
    return true;
}
