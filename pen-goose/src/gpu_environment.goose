// Diffuse probes and image-based lighting. Cache the sky convolution until
// one of the three colors changes. Coefficients and tint can change each tick.
import std;
import packets;
import gpu;
import gpu_wire;
import gpu_opaque;
import scene_data;

struct GpuEnvironment {
    cube: u32 = 0,
    table_image: u32 = 0,
    probes: u32 = 0,
    faces: u32[36] = [0;36],
    uniforms: u32 = 0,
    group: u32 = 0,
    pipeline: u32 = 0,
    ready: bool = false,
    colors: f32[9] = [0.0;9],
    resident: f32[4] = [0.0;4],
    dirty: bool = false,
}

fn environment_init(g: GpuFrame&, env: GpuEnvironment&) {
    env.cube = g_id(g);
    g_words(g,[G_TEXTURE,env.cube,64,64,6,6,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW,G_CUBE]);
    env.table_image = g_texture(g,1152,256,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE|G_TEX_UPLOAD);
    env.probes = g_buffer(g,MAX_PROBES*PROBE_FLOATS*4,G_BUF_STORAGE);
    // Split-sum BRDF integration is independent of the game's sky.
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/environment_table.wgsl"));
    let pipeline = g_id(g);
    g_words(g,[G_PIPELINE,pipeline,shader]);
    g_blob(g,"vertex");
    g_words(g,[shader]);
    g_blob(g,"fragment");
    g_words(g,[0,0,4,G_CULL_NONE,1,1,0,1,G_RGBA16F,G_REPLACE,15,
               G_BEGIN,1,env.table_image,0,2,0,0,0,0,0,G_SCISSOR,0,0,32,32,G_SET_PIPELINE,pipeline,G_DRAW,3,1,0,0,G_END]);
}

fn environment_filter(g: GpuFrame&, env: GpuEnvironment&, p: const f32[:]) {
    var changed = !env.ready;
    for i in 9 {
        if env.colors[i] != p[HDR_SKY_ZENITH+i] { changed = true; }
        env.colors[i] = p[HDR_SKY_ZENITH+i];
    }
    if !changed { return; }
    if !env.ready {
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/environment_prefilter.wgsl"));
        let layout = g_id(g);
        g_words(g,[G_LAYOUT,layout,1,0,G_FS,G_BIND_UNIFORM,0,1]);
        env.pipeline = g_screen_pipeline(g,shader,layout,G_RGBA16F,1,G_REPLACE);
        env.uniforms = g_buffer(g,36*256,G_BUF_UNIFORM);
        env.group = g_id(g);
        g_words(g,[G_GROUP,env.group,layout,1,0,env.uniforms,0,64]);
        for i in 36 {
            env.faces[i] = g_id(g);
            g_words(g,[G_VIEW,env.faces[i],env.cube,G_RGBA16F,G_D2,1,(i/6) as u32,1,(i%6) as u32,1]);
        }
        env.ready = true;
    }
    var data: f32[2304] = [0.0;2304];
    for i in 36 {
        let level = i/6;
        let at = i*64;
        for c in 3 { copy_lanes(data,at+c*4,env.colors[c*3..c*3+3]); }
        data[at+12] = (i%6) as f32;
        data[at+13] = (level as f32)/5.0;
        data[at+14] = if level == 0 { 1.0 } else { 128.0 };
        data[at+15] = (64 >> level) as f32;
    }
    g_upload(g,env.uniforms,0,bytes_of(data[..]));
    for i in 36 {
        g_words(g,[G_BEGIN,1,env.faces[i],0,2,0,0,0,0,0,G_SET_PIPELINE,env.pipeline,
                   G_SET_GROUP,0,env.group,1,(i*256) as u32,G_DRAW,3,1,0,0,G_END]);
    }
}

fn environment_light(g: GpuFrame&, env: GpuEnvironment&, samples: const f32[:], sky: f32[:], p: const f32[:]) {
    if sky[39] > 0.0 { environment_filter(g,env,p); }
    if samples.len == 0 { return; }
    if env.dirty {
        g_upload(g,env.probes,0,bytes_of(samples));
        env.dirty = false;
    }
    for i in 4 { if p[HDR_PROBE_VOLUME_REVISION+i] != env.resident[i] { return; } }
    copy_lanes(sky,44,p[HDR_PROBE_VOLUME_ORIGIN..HDR_PROBE_VOLUME_ORIGIN+3]);
    sky[47] = p[HDR_PROBE_VOLUME_SPACING];
    copy_lanes(sky,48,p[HDR_PROBE_VOLUME_NX..HDR_PROBE_VOLUME_NX+3]);
    sky[51] = 1.0;
}
