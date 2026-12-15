// Temporal scene passes. Keep the unjittered camera and both pairs of
// history textures together. SSR reads the last resolved image before
// TAA writes the next one. Only the scene projection moves within a pixel.
import std;
import math;
import packets;
import math_ext;
import scene_data;
import gpu;
import gpu_wire;
import gpu_opaque;

struct LensPass {
    layout: u32 = 0,
    pipeline: u32 = 0,
    uniform: u32 = 0,
    group: u32 = 0,
    target: u32 = 0,
    input: u32 = 0,
    velocity: u32 = 0,
}

struct TemporalView {
    motion_map: u32 = 0,
    depth: u32 = 0,
    configured: bool = false,
    valid: bool = false,
    accumulated: bool = false,
    lighting: f32[3] = [0.0;3],
    upscale: f32 = 0.0,
    previous: Mat4 = Mat4 { m: [0.0;16] },
    current: Mat4 = Mat4 { m: [0.0;16] },
    offset: f32[2] = [0.0;2],
    phase: i64 = 0,
    phases: i64 = 8,
    read: i64 = 0,
    layer: i64 = 0,
    contacts: i64 = 0,
    layout: u32 = 0,
    pipeline: u32 = 0,
    uniform: u32 = 0,
    colors: u32[2] = [0;2],
    locks: u32[2] = [0;2],
    groups: u32[2] = [0;2],
    reactive: u32[2] = [0;2],
    velocity: u32[2] = [0;2],
    focus: LensPass = LensPass {},
    motion: LensPass = LensPass {},
}

fn screen_level(p: const f32[:]) -> i64 {
    if p[HDR_PROJECTION+11] >= -0.5 { return 0; }
    return min(2,p[HDR_QUALITY_SSR] as! i64);
}

fn temporal_enabled(p: const f32[:]) -> bool {
    return p[HDR_QUALITY_TAA] > 0.0 || p[HDR_QUALITY_UPSCALE] > 0.0 || screen_level(p) > 0;
}

fn motion_enabled(p: const f32[:]) -> bool {
    return p[HDR_QUALITY_EFFECTS] > 0.0 && p[HDR_MOTION_BLUR_STRENGTH] > 0.0 && p[HDR_MOTION_BLUR_MAX_RADIUS] > 0.0;
}

fn focus_enabled(p: const f32[:]) -> bool {
    return p[HDR_QUALITY_EFFECTS] > 0.0 && p[HDR_DOF_FOCUS_DISTANCE] > 0.0 &&
           p[HDR_DOF_APERTURE] > 0.0 && p[HDR_DOF_MAX_BLUR] > 0.0;
}

fn needs_history(p: const f32[:]) -> bool {
    return temporal_enabled(p) || motion_enabled(p);
}

fn temporal_cut(t: TemporalView&) {
    t.valid = false;
    t.accumulated = false;
    t.contacts = 0;
}

fn halton(index: i64, base: i64) -> f64 {
    var i = index;
    var fraction = 1.0;
    var value = 0.0;
    while i > 0 {
        fraction /= base as f64;
        value += fraction * ((i % base) as f64);
        i /= base;
    }
    return value;
}

// Returns whether the exposure meter must adapt to a change in lighting.
// Copy the packet only when jitter changes the scene projection. Guests,
// retained updates, recordings and packet hashes always see the original.
fn temporal_camera(t: TemporalView&, p: const f32[:], g: const GpuFrame&, moved: f32[>..]&) -> bool {
    let light = [p[HDR_QUALITY_RAY_TRACING],p[HDR_QUALITY_SSGI],p[HDR_QUALITY_DDGI]];
    let changed = t.configured && t.lighting[..] != light[..];
    if changed || p[HDR_EXPOSURE_CUT] != 0.0 || t.upscale != p[HDR_QUALITY_UPSCALE] { temporal_cut(t); }
    t.configured = true;
    t.lighting = light;
    t.upscale = p[HDR_QUALITY_UPSCALE];
    t.offset = [0.0;2];
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    t.current = mat4_mul(projection,view);
    if !temporal_enabled(p) { t.accumulated = false; return changed; }
    t.phase += 1;
    let ratio = (g.post_w as f64)/(g.scene_w as f64);
    t.phases = max(8,min(72,ceil(8.0*ratio*ratio) as! i64));
    if p[HDR_QUALITY_MSAA] == 4.0 { return changed; }
    let index = t.phase % t.phases + 1;
    let dx = (halton(index,2)-0.5)/(g.scene_w as f64);
    let dy = (halton(index,3)-0.5)/(g.scene_h as f64);
    t.offset = [dx as f32,dy as f32];
    moved.append(p);
    for column in 4 {
        let at = HDR_PROJECTION+4*column;
        let w = p[at+3] as f64;
        moved[at] = ((p[at] as f64)+2.0*dx*w) as f32;
        moved[at+1] = ((p[at+1] as f64)-2.0*dy*w) as f32;
    }
    return changed;
}

