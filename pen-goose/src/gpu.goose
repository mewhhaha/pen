// The renderer records a frame as ordinary WebGPU operations. Only the
// device consumes these instructions. No guest receives a resource ID.
import engine;
import math_ext;
import asset_data;
import tool_atlas;
import std;
import os;
import binary;
import packets;
import assets;
import protocol;
import texture;
import recipe_wire;
import preload;
import video;
import texture_formats;
import gpu_wire;
import wgsl;
import window_wire;

struct GpuImage {
    failed: bool = false,
    color: u32 = 0,
    data: u32 = 0,
}

struct SpriteBinding {
    group: u32 = 0,
    scene: u32 = 0,
}

struct GpuProgram {
    unavailable: bool = false,
    shader: u32 = 0,
    oit: u32 = 0,
    checked_oit: bool = false,
    sprite: u32 = 0,
    stages: VertexStages = VertexStages {},
}

// Timing never changes the guest packet or output dimensions. A sample
// belongs to the previous picture at the same scale. After resizing,
// start a fresh average and allow targets to settle for 30 pictures.
struct GpuTiming {
    poll_ns: i64 = 0,
    submission: bool = false,
    detail: bool = false,
    previous_picture: bool = false,
    enabled: bool = false,
    log: bool = false,
    active: bool = false,
    skip_pixels: bool = false,
    budget: f32 = 0.0,
    factor: f32 = 1.0,
    scale: f32 = 1.0,
    smoothed: f32 = -1.0,
    held: i64 = 0,
    frames: i64 = 0,
    // Keep the latest timings visible, but feed a sample into dynamic
    // resolution only once if the GPU is still busy on the next picture.
    fresh: bool = false,
    ms: f32[G_TIME_COUNT] = [-1.0;G_TIME_COUNT],
}

// Keep the coarse scene lane stable for the console and existing logs.
fn gpu_scene_ms(t: const GpuTiming&) -> f32 {
    var total = t.ms[G_SCENE_MS];
    if t.detail && total >= 0.0 {
        for i in (G_REFLECTIONS_MS as i64)..G_TIME_COUNT { total += t.ms[i]; }
    }
    return total;
}

fn gpu_resolution(t: GpuTiming&) {
    if t.budget <= 0.0 { return; }
    let time = t.ms[G_TOTAL_MS];
    if t.fresh && time >= 0.0 {
        if t.smoothed < 0.0 { t.smoothed = time; }
        else { t.smoothed += (time-t.smoothed)*0.25; }
    }
    t.held += 1;
    if t.held < 30 || t.smoothed < 0.0 { return; }
    var next = t.factor;
    if t.smoothed > t.budget {
        let aimed = t.factor*sqrt(t.budget*0.9/t.smoothed);
        next = max(0.5,floor(aimed*16.0)/16.0);
    } else if t.smoothed < t.budget*0.7 {
        next = min(1.0,t.factor+0.0625);
    }
    if next != t.factor {
        t.factor = next;
        t.held = 0;
        t.smoothed = -1.0;
    }
}

// Main scene submissions only. Depth, motion, reflection, and inset
// passes reuse geometry without contributing more color draws.
struct DrawStats {
    // Scene setup, item collection, batching, resources, encoding.
    boundaries: i64[6] = [0;6],
    device_ms: f32[3] = [0.0;3],
    shadow_reused: i64 = 0,
    shadow_recorded: i64 = 0,
    instance_bytes: i64 = 0,
    instance_writes: i64 = 0,
    field_bytes: i64 = 0,
    field_writes: i64 = 0,
    calls: i64 = 0,
    meshlet_slots: i64 = 0,
    instanced: i64 = 0,
    instances: i64 = 0,
    triangles: i64 = 0,
    culled: i64 = 0,
    shadow_culled: i64 = 0,
    shadow_faces: i64 = 0, shadow_kept: i64 = 0,
    resident: i64 = 0,
    render_scale: f32 = 1.0,
    gpu_instances: i64 = 0,
    cull_input: i64 = 0,
    cull_upload: i64 = 0,
    instance_upload: i64 = 0,
    cluster_input: i64 = 0,
    cluster_upload: i64 = 0,
    tlas_input: i64 = 0,
    tlas_upload: i64 = 0,
    transformed: i64 = 0,
    probes: i64 = 0,
    rays: i64 = 0,
    scroll_in: i64 = 0,
}

