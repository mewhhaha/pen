// VAT1 uses the same validated mesh and clip sampler as the player. Frame
// positions share one quantization box, including across clip boundaries.
import std;
import json;
import binary;
import math;
import math_ext;
import protocol;
import animation;
import asset_data;
import geometry;
import gltf_assets;
import deflate;

fn vat_normal(n: const f64[:], pixels: u8[:]) {
    let len = sqrt(n[0]*n[0]+n[1]*n[1]+n[2]*n[2]);
    var unit: f32[3] = [0.0,1.0,0.0];
    if len > 1e-12 { for i in 3 { unit[i] = (n[i]/len) as! f32; } }
    let sum = abs(unit[0] as f64)+abs(unit[1] as f64)+abs(unit[2] as f64);
    for i in 2 {
        var v = (unit[i] as f64)/sum;
        if unit[2] < 0.0 {
            v = 1.0-abs((unit[1-i] as f64)/sum);
            if binary::bits_of_f32(unit[i]) & 0x80000000 != 0 { v = -v; }
        }
        pixels[4*i+3] = ((v*0.5+0.5)*255.0+0.5) as! u8;
    }
}

fn vat_vertex(store: const AssetStore&, palette: const f32[:], vertex: i64,
              pos: f32[:], pixels: u8[:]) -> bool {
    let mesh = store.meshes[0];
    var place: f64[3] = [0.0;3];
    var normal: f64[3] = [0.0;3];
    for k in 4 {
        let w = store.attributes[mesh.weights+vertex*4+k] as f64;
        if w <= 0.0 { continue; }
        let base = (store.attributes[mesh.joints+vertex*4+k] as i64)*16;
        for row in 3 {
            var p = 0.0;
            var n = 0.0;
            for c in 3 {
                let v = palette[base+4*c+row] as f64;
                p += v*store.positions[3*vertex+c];
                n += v*store.normals[3*vertex+c];
            }
            place[row] += w*(p+palette[base+12+row]);
            normal[row] += w*n;
        }
    }
    for i in 3 {
        pos[i] = place[i] as! f32;
        if !is_finite_f32(pos[i]) || !is_finite_f32(normal[i] as! f32) { return false; }
    }
    vat_normal(normal,pixels);
    return true;
}

fn vat_encode(s: const GlImport&, mesh: const u8[:], packed: u8[>..]&) -> bool {
    var store = AssetStore {};
    reset_geometry(store,1);
    if !read_mesh(mesh,store,0) || store.meshes[0].rig < 0 { return false; }
    let vertices = store.meshes[0].vert_count;
    let header = 9+3*s.animations.len;
    let limit = (2048*8192-header)/(2*vertices);
    var counts: i64[>..] = [];
    var total: i64 = 0;
    for clip in s.animations {
        let f = (clip.duration as f64)*s.vat_fps;
        if f >= ((limit-total) as f64)+0.5 { return false; }
        let count = max_f64(1.0,f+0.5) as i64;
        if count > limit-total { return false; }
        counts.push(count);
        total += count;
    }
    let texels = header+2*total*vertices;
    let width = if texels > 2048 { 2048 } else { texels };
    let height = (texels+width-1)/width;
    var pixels: u8[>..] = [];
    pixels.append("VAT1");
    binary::write_u32le(pixels,vertices as! u32);
    binary::write_u32le(pixels,counts.len as! u32);
    pixels.resize(36,0);
    var first: i64 = 0;
    for count,i in counts {
        binary::write_u32le(pixels,first as! u32);
        binary::write_u32le(pixels,count as! u32);
        binary::write_f32le(pixels,s.animations[i].duration);
        first += count;
    }
    pixels.resize(4*width*height,0);
    var positions: f32[>..] = [];
    positions.resize(vertices*total*3,0.0);
    var low: f32[3] = [3.4028234e38;3];
    var high: f32[3] = [-3.4028234e38;3];
    var palette: f32[>..] = [];
    palette.resize(16*rig_joint_count(store.rigs),0.0);
    var sample: i64 = 0;
    for count,i in counts {
        for frame in count {
            let time = s.animations[i].duration*(frame as f32)/(count as f32);
            let layer: PoseLayer[1] = [PoseLayer {i,time,1.0}];
            animation_palette(store.rigs,layer,palette);
            for v in vertices {
                let start = 3*sample;
                let dst = 4*header+8*sample;
                if !vat_vertex(store,palette,v,positions[start..start+3],pixels[dst..dst+8]) { return false; }
                for j in 3 {
                    let x = positions[start+j];
                    if x < low[j] { low[j] = x; }
                    if x > high[j] { high[j] = x; }
                }
                sample += 1;
            }
        }
    }
    var box: u8[>..] = [];
    for v in low { binary::write_f32le(box,v); }
    for j in 3 {
        high[j] -= low[j];
        if !is_finite_f32(high[j]) { return false; }
        if high[j] < 1e-6 { high[j] = 1e-6; }
        binary::write_f32le(box,high[j]);
    }
    for v,i in box { pixels[12+i] = v; }
    for i in sample {
        for j in 3 {
            let value = (positions[3*i+j]-low[j])/high[j]*65535.0;
            let q = ((value as f64)+0.5) as i64;
            let at = 4*header+8*i+j;
            pixels[at] = (q>>8) as! u8;
            pixels[at+4] = (q&255) as! u8;
        }
    }
    var compressed: u8[>..] = [];
    zlib_deflate(pixels,compressed);
    packed.append("GTEX");
    packed.push(2); packed.push(4); packed.push(5); packed.push(1);
    binary::write_u32le(packed,width as! u32);
    binary::write_u32le(packed,height as! u32);
    binary::write_u32le(packed,compressed.len as! u32);
    packed.append(compressed);
    return true;
}

fn gl_bake(s: GlImport&, label: const u8[:], mesh: const u8[:], material: i64) -> i64 {
    var packed: u8[>..] = [];
    if !vat_encode(s,mesh,packed) { return -1; }
    let texture = gl_add(s,label,"_vat.gtex",packed);
    let span = s.files[material].content;
    let raw = s.content[span.start..span.start+span.len];
    var r = json::reader(raw);
    var out: u8[>..] = [];
    out.append("{\"shader\":"); json::format_string(out,s.vat_shader);
    out.append(",\"layerTexture\":"); json::format_string(out,gl_key(s,texture));
    out.append(",\"instanceParameters\":[0,0,0,0]");
    json::each_member(r) {
        let start = r.pos;
        json::skip(r);
        if it != "shader" && it != "instanceParameters" {
            out.push(','); json::format_key(out,it); out.append(raw[start..r.pos]);
        }
    }
    if !json::finish(r) { return -1; }
    out.append("}\n");
    return gl_add(s,label,"_vat.material.json",out);
}
