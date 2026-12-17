// Screen-space light transport for 65009. Rasterize the emitter layer,
// trace far intervals first, then combine irradiance and sprite albedo.
import std;
import sha256;
import math;
import binary;
import math_ext;
import gpu;
import gpu_wire;

struct RadianceLevel {
    uniform: u32 = 0, group: u32 = 0,
    x: u32 = 0, y: u32 = 0,
}

struct Radiance2d {
    dirty: bool = true, rasterized: bool = false, emitter_hash: u64 = 0,
    scene: u32 = 0, albedo: u32 = 0, result: u32 = 0,
    emitters: u32 = 0, raster: u32 = 0, raster_group: u32 = 0,
    trace: u32 = 0, trace_layout: u32 = 0,
    levels: RadianceLevel[6] = [RadianceLevel {};6],
    spacing: u32 = 0, directions: u32 = 0, requested: u32 = 0, count: i64 = 0,
    packets: u32[2] = [0;2], capacity: i64[2] = [0;2],
    resolve: u32 = 0, resolve_group: u32 = 0, resolve_layout: u32 = 0, light: u32 = 0,
    composite: u32 = 0, composite_group: u32 = 0, weights: u32 = 0,
    copy: u32 = 0, overlay: u32 = 0, output_group: u32 = 0,
}

fn radiance_pipeline(g: GpuFrame&, layout: u32, code: const u8[:], format: u32, blend: u32) -> u32 {
    let shader = g_shader(g,code);
    let id = g_id(g);
    g_words(g,[G_PIPELINE,id,shader]); g_blob(g,"vs");
    g_words(g,[shader]); g_blob(g,"fs");
    g_words(g,[1,layout,0,4,G_CULL_NONE,1,1,0,1,format,blend,15,G_DROP,shader]);
    g.unused_ids.push(shader);
    return id;
}

fn radiance_init(g: GpuFrame&, rc: Radiance2d&) {
    rc.scene = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE);
    rc.albedo = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE);
    rc.light = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_STORAGE|G_TEX_SAMPLE);
    rc.result = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_STORAGE|G_TEX_SAMPLE);
    rc.emitters = g_buffer(g,4096*48,G_BUF_STORAGE);
    rc.weights = g_buffer(g,16,G_BUF_UNIFORM);
    let raster = g_id(g);
    let output = g_id(g);
    g_words(g,[G_LAYOUT,raster,2,0,G_VS,G_BIND_UNIFORM,0,0,1,G_VS,G_BIND_STORAGE,0,0,
               G_LAYOUT,output,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_SAMPLER,0,0]);
    rc.raster = radiance_pipeline(g,raster,embed_file("../out/light-emitters.wgsl"),G_RGBA16F,G_PREMULTIPLIED);
    rc.raster_group = g_bind_group(g,raster,[g.screen,rc.emitters]);
    rc.copy = radiance_pipeline(g,output,embed_file("../out/light-copy.wgsl"),g.drawing,G_REPLACE);
    rc.overlay = radiance_pipeline(g,output,embed_file("../out/light-overlay.wgsl"),g.drawing,G_PREMULTIPLIED);
    rc.output_group = g_bind_group(g,output,[rc.result,g.linear]);
    rc.trace_layout = g_id(g);
    rc.resolve_layout = g_id(g);
    let composite = g_id(g);
    g_words(g,[G_LAYOUT,rc.trace_layout,4,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,
               2,G_CS,G_BIND_STORAGE,0,0,3,G_CS,G_BIND_MUTABLE,0,0,
               G_LAYOUT,rc.resolve_layout,3,0,G_CS,G_BIND_UNIFORM,0,0,2,G_CS,G_BIND_STORAGE,0,0,
               4,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,
               G_LAYOUT,composite,4,4,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,5,G_CS,G_BIND_IMAGE,G_D2,0,
               6,G_CS,G_BIND_IMAGE,G_D2,0,7,G_CS,G_BIND_UNIFORM,0,0]);
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/render2d_rc2d.wgsl"));
    rc.trace = g_compute(g,shader,"trace_cascade",[rc.trace_layout]);
    rc.resolve = g_compute(g,shader,"resolve_cascade",[rc.resolve_layout]);
    rc.composite = g_compute(g,shader,"composite_irradiance",[composite]);
    rc.resolve_group = g_id(g);
    rc.composite_group = g_id(g);
    g_words(g,[G_GROUP,rc.composite_group,composite,4,4,rc.result,0,0,5,rc.light,0,0,
               6,rc.albedo,0,0,7,rc.weights,0,0]);
    for i in 2 { rc.packets[i] = g_id(g); }
}