struct DisplayCopy {
    encoded: u32 = 0,
    decode_layout: u32 = 0,
    decode_pipeline: u32 = 0,
    decode_groups: u32[2] = [0;2],
    settings: u32 = 0,
    pixels: u32 = 0,
    capture_layout: u32 = 0,
    capture_pipeline: u32 = 0,
    capture_groups: u32[2] = [0;2],
}

struct SizedResource {
    id: u32,
    camera: i64,
}

root struct GpuFrame {
    output_display: GpuDisplay = GpuDisplay {},
    drawing: u32 = G_RGBA8,
    peak: f32 = 1.0,
    capture: DisplayCopy = DisplayCopy {},
    video: VideoCache = VideoCache {},
    video_streams: VideoStream[>..] = [],
    video_bytes: u8[>..] = [],
    video_offsets: u32[>..] = [],
    stats: DrawStats = DrawStats {},
    native_bundles: bool = false,
    multi_draw: bool = false,
    clip_w: bool = false,
    ray_query: bool = false,
    storage_budget: u32 = G_STORAGE_BUDGET,
    ray_configured: bool = false, surfels: bool = false, neural_enabled: bool = false,
    neural_weights: u8[>..] = [],
    report_visibility: bool = false,
    timing: GpuTiming = GpuTiming {},
    history_only: bool = false,
    local_picture: bool = false,
    loading_assets: bool = false,
    settling: bool = false,
    bytes: u8[>..] = [],
    next_id: u32 = 1,
    texture_families: u32 = 0,
    open_images: bool = false,
    native_images: bool = false,
    native_overlap: bool = false,
    queue_frame: i64 = 0,
    pending_frame: i64 = 0,
    // The next picture can replace stats before this submission replies.
    pending_stats: DrawStats = DrawStats {},
    submission_failed: bool = false,
    loads: Preload = Preload {},
    discard_before: u32 = 0,
    trial: bool = false,
    preview: bool = false,
    atlas_image: u32 = 0,
    atlas_group: u32 = 0,
    atlas_revision: i64 = -1,
    streaming: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    // Scene attachments, post-processing surfaces and display output
    // can all have different dimensions.
    reversed_z: bool = false,
    scene_w: u32 = 0,
    scene_h: u32 = 0,
    post_w: u32 = 0,
    post_h: u32 = 0,
    sized: bool = false,
    camera: i64 = 0,
    resize_ids: SizedResource[>..] = [],
    unused_ids: u32[>..] = [],
    target: u32 = 0,
    console_target: u32 = 0,
    white: u32 = 0,
    previous: u32 = 0,
    linear: u32 = 0,
    mip_layout: u32 = 0,
    mip_color: u32 = 0,
    mip_data: u32 = 0,
    screen: u32 = 0,
    sprites: u32 = 0,
    sprite_layout: u32 = 0,
    flat_scene: u32 = 0,
    sprite_groups: SpriteBinding[>..] = [],
    programs: GpuProgram[>..] = [],
    images: GpuImage[>..] = [],
    camera_images: u32[>..] = [],
}

fn g_id(g: GpuFrame&) -> u32 {
    var id = g.next_id;
    if g.unused_ids.len > 0 { id = g.unused_ids.pop(); }
    else { g.next_id += 1; }
    if g.sized { g.resize_ids.push(SizedResource {id,g.camera}); }
    return id;
}

// Shadow maps have their own projection and always use forward depth.
fn g_nearer(g: const GpuFrame&) -> u32 { return if g.reversed_z { G_GREATER } else { G_LESS }; }
fn g_nearer_equal(g: const GpuFrame&) -> u32 { return if g.reversed_z { G_GEQUAL } else { G_LEQUAL }; }
fn g_farther(g: const GpuFrame&) -> u32 { return if g.reversed_z { G_LESS } else { G_GREATER }; }
fn g_depth_clear(g: const GpuFrame&) -> u32 { return if g.reversed_z { 0 } else { 0x3f800000 }; }
fn g_reverse_flag(g: const GpuFrame&) -> f32 { return if g.reversed_z { 1.0 } else { 0.0 }; }

