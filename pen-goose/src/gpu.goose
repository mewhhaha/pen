// The renderer records a frame as ordinary WebGPU operations. Only the
// device consumes these instructions. No guest receives a resource ID.
import std;
import os;
import binary;
import packets;
import assets;
import protocol;
import texture;
import gpu_wire;
import wgsl;
import window_wire;

struct GpuImage {
    failed: bool = false,
    color: u32 = 0,
    data: u32 = 0,
}

struct GpuProgram {
    shader: u32 = 0,
    sprite: u32 = 0,
    skinned: bool = false,
    instanced: bool = false,
}

root struct GpuFrame {
    bytes: u8[>..] = [],
    next_id: u32 = 1,
    discard_before: u32 = 0,
    trial: bool = false,
    streaming: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    target: u32 = 0,
    white: u32 = 0,
    previous: u32 = 0,
    linear: u32 = 0,
    screen: u32 = 0,
    sprites: u32 = 0,
    sprite_layout: u32 = 0,
    sprite_groups: u32[>..] = [],
    programs: GpuProgram[>..] = [],
    images: GpuImage[>..] = [],
}

fn g_id(g: GpuFrame&) -> u32 {
    let id = g.next_id;
    g.next_id += 1;
    return id;
}

fn g_words(g: GpuFrame&, words: const u32[:]) { g.bytes.append(bytes_of(words)); }
fn g_floats(g: GpuFrame&, values: const f32[:]) { g.bytes.append(bytes_of(values)); }

fn g_blob(g: GpuFrame&, data: const u8[:]) {
    binary::write_u32le(g.bytes,data.len as u32);
    g.bytes.append(data);
}

fn g_buffer(g: GpuFrame&, size: i64, usage: u32) -> u32 {
    let id = g_id(g);
    g_words(g,[G_BUFFER,id,size as u32,usage]);
    return id;
}

fn g_upload(g: GpuFrame&, buffer: u32, offset: u32, data: const u8[:]) {
    g_words(g,[G_UPLOAD,buffer,offset]);
    g_blob(g,data);
}

fn g_texture(g: GpuFrame&, w: u32, h: u32, format: u32, usage: u32) -> u32 {
    let id = g_id(g);
    g_words(g,[G_TEXTURE,id,w,h,1,1,1,format,usage,G_D2]);
    return id;
}

fn g_texels(g: GpuFrame&, id: u32, level: u32, w: u32, h: u32, stride: u32, pixels: const u8[:]) {
    g_words(g,[G_TEXELS,id,level,0,0,0,w,h,stride]);
    g_blob(g,pixels);
}

fn g_sampler(g: GpuFrame&, address: u32, filter: u32, mip: u32, compare: u32) -> u32 {
    let id = g_id(g);
    g_words(g,[G_SAMPLER,id,address,filter,mip,compare,1]);
    return id;
}

fn g_shader(g: GpuFrame&, source: const u8[:]) -> u32 {
    let id = g_id(g);
    g_words(g,[G_SHADER,id]);
    g_blob(g,source);
    return id;
}

fn g_compute(g: GpuFrame&, shader: u32, entry: const u8[:], layouts: const u32[:]) -> u32 {
    let pipeline = g_id(g);
    g_words(g,[G_COMPUTE,pipeline,shader]);
    g_blob(g,entry);
    g_words(g,[layouts.len as u32]);
    g_words(g,layouts);
    return pipeline;
}

fn g_program(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, key: i64) -> u32 {
    if key < 0 || key >= g.programs.len { return 0; }
    if g.programs[key].shader == 0 {
        let span = assets.dependencies[key];
        let name = assets.dependency_names[span.start..span.start+span.len];
        var code: u8[>..] = [];
        if !load_wgsl(dir,name,code) { return 0; }
        let shader = g_shader(g,code);
        g.programs[key].shader = shader;
        g.programs[key].skinned = find(code,"fn vertex_skinned") >= 0;
        g.programs[key].instanced = find(code,"fn vertex_instanced") >= 0;
    }
    return g.programs[key].shader;
}