// Contact shadows and reflections share a forward-depth texture even
// when the primary camera uses reversed depth.
fn contact_projection(g: const GpuFrame&, p: const f32[:], result: f32[:]) {
    copy_lanes(result,0,p[HDR_PROJECTION..HDR_PROJECTION+16]);
    if g.reversed_z {
        for col in 4 { result[4*col+2] = result[4*col+3]-result[4*col+2]; }
    }
}

// Invert the same f32 view-projection matrix that the shaders read.
// Keeping extra precision before inversion moves distant history samples.
fn temporal_clip(proj: const Mat4&, view: const Mat4&) -> Mat4 {
    var clip = mat4_mul(proj,view);
    for &lane in clip.m { lane = (lane as! f32) as f64; }
    return clip;
}

fn screen_light(g: const GpuFrame&, sky: f32[:], t: const TemporalView&, p: const f32[:], frame: u32) {
    let level = screen_level(p);
    if level <= 0 { return; }
    let view = mat4_from_f32(p,HDR_VIEW);
    var projection: f32[16] = [0.0;16];
    contact_projection(g,p,projection);
    let proj = mat4_from_f32(projection,0);
    let clip = temporal_clip(proj,view);
    let inverse = mat4_inverse(clip);
    let ready: f32 = if t.accumulated && t.contacts >= 2 { 1.0 } else { 0.0 };
    let scale = level as f32;
    copy_lanes(sky,52,[16.0*scale,(frame % 16) as f32,0.04,20.0*scale,t.layer as f32,
                       (1-t.layer) as f32,ready,2.0+2.0*scale,projection[10],projection[14]]);
    write_matrix(sky,64,clip);
    write_matrix(sky,80,inverse);
    if t.accumulated { write_matrix(sky,96,t.previous); }
    else { write_matrix(sky,96,clip); }
}

fn history_image(g: GpuFrame&) -> u32 {
    return g_texture(g,g.post_w,g.post_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW|G_TEX_READ);
}

fn temporal_init(g: GpuFrame&, t: TemporalView&, samples: u32) {
    var code: u8[>..] = [];
    sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/taa.wgsl"),samples,code);
    let shader = g_shader(g,code);
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    t.layout = g_id(g);
    t.pipeline = g_id(g);
    g_words(g,[G_LAYOUT,t.layout,9,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
               2,G_FS,G_BIND_IMAGE,G_D2,0,3,G_FS,G_BIND_DEPTH,G_D2,ms,4,G_FS,G_BIND_SAMPLER,0,0,
               5,G_FS,G_BIND_IMAGE,G_D2,0,6,G_FS,G_BIND_IMAGE,G_D2,0,7,G_FS,G_BIND_STORAGE,0,0,
               8,G_FS,G_BIND_IMAGE,G_D2,0,G_PIPELINE,t.pipeline,shader]);
    g_blob(g,"vertex");
    g_words(g,[shader]);
    g_blob(g,"fragment");
    g_words(g,[1,t.layout,0,4,G_CULL_NONE,1,1,0,2,G_RGBA16F,G_REPLACE,15,G_RGBA16F,G_REPLACE,15]);
    t.uniform = g_buffer(g,176,G_BUF_UNIFORM);
    for i in 2 {
        if t.colors[i] == 0 { t.colors[i] = history_image(g); t.locks[i] = history_image(g); }
        t.groups[i] = g_id(g);
    }
}

fn temporal_resolve(g: GpuFrame&, t: TemporalView&, samples: u32, source: u32, depth: u32, velocity: u32,
                    opaque: u32, exposure: u32, inverse: const Mat4&) -> u32 {
    if t.pipeline == 0 { temporal_init(g,t,samples); }
    let i = t.read;
    let j = 1-i;
    let reactive = if opaque != 0 { opaque } else { source };
    if t.reactive[i] != reactive || t.velocity[i] != velocity {
        t.reactive[i] = reactive;
        t.velocity[i] = velocity;
        g_bind(g,t.groups[i],t.layout,[t.uniform,source,t.colors[i],depth,g.linear,velocity,reactive,exposure,t.locks[i]]);
    }
    var data: f32[44] = [0.0;44];
    write_matrix(data,0,inverse);
    if t.accumulated { write_matrix(data,16,t.previous); }
    else { write_matrix(data,16,t.current); }
    let reset: f32 = if t.accumulated { 0.0 } else { 1.0 };
    let split: f32 = if opaque != 0 { 1.0 } else { 0.0 };
    let w = g.post_w as f32;
    let h = g.post_h as f32;
    copy_lanes(data,32,[t.offset[0],t.offset[1],0.1,reset,w,h,g.scene_w as f32,g.scene_h as f32,g_reverse_flag(g),t.phases as f32,split,1.0-g_reverse_flag(g)]);
    g_upload(g,t.uniform,0,bytes_of(data[..]));
    g_words(g,[G_BEGIN,2,t.colors[j],0,2,0,0,0,0,t.locks[j],0,2,0,0,0,0,0,
               G_SET_PIPELINE,t.pipeline,G_SET_GROUP,0,t.groups[i],0,G_DRAW,3,1,0,0,G_END]);
    t.read = j;
    t.accumulated = true;
    return t.colors[j];
}