fn scene_stamp(g: GpuFrame&, section: u32) {
    if g.timing.detail { g_stamp(g,section); }
}

fn g_stamp(g: GpuFrame&, section: u32) {
    if g.timing.active && g.camera == 0 { g_words(g,[G_STAMP,section]); }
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

fn g_grow_buffer(g: GpuFrame&, id: u32, capacity: i64&, needed: i64, usage: u32) {
    if needed <= capacity { return; }
    capacity = max(needed,min(capacity*2,134217728));
    g_words(g,[G_BUFFER,id,capacity as u32,usage]);
}

fn g_upload(g: GpuFrame&, buffer: u32, offset: u32, data: const u8[:]) {
    g_words(g,[G_UPLOAD,buffer,offset]);
    g_blob(g,data);
}

fn same_lanes(a: const f32[:], b: const f32[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if binary::bits_of_f32(a[i]) != binary::bits_of_f32(b[i]) { return false; }
    }
    return true;
}

// Upload complete changed records, merging gaps of up to four records.
// Compare complete lanes by bit pattern so NaNs and signed zeros match
// exactly. A replaced buffer needs a full write even when its rows match.
fn g_records<Flush>(g: GpuFrame&, id: u32, previous: f32[>..]&, data: const f32[:],
                    stride: i64, replaced: bool, base: i64 = 0) -> i64,i64 {
    if replaced { previous.clear(); }
    let common = min(previous.len,data.len);
    var starts: i64[32] = [0;32];
    var ends: i64[32] = [0;32];
    var runs: i64 = 0;
    var changed: i64 = 0;
    var at: i64 = 0;
    while at < data.len {
        let end = if at < common { at+stride } else { data.len };
        if end > common || !same_lanes(data[at..end],previous[at..end]) {
            if runs > 0 && at-ends[runs-1] <= 4*stride {
                changed += end-ends[runs-1];
                ends[runs-1] = end;
            } else {
                if runs == starts.len { runs += 1; break; }
                starts[runs] = at;
                ends[runs] = end;
                runs += 1;
                changed += end-at;
            }
        }
        at = end;
    }
    if runs > starts.len || (runs > 1 && changed > data.len*3/4) {
        runs = 1;
        starts[0] = 0;
        ends[0] = data.len;
        changed = data.len;
    }
    if runs == 1 && changed == data.len {
        previous.clear();
        previous.append(data);
    } else {
        previous.resize(data.len,0.0);
        for i in runs {
            for j in starts[i]..ends[i] { previous[j] = data[j]; }
        }
    }
    var writes: i64 = 0;
    for i in runs {
        var offset = starts[i];
        while offset < ends[i] {
            let end = min(offset+G_CHUNK/4,ends[i]);
            if g.bytes.len+4*(end-offset) > G_CHUNK { Flush(g); }
            g_upload(g,id,((base+offset)*4) as u32,bytes_of(data[offset..end]));
            writes += 1;
            offset = end;
        }
    }
    return changed*4,writes;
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
    if g.programs[key].unavailable { return 0; }
    if g.programs[key].shader == 0 {
        let span = assets.dependencies[key];
        let name = assets.dependency_names[span.start..span.start+span.len];
        var code: u8[>..] = [];
        if !load_wgsl(dir,name,code) { return 0; }
        let stages = vertex_stages(code);
        // Keep a failed material out of the command stream. The other
        // meshes can still be shown while the shader is being repaired.
        if !stages.vertex && !stages.persistent && !stages.instanced && !stages.skinned {
            write_stderr(str("shader ",name," has no vertex entry point\n"));
            g.programs[key].unavailable = true;
            return 0;
        }
        g.programs[key].stages = stages;
        g.programs[key].shader = g_shader(g,code);
    }
    return g.programs[key].shader;
}

fn g_screen_pipeline(g: GpuFrame&, program: u32, layout: u32, format: u32, samples: u32, blend: u32) -> u32 {
    let pipeline = g_id(g);
    g_words(g,[G_PIPELINE,pipeline,program]);
    g_blob(g,"vertex");
    g_words(g,[program]);
    g_blob(g,"fragment");
    g_words(g,[1,layout,0,4,G_CULL_NONE,1,samples,0,1,format,blend,15]);
    return pipeline;
}

fn g_fullscreen(g: GpuFrame&, target: u32, pipeline: u32, group: u32) {
    g_words(g,[G_BEGIN,1,target,0,2,0,0,0,0,0,G_SET_PIPELINE,pipeline,
               G_SET_GROUP,0,group,0,G_DRAW,3,1,0,0,G_END]);
}

// Ordinary images supply only the base level. Generate the remaining
// levels on the device, filtering color in linear space via the sRGB view.
fn g_image_mips(g: GpuFrame&, texture_id: u32, format: u32, levels: i64) {
    if g.mip_layout == 0 {
        g.mip_layout = g_id(g);
        g_words(g,[G_LAYOUT,g.mip_layout,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_SAMPLER,0,0]);
    }
    var pipeline = if format == G_SRGBA8 { g.mip_color } else { g.mip_data };
    if pipeline == 0 {
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/mipmaps.wgsl"));
        pipeline = g_screen_pipeline(g,shader,g.mip_layout,format,1,G_REPLACE);
        if format == G_SRGBA8 { g.mip_color = pipeline; } else { g.mip_data = pipeline; }
        g_words(g,[G_DROP,shader]);
    }
    var previous: u32 = 0;
    for i in levels {
        let current = g_id(g);
        g_words(g,[G_VIEW,current,texture_id,format,G_D2,1,i as u32,1,0,1]);
        if i > 0 {
            let group = g_bind_group(g,g.mip_layout,[previous,g.linear]);
            g_fullscreen(g,current,pipeline,group);
            g_words(g,[G_DROP,group,G_DROP,previous]);
        }
        previous = current;
    }
    g_words(g,[G_DROP,previous]);
}

// A GPU texture owns its pixels after the queue upload. Decode one
// image at a time, retaining only its device registrations. Small batches
// keep the command buffer bounded on platforms with a small data region.
// Render-to-texture feeds apply to world materials and light cookies.
// Sprite, decal and normal-map lookups still use the authored image.
fn g_material_image<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, key: i64, fallback: u32) -> u32 {
    if key >= 0 && key < g.camera_images.len && g.camera_images[key] != 0 {
        var video = false;
        for stream in g.video_streams { if stream.key == key { video = true; break; } }
        if !video { return g.camera_images[key]; }
    }
    return g_image<Flush>(g,dir,assets,key,false,fallback);
}

