// Display-space effects. Sharpen the image before game-authored filters,
// and apply film grain, lens flare and outlines after those filters.
import std;
import packets;
import gpu;
import gpu_wire;
import gpu_opaque;
import math_ext;
import scene_data;

struct GpuEffects {
    frame: u32 = 0,
    blit_layout: u32 = 0,
    blit_pipeline: u32 = 0,
    sharpen: u32 = 0,
    sharp_uniform: u32 = 0,
    sharp_group: u32 = 0,
    sharp_image: u32 = 0,
    sharp_blit: u32 = 0,
    fx: u32 = 0,
    fx_uniform: u32 = 0,
    fx_layout: u32 = 0,
    fx_group: u32 = 0,
    fx_image: u32 = 0,
    fx_input: u32 = 0,
    fx_depth: u32 = 0,
    fx_blit: u32 = 0,
}

fn post_sharpness(p: const f32[:]) -> f32 {
    if p[HDR_GRADE_SHARPNESS] > 0.0 { return min(p[HDR_GRADE_SHARPNESS],1.0); }
    if p[HDR_QUALITY_UPSCALE] == 0.0 { return 0.0; }
    let scale = p[HDR_QUALITY_SCALE];
    if scale >= 0.9 { return 0.25; }
    if scale >= 0.625 { return 0.65; }
    if scale >= 0.54 { return 0.75; }
    if scale >= 0.4 { return 0.85; }
    return 0.9;
}

fn post_has_fx(p: const f32[:]) -> bool {
    return p[HDR_GRADE_GRAIN] > 0.0 || p[HDR_GRADE_FLARE] > 0.0 || p[HDR_GRADE_OUTLINE_STRENGTH] > 0.0;
}

fn effects_blit(g: GpuFrame&, fx: GpuEffects&, image: u32) -> u32 {
    if fx.blit_layout == 0 {
        fx.blit_layout = g_id(g);
        g_words(g,[G_LAYOUT,fx.blit_layout,1,0,G_FS,G_BIND_IMAGE,G_D2,0]);
        var code: u8[>..] = [];
        sampled_shader(embed_file("../../crates/pen-render/src/shaders/backdrop.wgsl"),1,code);
        let shader = g_shader(g,code);
        fx.blit_pipeline = g_screen_pipeline(g,shader,fx.blit_layout,G_RGBA8,1,G_REPLACE);
    }
    return g_bind_group(g,fx.blit_layout,[image]);
}

fn effects_sharpen(g: GpuFrame&, fx: GpuEffects&, strength: f32, blit: bool) {
    if fx.sharpen == 0 {
        let layout = g_id(g);
        g_words(g,[G_LAYOUT,layout,3,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,
                   2,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F]);
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/upscale_rcas.wgsl"));
        fx.sharpen = g_compute(g,shader,"rcas_sharpen",[layout]);
        fx.sharp_image = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE);
        fx.sharp_uniform = g_buffer(g,16,G_BUF_UNIFORM);
        fx.sharp_group = g_bind_group(g,layout,[fx.sharp_uniform,g.target,fx.sharp_image]);
        fx.sharp_blit = effects_blit(g,fx,fx.sharp_image);
    }
    g_words(g,[G_UPLOAD,fx.sharp_uniform,0,16]);
    g_floats(g,[strength,0.0,0.0,0.0]);
    g_words(g,[G_DISPATCH,fx.sharpen,1,fx.sharp_group,(g.width+7)/8,(g.height+7)/8,1]);
    if blit { g_fullscreen(g,g.target,fx.blit_pipeline,fx.sharp_blit); }
}

fn effects_finish(g: GpuFrame&, fx: GpuEffects&, source: u32, depth: u32, p: const f32[:]) {
    if fx.fx == 0 {
        fx.fx_layout = g_id(g);
        g_words(g,[G_LAYOUT,fx.fx_layout,5,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,
                   2,G_CS,G_BIND_FLOAT,G_D2,0,3,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,4,G_CS,G_BIND_SAMPLER,0,0]);
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/post_fx.wgsl"));
        fx.fx = g_compute(g,shader,"post_fx",[fx.fx_layout]);
        fx.fx_image = g_texture(g,g.width,g.height,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE);
        fx.fx_uniform = g_buffer(g,144,G_BUF_UNIFORM);
        fx.fx_group = g_id(g);
        fx.fx_blit = effects_blit(g,fx,fx.fx_image);
    }
    if fx.fx_input != source || fx.fx_depth != depth {
        g_bind(g,fx.fx_group,fx.fx_layout,[fx.fx_uniform,source,depth,fx.fx_image,g.linear]);
        fx.fx_input = source;
        fx.fx_depth = depth;
    }
    var data: f32[36] = [0.0;36];
    let view = mat4_from_f32(p,HDR_PROJECTION);
    let inverse = mat4_inverse(view);
    write_matrix(data,0,inverse);
    let seed = ((fx.frame%4096) as f32)*0.618034;
    copy_lanes(data,16,[clamp_f32(p[HDR_GRADE_GRAIN],0.0,1.0),seed,
                        clamp_f32(p[HDR_GRADE_FLARE],0.0,2.0),0.85,
                        0.65,0.85,1.2,3.0,0.02,0.02,0.04,clamp_f32(p[HDR_GRADE_OUTLINE_STRENGTH],0.0,1.0),
                        0.15,0.45,1.0,0.1,200.0,0.0,0.0,1.0]);
    g_upload(g,fx.fx_uniform,0,bytes_of(data[..]));
    g_words(g,[G_DISPATCH,fx.fx,1,fx.fx_group,(g.width+7)/8,(g.height+7)/8,1]);
    g_fullscreen(g,g.target,fx.blit_pipeline,fx.fx_blit);
}