fn lens_draw(g: GpuFrame&, lens: LensPass&, samples: u32, source: u32, depth: u32, velocity: u32,
             data: const f32[:]) -> u32 {
    if lens.pipeline == 0 {
        var code: u8[>..] = [];
        let ms: u32 = if samples > 1 { 1 } else { 0 };
        lens.layout = g_id(g);
        if velocity == 0 {
            sampled_variant(g,embed_file("../../crates/pen-render/src/shaders/dof.wgsl"),samples,code,if g.reversed_z { "d <= 0.000001" } else { "d >= 0.999999" },false);
            g_words(g,[G_LAYOUT,lens.layout,4,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
                       2,G_FS,G_BIND_DEPTH,G_D2,ms,3,G_FS,G_BIND_SAMPLER,0,0]);
        } else {
            sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/motion_blur.wgsl"),samples,code);
            g_words(g,[G_LAYOUT,lens.layout,5,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
                       2,G_FS,G_BIND_IMAGE,G_D2,0,3,G_FS,G_BIND_DEPTH,G_D2,ms,4,G_FS,G_BIND_SAMPLER,0,0]);
        }
        let shader = g_shader(g,code);
        lens.pipeline = g_screen_pipeline(g,shader,lens.layout,G_RGBA16F,1,G_REPLACE);
        lens.target = history_image(g);
        lens.group = g_id(g);
        lens.uniform = g_buffer(g,(data.len*4) as u32,G_BUF_UNIFORM);
    }
    if lens.input != source || lens.velocity != velocity {
        if velocity == 0 { g_bind(g,lens.group,lens.layout,[lens.uniform,source,depth,g.linear]); }
        else { g_bind(g,lens.group,lens.layout,[lens.uniform,source,velocity,depth,g.linear]); }
        lens.input = source;
        lens.velocity = velocity;
    }
    g_upload(g,lens.uniform,0,bytes_of(data));
    g_fullscreen(g,lens.target,lens.pipeline,lens.group);
    return lens.target;
}

fn temporal_finish(g: GpuFrame&, t: TemporalView&, p: const f32[:], samples: u32, color: u32, depth: u32,
                   velocity: u32, opaque: u32, exposure: u32, resolved: u32) {
    if t.depth == 0 {
        t.depth = g_id(g);
        g_words(g,[G_VIEW,t.depth,depth,G_DEPTH24,G_D2,3,0,1,0,1]);
    }
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    let clip = temporal_clip(proj,view);
    let inverse = mat4_inverse(clip);
    let w = g.post_w as f32;
    let h = g.post_h as f32;
    var input = color;
    if temporal_enabled(p) {
        input = temporal_resolve(g,t,samples,input,t.depth,velocity,opaque,exposure,inverse);
    }
    if focus_enabled(p) {
        var data: f32[24] = [0.0;24];
        let unproject = mat4_inverse(proj);
        write_matrix(data,0,unproject);
        copy_lanes(data,16,p[HDR_DOF_FOCUS_DISTANCE..HDR_DOF_MAX_BLUR+1]);
        copy_lanes(data,20,[w,h,w/h,0.0]);
        input = lens_draw(g,t.focus,samples,input,t.depth,0,data);
    }
    if motion_enabled(p) {
        var data: f32[40] = [0.0;40];
        write_matrix(data,0,inverse);
        if t.valid { write_matrix(data,16,t.previous); data[35] = 1.0; }
        else { write_matrix(data,16,clip); }
        data[32] = p[HDR_MOTION_BLUR_STRENGTH];
        data[33] = p[HDR_MOTION_BLUR_MAX_RADIUS];
        let taps = p[HDR_MOTION_BLUR_SAMPLES];
        data[34] = if taps == 0.0 { 8.0 } else { clamp_f32(taps,4.0,32.0) };
        copy_lanes(data,36,[w,h,t.offset[0],t.offset[1]]);
        input = lens_draw(g,t.motion,samples,input,t.depth,velocity,data);
    }
    // The metering and bloom groups use the same scene handle across frames.
    if input != resolved { g_words(g,[G_COPY,input,resolved,g.post_w,g.post_h,0,0]); }
}