fn g_image<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, key: i64, linear: bool, fallback: u32) -> u32 {
    if key < 0 || key >= g.images.len || g.images[key].failed { return fallback; }
    let known = if linear { g.images[key].data } else { g.images[key].color };
    if known != 0 { return known; }
    var raw: u8[>..] = [];
    var pixels: u8[>..] = [];
    let span = assets.dependencies[key];
    if ends_with(assets.dependency_names[span.start..span.start+span.len],".y4m") { return fallback; }
    if !dependency_bytes(dir,assets,key,g.texture_families,raw) { g.images[key].failed = true; return fallback; }
    var staged = false;
    const if !WEB_GUEST {
        if g.native_images && raw.len > 0 && raw.len <= G_CHUNK {
            // Complete the previous upload before reusing the device's
            // staging buffer. Only an open stream accepts this request.
            if g.bytes.len != 0 { Flush(g); }
            staged = g.streaming;
        }
    }
    let tex = if staged { request_texture(raw) } else { load_texture(raw,pixels,g.texture_families) };
    if tex.levels == 0 { g.images[key].failed = true; return fallback; }
    var fmt = G_RGBA8;
    if tex.channels == 1 { fmt = G_R8; }
    if tex.channels == 2 { fmt = G_RG8; }
    if tex.compression != 0 {
        if (tex.width&3) != 0 || (tex.height&3) != 0 { g.images[key].failed = true; return fallback; }
        fmt = if tex.compression == KTX_BC { G_BC7 } else if tex.compression == KTX_ASTC { G_ASTC4 } else { G_ETC2 };
    }
    // Decals may request a persistent material image while building a
    // size-dependent group. Its mip generator is shared by all sizes.
    let sized = g.sized;
    g.sized = false;
    let id = g_id(g);
    let levels = if tex.generate_mips { mip_count(tex.width,tex.height) } else { tex.levels };
    var usage = G_TEX_UPLOAD|G_TEX_SAMPLE;
    if levels > tex.levels { usage |= G_TEX_DRAW; }
    // Build the mip chain once in the image's transfer function. Normals
    // and atlas factors read those same stored bytes through a linear view.
    let storage = if tex.srgb { fmt|G_SRGB_VIEW } else { fmt };
    let color_format = if tex.srgb { g_srgb_format(fmt) } else { fmt };
    g_words(g,[G_TEXTURE,id,tex.width as u32,tex.height as u32,1,levels as u32,1,storage,usage,G_D2]);
    if staged {
        g_words(g,[G_DECODED_TEXELS,id]);
    } else {
        for level in tex.levels {
            let side,w,h,stride = texel_layout(tex,level);
            let start = tex.offsets[level];
            var row: i64 = 0;
            while row < h {
                let count = if (h-row)*stride > G_CHUNK { G_CHUNK/stride } else { h-row };
                g_words(g,[G_TEXELS,id,level as u32,0,0,(row*side) as u32,w as u32,(count*side) as u32,stride as u32]);
                g_blob(g,pixels[start+row*stride..start+(row+count)*stride]);
                row += count;
                if g.bytes.len >= G_CHUNK { Flush(g); }
            }
        }
    }
    if levels > tex.levels { g_image_mips(g,id,color_format,levels); }
    var color = id;
    if tex.srgb {
        color = g_id(g);
        g_words(g,[G_VIEW,color,id,color_format,G_D2,1,0,levels as u32,0,1]);
    }
    g.sized = sized;
    if staged && raw.len >= G_PRELOAD_MIN { remember_load(g.loads,IMAGE_HINT|(key as u32)); }
    g.images[key].color = color;
    g.images[key].data = id;
    return if linear { id } else { color };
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
    g.sprite_groups.resize(assets.materials.len,SpriteBinding {});
    g.capture = DisplayCopy {};
    g.drawing = if g.output_display.space == 0 { G_RGBA8 } else { G_RGBA16F };
    g.peak = if g.output_display.space == 0 { 1.0 }
             else { (1.055*pow_pure(g.output_display.headroom as f64,1.0/2.4)-0.055) as! f32 };
    g.target = g_texture(g,g.width,g.height,g.drawing,G_TEX_DRAW|G_TEX_READ|G_TEX_UPLOAD|G_TEX_SAMPLE);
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

fn g_drop_sprite(g: GpuFrame&, id: i64) {
    let group = g.sprite_groups[id].group;
    if group == 0 { return; }
    g_words(g,[G_DROP,group]);
    g.unused_ids.push(group);
    g.sprite_groups[id] = SpriteBinding {};
}

// The device can reuse a numeric ID immediately after a resize. Remove
// bindings retaining the old view before returning that ID to the pool.
fn g_drop_sprite_scene(g: GpuFrame&, scene: u32) {
    for id in g.sprite_groups.len {
        if g.sprite_groups[id].scene == scene { g_drop_sprite(g,id); }
    }
}

fn g_prepare_sprite<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&,
                           id: i64, world: u32) -> bool {
    if id < 0 || id >= g.sprite_groups.len { return false; }
    if !assets.materials[id].loaded { return !g.trial; }
    let old = g.sprite_groups[id];
    let mat = assets.materials[id];
    if old.group == 0 {
        let shader = g_program(g,dir,assets,mat.shader_id);
        if shader == 0 { return false; }
    }
    if g.programs[mat.shader_id].sprite == 0 {
        let shader = g.programs[mat.shader_id].shader;
        let pipeline = g_id(g);
        g_words(g,[G_PIPELINE,pipeline,shader]);
        g_blob(g,"vertex");
        g_words(g,[shader]);
        g_blob(g,"fragment");
        // Sprite shaders generate triangles from vertex and instance IDs.
        g_words(g,[1,g.sprite_layout,0,4,G_CULL_NONE,1,1,0,1,g.drawing,G_ALPHA,15]);
        g.programs[mat.shader_id].sprite = pipeline;
    }
    // Filters consume the output of the preceding filter. Ordinary UI
    // sprites all see the same linear world, before post and overlays.
    var scene = world;
    if mat.scene_filter {
        if g.previous == 0 {
            g.previous = g_texture(g,g.width,g.height,g.drawing,G_TEX_SAMPLE|G_TEX_UPLOAD);
        }
        scene = g.previous;
    } else if !g.programs[mat.shader_id].stages.scene_binding {
        scene = g.white;
    } else if world == 0 {
        if g.flat_scene == 0 {
            g.flat_scene = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE);
        }
        scene = g.flat_scene;
    }
    if old.scene == scene { return true; }
    let image = g_image<Flush>(g,dir,assets,mat.texture_id,false,g.white);
    let group = if old.group == 0 { g_id(g) } else { old.group };
    g_bind(g,group,g.sprite_layout,[g.screen,g.sprites,image,g.linear,scene]);
    g.sprite_groups[id] = SpriteBinding {group,scene};
    return true;
}

