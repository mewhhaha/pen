// Device-resident physical atmosphere. The medium is constant in Pen's
// packet format. A changing observer or sun updates just the sky view.
import std;
import math;
import gpu;
import gpu_wire;
import packets;
import scene_data;

struct PhysicalSky {
    lut: u32[3] = [0;3],
    uniforms: u32[3] = [0;3],
    passes: u32[3] = [0;3],
    groups: u32[3] = [0;3],
    last: f32[7] = [0.0;7],
    clouds: u32 = 0,
    cloud_width: u32 = 0,
    cloud_height: u32 = 0,
    cloud_uniform: u32 = 0,
    cloud_group: u32 = 0,
    cloud_pipeline: u32 = 0,
}

fn physical_observer(a: f32[:], p: const f32[:]) {
    a[19] = if p[HDR_CLOUDS_COVER] > 0.001 { 3.0 } else { 2.0 };
    a[27] = max(0.002,0.2+a[17]*0.001);
    var square: f64 = 0.0;
    for i in 3 {
        let v = p[HDR_LIGHT_DIRECTION+i] as f64;
        square += v*v;
    }
    let distance = sqrt(square);
    if distance <= 1.0e-8 { copy_lanes(a,32,[0.0,1.0,0.0]); }
    else {
        for i in 3 { a[32+i] = (-(p[HDR_LIGHT_DIRECTION+i] as f64)/distance) as! f32; }
    }
}

fn sky_tables(g: GpuFrame&, sky: PhysicalSky&, a: const f32[:], blank: u32) -> bool {
    let widths: u32[3] = [256,32,192];
    let heights: u32[3] = [64,32,108];
    let first = sky.lut[0] == 0;
    if first {
        let module = g_shader(g,embed_file("../../crates/pen-render/src/shaders/atmosphere_lut.wgsl"));
        let layout = g_id(g);
        g_words(g,[G_LAYOUT,layout,5,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_IMAGE,G_D2,0,
                   2,G_CS,G_BIND_IMAGE,G_D2,0,3,G_CS,G_BIND_SAMPLER,0,0,4,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F]);
        let entry: const u8[:][3] = ["transmittance_lut","multiscatter_lut","sky_view_lut"];
        for i in 3 {
            sky.lut[i] = g_texture(g,widths[i],heights[i],G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE);
            sky.uniforms[i] = g_buffer(g,128,G_BUF_UNIFORM);
            sky.passes[i] = g_compute(g,module,entry[i],[layout]);
            let trans = if i > 0 { sky.lut[0] } else { blank };
            let scatter = if i == 2 { sky.lut[1] } else { blank };
            sky.groups[i] = g_bind_group(g,layout,[sky.uniforms[i],trans,scatter,g.linear,sky.lut[i]]);
        }
    }
    let key: f32[7] = [a[27],a[32],a[33],a[34],max(a[36],0.0),max(a[37],0.0),max(a[38],0.0)];
    if !first && sky.last[..] == key[..] { return false; }
    sky.last = key;
    for i in 3 {
        if i < 2 && !first { continue; }
        // Radii, Rayleigh and Mie coefficients, ozone, sun and ground.
        g_words(g,[G_UPLOAD,sky.uniforms[i],0,128]);
        g_floats(g,[6360.0,6460.0,key[0],8.0,0.005802,0.013558,0.0331,1.2,
                    0.003996,0.003996,0.003996,0.004440,0.000650,0.001881,0.000085,0.8,
                    key[1],key[2],key[3],0.999989,key[4],key[5],key[6],25.0,
                    0.22,0.24,0.20,15.0,widths[i] as f32,heights[i] as f32,256.0,64.0]);
        g_words(g,[G_DISPATCH,sky.passes[i],1,sky.groups[i],(widths[i]+7)/8,(heights[i]+7)/8,1]);
    }
    return first;
}

fn cloud_shader(samples: u32, code: u8[>..]&) {
    let shader = embed_file("../../crates/pen-render/src/shaders/clouds.wgsl");
    if samples == 1 { code.append(shader); return; }
    for line in split(shader,'\n') {
        if starts_with(line,"const DEPTH_SAMPLES:") { format(code,"const DEPTH_SAMPLES: i32 = ",samples,";\n"); }
        else if ends_with(line,"scene_depth: texture_depth_2d;") {
            code.append("@group(0) @binding(4) var scene_depth: texture_depth_multisampled_2d;\n");
        } else { code.append(line); code.push('\n'); }
    }
}

fn cloud_init(g: GpuFrame&, sky: PhysicalSky&, depth: u32, samples: u32) {
    var code: u8[>..] = [];
    cloud_shader(samples,code);
    let module = g_shader(g,code);
    let noise = g_id(g);
    let generator = g_id(g);
    let baking = g_id(g);
    g_words(g,[G_TEXTURE,noise,64,64,64,1,1,G_RGBA8,G_TEX_SAMPLE|G_TEX_STORAGE,G_D3,
               G_LAYOUT,generator,1,5,G_CS,G_BIND_WRITE,G_D3,G_RGBA8,
               G_GROUP,baking,generator,1,5,noise,0,0]);
    let bake = g_compute(g,module,"bake_noise",[generator]);
    g_words(g,[G_DISPATCH,bake,1,baking,16,16,16]);
    let layout = g_id(g);
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    g_words(g,[G_LAYOUT,layout,5,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_WRITE,G_D2,G_RGBA16F,
               2,G_CS,G_BIND_IMAGE,G_D3,0,3,G_CS,G_BIND_SAMPLER,0,0,4,G_CS,G_BIND_DEPTH,G_D2,ms]);
    sky.cloud_width = max(16,min(1024,g.scene_w/2));
    sky.cloud_height = max(16,min(1024,g.scene_h/2));
    sky.clouds = g_texture(g,sky.cloud_width,sky.cloud_height,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE);
    sky.cloud_uniform = g_buffer(g,192,G_BUF_UNIFORM);
    let repeat = g_sampler(g,2,2,2,0);
    sky.cloud_pipeline = g_compute(g,module,"main",[layout]);
    sky.cloud_group = g_bind_group(g,layout,[sky.cloud_uniform,sky.clouds,noise,repeat,depth]);
}

fn cloud_parameters(g: GpuFrame&, sky: const PhysicalSky&, a: const f32[:]) {
    g_words(g,[G_UPLOAD,sky.cloud_uniform,0,192]);
    g_floats(g,a[..19]);
    g_floats(g,[6360.0,a[32],a[33],a[34],min(a[52],1.0),max(a[36],0.0),max(a[37],0.0),max(a[38],0.0),0.65,
                0.28,0.36,0.48,1.5,a[53]*0.01,0.0,a[54]*0.01,4.0,
                sky.cloud_width as f32,sky.cloud_height as f32,0.35,0.8,32.0,45.0,0.001,0.2,
                1.0,g_reverse_flag(g),g.scene_w as f32,g.scene_h as f32]);
}

// Depth early-out sees this frame's occluders, before translucent draws.
fn cloud_march(g: GpuFrame&, sky: const PhysicalSky&) {
    g_words(g,[G_DISPATCH,sky.cloud_pipeline,1,sky.cloud_group,(sky.cloud_width+7)/8,(sky.cloud_height+7)/8,1]);
}
