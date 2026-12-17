// The device uses the same Goose decoders and recipe budgets as the host.
import os;
import std;
import binary;
import window_wire;
import gpu_wire;
import texture;
import instance_recipe;
import check_payload;
import asset_worker;
import math_ext;
import mesh_pack;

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

// A miss always uses the bytes from the current frame. The background
// worker can be preparing an earlier revision of the same mesh.
fn device_mesh(loader: AssetLoader&, input: u8[>..]&) -> bool {
    if !device_read_asset(input) { return false; }
    let i = prepared_asset(loader,input,true);
    if i >= 0 {
        let rec .= loader.cache[i];
        send_word((rec.end-rec.decoded) as u32);
        write_stdout(loader.bytes[rec.decoded..rec.end]);
    } else {
        var out: u8[>..] = [];
        if !decode_mesh(input,out,false) { send_word(0); return true; }
        send_word(out.len as u32);
        write_stdout(out);
    }
    flush_stdout();
    return true;
}

fn stage_texture(loader: AssetLoader&, opening: OpeningBatch&, input: u8[>..]&, families: u32, stage: StagedTexture&) -> bool {
    if !device_read_asset(input) { return false; }
    stage.pixels.clear();
    let i = prepared_asset(loader,input,false);
    if i >= 0 {
        let rec .= loader.cache[i];
        stage.tex = rec.tex;
        stage.pixels.append(loader.bytes[rec.decoded..rec.end]);
    } else if !opening_take(opening,input,stage.tex,stage.pixels) {
        stage.tex = load_texture(input,stage.pixels,families);
    }
    let tex = stage.tex;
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

// Receive owned streams with a combined byte budget. The shared meshlet
// builder requires finite XYZ triples and triangles indexing those triples.
fn device_clusters(input: u8[>..]&) -> bool {
    if !read_exact(input,12) { return false; }
    let n = binary::u32le(input,0) as i64;
    let m = binary::u32le(input,4) as i64;
    let dag = binary::u32le(input,8);
    if 4*(n+m) > G_CHUNK { return false; }
    if !read_exact(input,4*(n+m)) { return false; }
    if n%3 != 0 || m%3 != 0 || m < 384 || dag > 1 { send_word(0); return true; }
    var points: f32[>..] = [];
    var indices: u32[>..] = [];
    for i in n {
        let v = binary::f32_of_bits(binary::u32le(input,4*i));
        if !is_finite_f32(v) { send_word(0); return true; }
        points.push(v);
    }
    for i in m {
        let v = binary::u32le(input,4*(n+i));
        if (v as i64) >= n/3 { send_word(0); return true; }
        indices.push(v);
    }
    var out: u8[>..] = [];
    mesh_bake(points,indices,0,dag != 0,out);
    if out.len > G_CHUNK { send_word(0); return true; }
    send_word(out.len as u32);
    write_stdout(out);
    flush_stdout();
    return true;
}