fn g_prepare_sprites<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&,
                            packet: const f32[:], lay: const PacketLayout&, world: u32) -> bool {
    if lay.sprites_count == 0 { return true; }
    for i in lay.sprites_count {
        let mid = packet[lay.sprites_start + i*SPRITE_FLOATS + LANE_SPRITE_MATERIAL] as! i64;
        if !g_prepare_sprite<Flush>(g,dir,assets,mid,world) { write_stderr(str("cannot prepare sprite material ",mid,"\n")); return false; }
    }
    if world == 0 && g.flat_scene != 0 {
        // The 2D fast path skips the world pass. Its linear scene is
        // just the ungraded clear color at the internal resolution.
        g_words(g,[G_BEGIN,1,g.flat_scene,0,2]);
        g_floats(g,[packet[HDR_CLEAR],packet[HDR_CLEAR+1],packet[HDR_CLEAR+2],1.0]);
        g_words(g,[0,G_END]);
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
            g_words(g,[G_COPY,g.target,g.previous,g.width,g.height,0,0,
                G_BEGIN,1,g.target,0,1,0,0,0,0,0,G_SET_PIPELINE,g.programs[mat.shader_id].sprite,
                G_SET_GROUP,0,g.sprite_groups[mid].group,0,G_DRAW,6,1,0,i as u32,G_END]);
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
        if !assets.materials[mid].loaded || assets.materials[mid].scene_filter { first += count; continue; }
        let pipe = g.programs[assets.materials[mid].shader_id].sprite;
        g_words(g,[G_SET_PIPELINE,pipe,G_SET_GROUP,0,g.sprite_groups[mid].group,0,
                   G_DRAW,6,count as u32,0,first as u32]);
        first += count;
    }
    g_words(g,[G_END]);
}