fn radiance_grid(g: GpuFrame&, rc: Radiance2d&, config: const f32[:]) -> bool {
    let spacing = clamp_f64((config[0] as f64)+0.5,1.0,64.0) as! u32;
    let directions = clamp_f64((config[1] as f64)+0.5,1.0,64.0) as! u32;
    let requested = clamp_f64((config[2] as f64)+0.5,0.0,6.0) as! u32;
    if spacing == rc.spacing && directions == rc.directions && requested == rc.requested { return true; }
    let count: i64 = if requested == 0 { 6 } else { requested as i64 };
    let diagonal = sqrt(((g.width*g.width+g.height*g.height) as f64)) as f32;
    var start: f32 = 0.0;
    var length = (2*spacing) as f32;
    var size: i64 = 0;
    var params: u32[72] = [0;72];
    var levels: i64 = 0;
    for i in count {
        let step = spacing<<(i as u32);
        let dirs = directions<<((2*i) as u32);
        let width = (g.width+step-1)/step;
        let height = (g.height+step-1)/step;
        let reach = diagonal+(step as f32)*1.41421356237;
        var end = start+length;
        let last = i+1 == count || (requested == 0 && end >= reach);
        if last { end = max(end,reach); }
        let bytes = (width as i64)*(height as i64)*(dirs as i64)*16;
        if bytes > 134217728 { return false; }
        size = max(size,bytes);
        let row: u32[12] = [width,height,dirs,binary::bits_of_f32(step as f32),
            (width+1)/2,(height+1)/2,if last { 0 } else { dirs*4 },binary::bits_of_f32((step*2) as f32),
            binary::bits_of_f32(start),binary::bits_of_f32(end),0,0];
        for j in 12 { params[i*12+j] = row[j]; }
        levels += 1;
        if last { break; }
        start = end;
        length *= 4.0;
    }
    for i in 2 { g_grow_buffer(g,rc.packets[i],rc.capacity[i],size,G_BUF_STORAGE); }
    for i in levels {
        var level = rc.levels[i];
        if level.uniform == 0 {
            level.uniform = g_buffer(g,48,G_BUF_UNIFORM);
            level.group = g_id(g);
        }
        let row = params[i*12..i*12+12];
        let groups = (row[0]*row[1]*row[2]+63)/64;
        level.x = min(groups,65535);
        level.y = (groups+level.x-1)/level.x;
        g_upload(g,level.uniform,0,bytes_of(row));
        g_bind(g,level.group,rc.trace_layout,[level.uniform,rc.scene,rc.packets[1-i%2],rc.packets[i%2]]);
        rc.levels[i] = level;
    }
    g_words(g,[G_GROUP,rc.resolve_group,rc.resolve_layout,3,0,rc.levels[0].uniform,0,0,
               2,rc.packets[0],0,0,4,rc.light,0,0]);
    rc.dirty = true;
    rc.count = levels;
    rc.spacing = spacing;
    rc.directions = directions;
    rc.requested = requested;
    return true;
}

fn radiance_emit(g: GpuFrame&, rc: Radiance2d&, emitters: const f32[:]) {
    var hash = fnv1a_init();
    for x in emitters { hash = fnv1a_lane(hash,x); }
    if rc.rasterized && rc.emitter_hash == hash { return; }
    rc.emitter_hash = hash;
    rc.rasterized = true;
    rc.dirty = true;

    let n = emitters.len/9;
    if n > 0 {
        var items: f32[>..] = [];
        for i in n {
            let e = emitters[i*9..i*9+9];
            let rect = e[0] > 0.5;
            items.append([e[1],e[2],if rect { e[3] } else { max(e[3],0.0) },if rect { e[4] } else { 0.0 }]);
            items.append(e[5..9]);
            items.append([binary::f32_of_bits(if rect { 1 } else { 0 }),0.0,0.0,0.0]);
        }
        g_upload(g,rc.emitters,0,bytes_of(items[..]));
    }
    g_words(g,[G_BEGIN,1,rc.scene,0,2,0,0,0,0,0]);
    if n > 0 {
        g_words(g,[G_SET_PIPELINE,rc.raster,G_SET_GROUP,0,rc.raster_group,0,G_DRAW,6,n as u32,0,0]);
    }
    g_words(g,[G_END]);
}

fn radiance_finish(g: GpuFrame&, rc: Radiance2d&, config: const f32[:], opaque: bool) {
    // The light field depends on the emitter layer and grid. Camera motion,
    // albedo and display weights only affect the final composition.
    let x = (g.width+7)/8;
    let y = (g.height+7)/8;
    if rc.dirty {
        for j in rc.count {
            let level = rc.levels[rc.count-1-j];
            g_words(g,[G_DISPATCH,rc.trace,1,level.group,level.x,level.y,1]);
        }
        g_words(g,[G_DISPATCH,rc.resolve,1,rc.resolve_group,x,y,1]);
        rc.dirty = false;
    }
    g_words(g,[G_UPLOAD,rc.weights,0,16]);
    g_floats(g,[max(config[3],0.0),max(config[4],0.0),max(config[5],0.0),if opaque { 0.0 } else { 1.0 }]);
    g_words(g,[G_DISPATCH,rc.composite,1,rc.composite_group,x,y,1,
               G_BEGIN,1,g.target,0,1,0,0,0,0,0,G_SET_PIPELINE,if opaque { rc.copy } else { rc.overlay },
               G_SET_GROUP,0,rc.output_group,0,G_DRAW,3,1,0,0,G_END]);
}