// A GPU texture owns its pixels after the queue upload. Decode one
// image at a time, retaining only its device registrations. Small batches
// keep the command buffer bounded on platforms with a small data region.
fn g_image<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, key: i64, linear: bool, fallback: u32) -> u32 {
    if key < 0 || key >= g.images.len || g.images[key].failed { return fallback; }
    let known = if linear { g.images[key].data } else { g.images[key].color };
    if known != 0 { return known; }
    var raw: u8[>..] = [];
    var pixels: u8[>..] = [];
    if !dependency_bytes(dir,assets,key,raw) { g.images[key].failed = true; return fallback; }
    let tex = load_texture(raw,pixels);
    if tex.levels == 0 { g.images[key].failed = true; return fallback; }
    var fmt = if tex.srgb && !linear { G_SRGBA8 } else { G_RGBA8 };
    if tex.channels == 1 { fmt = G_R8; }
    if tex.channels == 2 { fmt = G_RG8; }
    let id = g_id(g);
    g_words(g,[G_TEXTURE,id,tex.width as u32,tex.height as u32,1,tex.levels as u32,1,fmt,G_TEX_UPLOAD|G_TEX_SAMPLE,G_D2]);
    for level in tex.levels {
        let w = mip_size(tex.width,level);
        let h = mip_size(tex.height,level);
        let stride = w*tex.channels;
        let start = tex.offsets[level];
        var row: i64 = 0;
        while row < h {
            let count = if (h-row)*stride > G_CHUNK { G_CHUNK/stride } else { h-row };
            g_words(g,[G_TEXELS,id,level as u32,0,0,row as u32,w as u32,count as u32,stride as u32]);
            g_blob(g,pixels[start+row*stride..start+(row+count)*stride]);
            row += count;
            if g.bytes.len >= G_CHUNK { Flush(g); }
        }
    }
    if !tex.srgb || !linear { g.images[key].color = id; }
    if !tex.srgb || linear { g.images[key].data = id; }
    return id;
}

fn g_bind_group(g: GpuFrame&, layout: u32, ids: const u32[:]) -> u32 {
    let group = g_id(g);
    g_bind(g,group,layout,ids);
    return group;
}

fn g_bind(g: GpuFrame&, group: u32, layout: u32, ids: const u32[:]) {
    g_words(g,[G_GROUP,group,layout,ids.len as u32]);
    for id,i in ids { g_words(g,[i as u32,id,0,0]); }
}

fn g_init(g: GpuFrame&, width: i64, height: i64, assets: const AssetStore&) {
    g.width = width as u32;
    g.height = height as u32;
    g.programs.resize(assets.dependencies.len,GpuProgram {});
    g.images.resize(assets.dependencies.len,GpuImage {});
    g.sprite_groups.resize(assets.materials.len,0);
    g.target = g_texture(g,g.width,g.height,G_RGBA8,G_TEX_DRAW|G_TEX_READ|G_TEX_UPLOAD|G_TEX_SAMPLE);
    g.white = g_texture(g,1,1,G_RGBA8,G_TEX_SAMPLE|G_TEX_UPLOAD);
    g_texels(g,g.white,0,1,1,4,[255,255,255,255]);
    g.linear = g_sampler(g,1,2,2,0);
    g.screen = g_buffer(g,16,G_BUF_UNIFORM);
    g_words(g,[G_UPLOAD,g.screen,0,16]);
    g_floats(g,[width as f32,height as f32,0.0,0.0]);
    g.sprites = g_buffer(g,MAX_SPRITES*64,G_BUF_STORAGE);
    g.sprite_layout = g_id(g);
    g_words(g,[G_LAYOUT,g.sprite_layout,5,
        0,G_VS|G_FS,G_BIND_UNIFORM,0,0,
        1,G_VS|G_FS,G_BIND_STORAGE,0,0,
        2,G_FS,G_BIND_IMAGE,G_D2,0,
        3,G_FS,G_BIND_SAMPLER,0,0,
        4,G_FS,G_BIND_IMAGE,G_D2,0]);
}