fn g_adapter(name: u8[>..]&) -> bool {
    send_word(WINDOW_GPU);
    send_word(G_QUERY_ADAPTER);
    var header: u8[>..] = [];
    if !read_exact(header,4) { return false; }
    let size = binary::u32le(header,0) as i64;
    return size <= 8192 && read_exact(name,size);
}

fn g_chunk(g: GpuFrame&, more: bool) {
    if !g.streaming {
        send_word(if g.local_picture { WINDOW_GPU_LOCAL } else { WINDOW_GPU });
        if g.queue_frame != 0 { send_word(G_QUEUE_FRAME); }
    }
    let trial = if g.trial { G_TRIAL } else if g.preview && !g.streaming { G_PREVIEW } else { 0 };
    send_word((g.bytes.len as u32) | trial | (if more { G_MORE } else { 0 }));
    if g.bytes.len != 0 { write_stdout(g.bytes); }
    g.bytes.clear();
    g.streaming = more;
}

fn g_finish(g: GpuFrame&, width: i64, height: i64, pixels: u8[>..]&) -> bool {
    return g_read_bytes(g,width*height*4,pixels);
}

// The device scales and encodes direct presentation. For captures, encode
// the same picture offscreen, preserving scRGB precision or HDR10 packing.
// Only the converted sRGB copy crosses the four-byte-per-pixel boundary.
fn g_picture(g: GpuFrame&) {
    var image = g.target;
    const if !WEB_GUEST {
        if g.output_display.space != 0 && !g.local_picture { image = g_display_copy(g); }
    }
    g_words(g,[G_READ,image,g.width,g.height]);
}

fn g_display_copy(g: GpuFrame&) -> u32 {
    let mode = g.output_display.space-1;
    let overlay: i64 = if g.target == g.console_target { 1 } else { 0 };
    var image = g.target;
    if mode != 0 {
        if g.capture.encoded == 0 {
            let fmt = if g.output_display.space == G_HDR10 { G_RGB10A2 } else { G_RGBA16F };
            g.capture.encoded = g_texture(g,g.width,g.height,fmt,G_TEX_DRAW|G_TEX_SAMPLE);
            let layout = g_id(g);
            g.capture.decode_layout = layout;
            g_words(g,[G_LAYOUT,layout,2,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0]);
            let source = embed_file("../../crates/pen-render/src/shaders/decode.wgsl");
            let tag = "${fullscreen}";
            let at = find(source,tag);
            let shader = g_shader(g,str(source[..at],embed_file("../../crates/pen-render/src/shaders/fullscreen.wgsl"),
                                        source[at+tag.len..]));
            g.capture.decode_pipeline = g_screen_pipeline(g,shader,layout,fmt,1,G_REPLACE);
            g.capture.settings = g_buffer(g,16,G_BUF_UNIFORM);
            g_words(g,[G_UPLOAD,g.capture.settings,0,16]);
            g_floats(g,[g.output_display.white,if g.output_display.space == G_HDR10 { 1.0 } else { 0.0 },0.0,0.0]);
        }
        if g.capture.decode_groups[overlay] == 0 {
            g.capture.decode_groups[overlay] = g_bind_group(g,g.capture.decode_layout,[g.capture.settings,image]);
        }
        g_fullscreen(g,g.capture.encoded,g.capture.decode_pipeline,g.capture.decode_groups[overlay]);
        image = g.capture.encoded;
    }
    if g.capture.pixels == 0 {
        g.capture.pixels = g_texture(g,g.width,g.height,G_RGBA8,G_TEX_STORAGE|G_TEX_READ);
        let layout = g_id(g);
        g.capture.capture_layout = layout;
        g_words(g,[G_LAYOUT,layout,2,0,G_CS,G_BIND_IMAGE,G_D2,0,1,G_CS,G_BIND_WRITE,G_D2,G_RGBA8]);
        let source = embed_file("../../crates/pen/src/session/capture.wgsl");
        let shader = g_shader(g,str("const mode = ",mode,"u;\nconst white_nits: f32 = ",g.output_display.white,";\n",
                                    source[find(source,"@group")..]));
        g.capture.capture_pipeline = g_compute(g,shader,"main",[layout]);
    }
    if g.capture.capture_groups[overlay] == 0 {
        g.capture.capture_groups[overlay] = g_bind_group(g,g.capture.capture_layout,[image,g.capture.pixels]);
    }
    g_words(g,[G_DISPATCH,g.capture.capture_pipeline,1,g.capture.capture_groups[overlay],(g.width+7)/8,(g.height+7)/8,1]);
    return g.capture.pixels;
}

// Request the last submitted color target without drawing again. The
// previous submission already advanced temporal effects and GPU timers.
fn g_read_target(g: GpuFrame&, pixels: u8[>..]&) -> bool {
    g_picture(g);
    return g_finish(g,g.width,g.height,pixels);
}