fn g_prepare_sprite<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, id: i64) -> bool {
    if id < 0 || id >= g.sprite_groups.len { return false; }
    if g.sprite_groups[id] != 0 { return true; }
    let mat = assets.materials[id];
    let shader = g_program(g,dir,assets,mat.shader_id);
    if shader == 0 { return false; }
    if g.programs[mat.shader_id].sprite == 0 {
        let pipeline = g_id(g);
        g_words(g,[G_PIPELINE,pipeline,shader]);
        g_blob(g,"vertex");
        g_words(g,[shader]);
        g_blob(g,"fragment");
        // Sprite shaders generate triangles from vertex and instance IDs.
        g_words(g,[1,g.sprite_layout,0,4,G_CULL_NONE,1,1,0,1,G_RGBA8,G_ALPHA,15]);
        g.programs[mat.shader_id].sprite = pipeline;
    }
    let image = g_image<Flush>(g,dir,assets,mat.texture_id,false,g.white);
    if mat.scene_filter && g.previous == 0 {
        g.previous = g_texture(g,g.width,g.height,G_RGBA8,G_TEX_SAMPLE|G_TEX_UPLOAD);
    }
    let scene = if mat.scene_filter { g.previous } else { g.white };
    let group = g_bind_group(g,g.sprite_layout,[g.screen,g.sprites,image,g.linear,scene]);
    g.sprite_groups[id] = group;
    return true;
}

fn g_prepare_sprites<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, packet: const f32[:], lay: const PacketLayout&) -> bool {
    if lay.sprites_count == 0 { return true; }
    for i in lay.sprites_count {
        let mid = packet[lay.sprites_start + i*SPRITE_FLOATS + LANE_SPRITE_MATERIAL] as! i64;
        if !g_prepare_sprite<Flush>(g,dir,assets,mid) { write_stderr(str("cannot prepare sprite material ",mid,"\n")); return false; }
    }
    // The material ID selects the pipeline. The storage buffer contains
    // rect, UVs, color and parameters only, in draw order.
    g_words(g,[G_UPLOAD,g.sprites,0,(lay.sprites_count*64) as u32]);
    for i in lay.sprites_count {
        let p = lay.sprites_start+i*SPRITE_FLOATS;
        g_floats(g,packet[p..p+LANE_SPRITE_MATERIAL]);
        g_floats(g,packet[p+LANE_SPRITE_PARAMETERS..p+SPRITE_FLOATS]);
    }
    // Filters see every preceding filter, even adjacent ones sharing the
    // same material. Preserve the pixels outside each sprite's rectangle.
    if g.previous != 0 {
        for i in lay.sprites_count {
            let mid = packet[lay.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64;
            let mat = assets.materials[mid];
            if !mat.scene_filter { continue; }
            g_words(g,[G_COPY,g.target,g.previous,g.width,g.height,
                G_BEGIN,1,g.target,0,1,0,0,0,0,0,G_SET_PIPELINE,g.programs[mat.shader_id].sprite,
                G_SET_GROUP,0,g.sprite_groups[mid],0,G_DRAW,6,1,0,i as u32,G_END]);
        }
    }
    return true;
}

fn g_sprite_range(g: GpuFrame&, assets: const AssetStore&, packet: const f32[:], lay: const PacketLayout&,
                  start: i64, end: i64) {
    if end <= start { return; }
    g_words(g,[G_BEGIN,1,g.target,0,1,0,0,0,0,0]);
    var first = start;
    while first < end {
        let base = lay.sprites_start+first*SPRITE_FLOATS+LANE_SPRITE_MATERIAL;
        let mid = packet[base] as! i64;
        var count: i64 = 1;
        while first+count < end && packet[base+count*SPRITE_FLOATS] == packet[base] { count += 1; }
        if assets.materials[mid].scene_filter { first += count; continue; }
        let pipe = g.programs[assets.materials[mid].shader_id].sprite;
        g_words(g,[G_SET_PIPELINE,pipe,G_SET_GROUP,0,g.sprite_groups[mid],0,
                   G_DRAW,6,count as u32,0,first as u32]);
        first += count;
    }
    g_words(g,[G_END]);
}

fn g_chunk(g: GpuFrame&, more: bool) {
    if !g.streaming { send_word(WINDOW_GPU); }
    let trial = if g.trial { G_TRIAL } else { 0 };
    send_word((g.bytes.len as u32) | trial | (if more { G_MORE } else { 0 }));
    if g.bytes.len != 0 { write_stdout(g.bytes); }
    g.bytes.clear();
    g.streaming = more;
}

fn g_finish(g: GpuFrame&, width: i64, height: i64, pixels: u8[>..]&) -> bool {
    g_chunk(g,false);
    flush_stdout();
    var header: u8[>..] = [];
    if !read_exact(header,4) { return false; }
    if g.trial { return binary::u32le(header,0) == 1; }
    if binary::u32le(header,0) as i64 != width*height*4 { return false; }
    return read_exact(pixels,width*height*4);
}