fn g_read_bytes(g: GpuFrame&, count: i64, pixels: u8[>..]&) -> bool {
    g_chunk(g,false);
    flush_stdout();
    if g.queue_frame != 0 {
        g.pending_frame = g.queue_frame;
        g.pending_stats = g.stats;
        g.queue_frame = 0;
        return true;
    }
    if g.local_picture { return true; }
    var header: u8[>..] = [];
    if !read_exact(header,4) { return false; }
    if g.trial || g.history_only || g.timing.skip_pixels { return binary::u32le(header,0) == 1; }
    if binary::u32le(header,0) as i64 != count { return false; }
    return read_exact(pixels,count);
}

// Keep the full atlas resident. After the first upload send just the
// slots changed since the previous console presentation.
fn g_atlas(g: GpuFrame&, atlas: const ToolAtlas&) {
    if g.atlas_revision == atlas.revision { return; }
    if g.atlas_image == 0 {
        g.atlas_image = g_id(g);
        g.atlas_group = g_id(g);
    }
    if g.atlas_revision < atlas.opened {
        let w = atlas.info.width as u32;
        let h = atlas.info.height as u32;
        let fmt = if atlas.info.srgb { G_SRGBA8 } else { G_RGBA8 };
        g_words(g,[G_TEXTURE,g.atlas_image,w,h,1,1,1,fmt,G_TEX_UPLOAD|G_TEX_SAMPLE,G_D2]);
        g_texels(g,g.atlas_image,0,w,h,w*4,atlas.pixels);
        g_bind(g,g.atlas_group,g.sprite_layout,[g.screen,g.sprites,g.atlas_image,g.linear,g.white]);
    } else {
        for revision,slot in atlas.written {
            if revision <= g.atlas_revision { continue; }
            let x = (slot%SLOT_COLS)*SLOT_W;
            let y = (slot/SLOT_COLS)*SLOT_H;
            g_words(g,[G_TEXELS,g.atlas_image,0,0,x as u32,y as u32,SLOT_W as u32,SLOT_H as u32,
                       (4*SLOT_W) as u32,(4*SLOT_W*SLOT_H) as u32]);
            for row in SLOT_H {
                let at = ((y+row)*atlas.info.width+x)*4;
                g.bytes.append(atlas.pixels[at..at+SLOT_W*4]);
            }
        }
    }
    g.atlas_revision = atlas.revision;
}

// Compose over the completed game image. Keep the clean color target intact
// for ordinary shots and for new developer frames while the game is paused.
fn g_console<Flush>(g: GpuFrame&,atlas: const ToolAtlas&,dir: const u8[:],assets: const AssetStore&,p: const f32[:],
             lay: const PacketLayout&) -> bool {
    if g.target == 0 { return false; }
    g.bytes.clear();
    if lay.sprites_count == 0 {
        g_picture(g);
        return true;
    }
    if g.console_target == 0 {
        g.console_target = g_texture(g,g.width,g.height,g.drawing,G_TEX_DRAW|G_TEX_READ|G_TEX_UPLOAD|G_TEX_SAMPLE);
    }
    let clean = g.target;
    g.target = g.console_target;
    g_words(g,[G_COPY,clean,g.target,g.width,g.height,0,0]);
    let ready = g_prepare_sprites<Flush>(g,dir,assets,p,lay,g.white);
    if ready {
        // Only the console sees the atlas. Restore the game's original
        // sprite binding before the next presentation.
        let id = atlas.material;
        let active = atlas.info.levels > 0 && id >= 0 && id < g.sprite_groups.len;
        var original: u32 = 0;
        if active {
            original = g.sprite_groups[id].group;
            g_atlas(g,atlas);
            g.sprite_groups[id].group = g.atlas_group;
        }
        g_sprite_range(g,assets,p,lay,0,lay.sprites_count);
        if active { g.sprite_groups[id].group = original; }
        g_picture(g);
    }
    g.target = clean;
    if !ready { g.bytes.clear(); }
    return ready;
}
