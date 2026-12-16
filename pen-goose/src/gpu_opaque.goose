// Opaque color and nearest depth available while shading translucent surfaces.
import std;
import math_ext;
import packets;
import scene_data;
import gpu;
import gpu_wire;
import gpu_volume;
import gpu_sky;
import protocol;

struct OpaqueScene {
    diffuse_pipeline: u32 = 0,
    diffuse_groups: u32[2] = [0;2],
    diffuse_uniforms: u32[2] = [0;2],
    sky: PhysicalSky = PhysicalSky {},
    samples: u32 = 1,
    volume_image: u32 = 0,
    scene_group: u32 = 0,
    feedback: u32 = 0,
    feedback_group: u32 = 0,
    volume: GpuVolume = GpuVolume {},
    depth_view: u32 = 0,
    depth_pipeline: u32 = 0,
    depth_group: u32 = 0,
    mip_pipeline: u32 = 0,
    levels: i64 = 0,
    colors: u32[16] = [0;16],
    groups: u32[16] = [0;16],
    color: u32 = 0,
    nearest: u32 = 0,
    fog: u32 = 0,
    ao: u32 = 0,
    ao_uniform: u32 = 0,
    ao_group: u32 = 0,
    ao_pipeline: u32 = 0,
    bounce_pipeline: u32 = 0,
    bounce_layout: u32 = 0,
    bounce_group: u32 = 0,
    bounce_uniform: u32 = 0,
    bounce_input: u32 = 0,
    misted: u32 = 0,
    atmosphere: u32 = 0,
    atmosphere_layout: u32 = 0,
    atmosphere_group: u32 = 0,
    atmosphere_pipeline: u32 = 0,
    backdrop_group: u32 = 0,
    backdrop_pipeline: u32 = 0,
}

fn sampled_shader(g: const GpuFrame&, source: const u8[:], samples: u32, code: u8[>..]&) {
    sampled_variant(g,source,samples,code,if g.reversed_z { "depth <= 0.0" } else { "depth >= 1.0" },false);
}

fn sampled_variant(g: const GpuFrame&, source: const u8[:], samples: u32, code: u8[>..]&, empty: const u8[:], paint: bool) {
    var pos: i64 = 0;
    while pos < source.len {
        let start = find(source[pos..],"${");
        if start < 0 { code.append(source[pos..]); break; }
        code.append(source[pos..pos+start]);
        pos += start+2;
        let end = find(source[pos..],"}");
        if end < 0 { abort("unterminated depth shader replacement"); }
        let key = source[pos..pos+end];
        if key == "depth_texture" {
            if samples == 4 { code.append("texture_depth_multisampled_2d"); }
            else { code.append("texture_depth_2d"); }
        } else if key == "fullscreen" { code.append(embed_file("../../crates/pen-render/src/shaders/fullscreen.wgsl")); }
        else if key == "marks_texture" {
            if samples == 4 { code.append("texture_multisampled_2d<u32>"); }
            else { code.append("texture_2d<u32>"); }
        }
        else if key == "mark" { code.append("4"); }
        else if key == "kernel" {
            // Fixed 1 cm diffusion profile from subsurface.rs::kernel_wgsl.
            // RGB weights and fractional radius for the centre and seven pairs.
            code.append("const KERNEL = array<vec4f,8>(");
            code.append("vec4f(0.590051336, 0.723509658, 0.837093279, 0.000000000),");
            code.append("vec4f(0.124234400, 0.114689882, 0.067305831, 0.020408163),");
            code.append("vec4f(0.050354753, 0.013592408, 0.008508008, 0.081632653),");
            code.append("vec4f(0.014010698, 0.005687122, 0.003533168, 0.183673469),");
            code.append("vec4f(0.007612271, 0.002819516, 0.001563808, 0.326530612),");
            code.append("vec4f(0.004741929, 0.001131103, 0.000441108, 0.510204082),");
            code.append("vec4f(0.003098682, 0.000289924, 0.000091072, 0.734693878),");
            code.append("vec4f(0.000921600, 0.000035216, 0.000010366, 1.000000000)");
            code.append(");");
        }
        else if key == "init_depth" { code.append(if g.reversed_z { "1.0" } else { "0.0" }); }
        else if key == "far_op" { code.append(if g.reversed_z { "min" } else { "max" }); }
        else if key == "samples" { code.append(str(samples)); }
        else if key == "depth_sign" { code.append(if g.reversed_z { "-1.0" } else { "1.0" }); }
        else if key == "depth_clear" { code.append(if g.reversed_z { "0.0" } else { "1.0" }); }
        else if key == "sample_empty_cond" { code.append(if g.reversed_z { "sample_depth <= 0.0" } else { "sample_depth >= 1.0" }); }
        else if key == "nearer_op" { code.append(if g.reversed_z { "max" } else { "min" }); }
        else if key == "sample_param" {
            if samples == 4 { code.append(", @builtin(sample_index) sample_idx: u32"); }
        }
        else if key == "sample_arg" { code.append(if samples == 4 { "i32(sample_idx)" } else { "0" }); }
        else if key == "paint" { code.append(if paint { "true" } else { "false" }); }
        else if key == "empty_cond" { code.append(empty); }
        else if key == "share" { code.append(if samples == 4 { "0.25" } else { "1.0" }); }
        else if key == "common" { code.append(embed_file("../../crates/pen-render/src/shaders/atmosphere_common.wgsl")); }
        else if key == "volume" { code.append(embed_file("../../crates/pen-render/src/shaders/volume_common.wgsl")); }
        else { abort("unknown depth shader replacement"); }
        pos += end+1;
    }
}

fn atmosphere_enabled(p: const f32[:]) -> bool {
    return p[HDR_QUALITY_PHYSICAL_SKY] > 0.0 || p[HDR_QUALITY_OCCLUSION] > 0.0 || p[HDR_QUALITY_SKY] > 0.0 ||
           p[HDR_FOG_DENSITY] > 0.0 || p[HDR_CLOUDS_COVER] > 0.0 || fog_level(p) != 0;
}

fn opaque_enabled(p: const f32[:]) -> bool {
    return atmosphere_enabled(p) || p[HDR_QUALITY_SSGI] > 0.0;
}

fn prepare_bounce(g: GpuFrame&, o: OpaqueScene&, p: const f32[:], source: u32) {
    if o.bounce_pipeline == 0 {
        var code: u8[>..] = [];
        sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/ssgi.wgsl"),o.samples,code);
        let shader = g_shader(g,code);
        let ms: u32 = if o.samples > 1 { 1 } else { 0 };
        o.bounce_layout = g_id(g);
        g_words(g,[G_LAYOUT,o.bounce_layout,4,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
                   2,G_FS,G_BIND_DEPTH,G_D2,ms,3,G_FS,G_BIND_SAMPLER,0,0]);
        o.bounce_pipeline = g_screen_pipeline(g,shader,o.bounce_layout,G_RGBA16F,1,G_REPLACE);
        o.bounce_uniform = g_buffer(g,160,G_BUF_UNIFORM);
        o.bounce_group = g_id(g);
    }
    var input = source;
    if atmosphere_enabled(p) {
        if o.misted == 0 { o.misted = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW); }
        input = o.misted;
    }
    if o.bounce_input != input {
        o.bounce_input = input;
        g_bind(g,o.bounce_group,o.bounce_layout,[o.bounce_uniform,input,o.depth_view,g.linear]);
    }
    var data: f32[40] = [0.0;40];
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let inverse = mat4_inverse(proj);
    write_matrix(data,0,proj);
    write_matrix(data,16,inverse);
    let w = g.scene_w as f32;
    let h = g.scene_h as f32;
    copy_lanes(data,32,[3.5,1.6,0.75,96.0,w,h,1.0/w,1.0/h]);
    g_upload(g,o.bounce_uniform,0,bytes_of(data[..]));
}

fn opaque_init(g: GpuFrame&, o: OpaqueScene&, depth: u32, samples: u32,
               source: u32, volume: u32, blank: u32) {
    var code: u8[>..] = [];
    sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/opaque_depth.wgsl"),samples,code);
    let fs = g_shader(g,code);
    let layout = g_id(g);
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    g_words(g,[G_LAYOUT,layout,1,0,G_FS,G_BIND_DEPTH,G_D2,ms]);
    o.samples = samples;
    o.volume_image = volume;
    o.depth_view = g_id(g);
    g_words(g,[G_VIEW,o.depth_view,depth,G_DEPTH24,G_D2,3,0,1,0,1]);
    o.depth_pipeline = g_screen_pipeline(g,fs,layout,G_R32F,1,G_REPLACE);
    o.depth_group = g_bind_group(g,layout,[o.depth_view]);
    o.nearest = g_texture(g,g.scene_w,g.scene_h,G_R32F,G_TEX_DRAW|G_TEX_SAMPLE);
    o.scene_group = g_id(g);
    o.fog = g_buffer(g,512,G_BUF_UNIFORM);

    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/opaque_mip.wgsl"));
    let mip = g_id(g);
    g_words(g,[G_LAYOUT,mip,2,0,G_FS,G_BIND_IMAGE,G_D2,0,1,G_FS,G_BIND_SAMPLER,0,0]);
    o.mip_pipeline = g_screen_pipeline(g,shader,mip,G_RGBA16F,1,G_REPLACE);
    var size = max(g.scene_w,g.scene_h);
    while size > 0 { o.levels += 1; size >>= 1; }
    o.color = g_id(g);
    g_words(g,[G_TEXTURE,o.color,g.scene_w,g.scene_h,1,o.levels as u32,1,G_RGBA16F,
               G_TEX_UPLOAD|G_TEX_SAMPLE|G_TEX_DRAW|G_TEX_READ,G_D2]);
    for i in o.levels {
        o.colors[i] = g_id(g);
        g_words(g,[G_VIEW,o.colors[i],o.color,G_RGBA16F,G_D2,1,i as u32,1,0,1]);
        if i > 0 { o.groups[i] = g_bind_group(g,mip,[o.colors[i-1],g.linear]); }
    }
    code.clear();
    sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/occlusion.wgsl"),samples,code);
    let occ_shader = g_shader(g,code);
    let occ = g_id(g);
    g_words(g,[G_LAYOUT,occ,2,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_DEPTH,G_D2,ms]);
    o.ao = g_texture(g,(g.scene_w+1)/2,(g.scene_h+1)/2,G_R8,G_TEX_DRAW|G_TEX_SAMPLE);
    o.ao_uniform = g_buffer(g,160,G_BUF_UNIFORM);
    o.ao_group = g_bind_group(g,occ,[o.ao_uniform,o.depth_view]);
    o.ao_pipeline = g_screen_pipeline(g,occ_shader,occ,G_R8,1,G_REPLACE);

    code.clear();
    sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/atmosphere.wgsl"),samples,code);
    let air_shader = g_shader(g,code);
    o.atmosphere_layout = g_id(g);
    g_words(g,[G_LAYOUT,o.atmosphere_layout,10,
        0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
        2,G_FS,G_BIND_DEPTH,G_D2,ms,3,G_FS,G_BIND_IMAGE,G_D2,0,
        4,G_FS,G_BIND_SAMPLER,0,0,5,G_FS,G_BIND_UNIFORM,0,0,
        6,G_FS,G_BIND_IMAGE,G_D3,0,7,G_FS,G_BIND_IMAGE,G_D2,0,
        8,G_FS,G_BIND_IMAGE,G_D2,0,9,G_FS,G_BIND_IMAGE,G_D2,0]);
    o.atmosphere = g_buffer(g,224,G_BUF_UNIFORM);
    o.atmosphere_group = g_bind_group(g,o.atmosphere_layout,[
        o.atmosphere,source,o.depth_view,o.ao,g.linear,o.fog,volume,blank,blank,blank]);
    o.atmosphere_pipeline = g_screen_pipeline(g,air_shader,o.atmosphere_layout,G_RGBA16F,1,G_REPLACE);

    code.clear();
    sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/backdrop.wgsl"),samples,code);
    let back_shader = g_shader(g,code);
    let back = g_id(g);
    g_words(g,[G_LAYOUT,back,1,0,G_FS,G_BIND_IMAGE,G_D2,0]);
    o.backdrop_group = g_bind_group(g,back,[o.colors[0]]);
    o.backdrop_pipeline = g_screen_pipeline(g,back_shader,back,G_RGBA16F,samples,G_REPLACE);
}

fn atmosphere_uniform(data: f32[:], p: const f32[:], width: u32, height: u32) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = gpu_view_projection(proj,view);
    let unproject = mat4_inverse(vp);
    write_matrix(data,0,unproject);
    let camera = mat4_inverse(view);
    for i in 3 { data[16+i] = camera.m[12+i] as! f32; }
    data[19] = p[HDR_QUALITY_SKY];
    for i in 4 { copy_lanes(data,20+4*i,p[HDR_SKY_ZENITH+i*3..HDR_SKY_ZENITH+i*3+3]); }
    data[23] = p[HDR_SKY_NIGHT];
    if p[HDR_QUALITY_PHYSICAL_SKY] > 0.0 { physical_observer(data,p); }
    copy_lanes(data,36,p[HDR_LIGHT_COLOR..HDR_LIGHT_COLOR+3]);
    copy_lanes(data,40,p[HDR_CLEAR..HDR_CLEAR+3]);
    data[43] = 1.0;
    copy_lanes(data,44,p[HDR_FOG_RADIUS..HDR_FOG_HEIGHT+1]);
    if p[HDR_QUALITY_OCCLUSION] > 0.0 { data[47] = 0.8; }
    data[48] = width as f32;
    data[49] = height as f32;
    copy_lanes(data,52,p[HDR_CLOUDS_COVER..HDR_CLOUDS_DRIFT+2]);
}

fn fog_uniform(data: f32[:], p: const f32[:], a: const f32[:]) {
    copy_lanes(data,0,p[HDR_VIEW..HDR_VIEW+16]);
    for i in 3 {
        data[48+i] = max(p[HDR_FOG_ALBEDO+i],0.0);
        data[64+i] = p[HDR_SKY_SH0+i]*0.2820948;
    }
    data[51] = clamp_f32(p[HDR_FOG_ANISOTROPY],-0.95,0.95);
    copy_lanes(data,52,p[HDR_FOG_SUN..HDR_FOG_SKY+1]);
    data[55] = p[HDR_FOG_EDGE];
    copy_lanes(data,56,p[HDR_FOG_NOISE..HDR_FOG_NOISE_SCALE+1]);
    copy_lanes(data,60,p[HDR_FOG_DRIFT..HDR_FOG_DRIFT+3]);
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(proj,view);
    write_matrix(data,68,vp);
    copy_lanes(data,84,[p[HDR_PROJECTION+10],p[HDR_PROJECTION+14],p[HDR_PROJECTION+11],p[HDR_PROJECTION+15]]);
    data[88] = 1.0;
    if p[HDR_FOG_DENSITY] > 0.0 || p[HDR_CLOUDS_COVER] > 0.0 { data[89] = 1.0; }
    copy_lanes(data,92,a[16..44]);
    copy_lanes(data,120,a[44..47]);
    copy_lanes(data,124,a[52..56]);
}

fn opaque_prepare(g: GpuFrame&, o: OpaqueScene&, p: const f32[:], lay: const PacketLayout&,
                  scene_layout: u32, light_layout: u32, source: u32, blank: u32,
                  translucent: bool, traced: bool) -> bool {
    if p[HDR_QUALITY_SSGI] > 0.0 { prepare_bounce(g,o,p,source); }
    let level = fog_level(p);
    var rebound = false;
    var a: f32[56] = [0.0;56];
    atmosphere_uniform(a,p,g.scene_w,g.scene_h);
    if traced { a[47] = 0.0; }
    var fog: f32[128] = [0.0;128];
    fog_uniform(fog,p,a);
    if !translucent { fog[88] = 0.0; }
    if level > 0 {
        if o.volume.inject == 0 { volume_init(g,o.volume,scene_layout,light_layout); }
        if level != o.volume.level {
            volume_grid(g,o.volume,level,o.fog,o.atmosphere);
            o.volume_image = o.volume.integrated;
            rebound = true;
        }
        volume_uniform(g,o.volume,fog,a,p,lay);
    } else { o.volume.remembered = false; }
    if a[19] >= 2.0 {
        if sky_tables(g,o.sky,a,blank) { rebound = true; }
        if a[19] == 3.0 {
            if o.sky.clouds == 0 { cloud_init(g,o.sky,o.depth_view,o.samples); rebound = true; }
            cloud_parameters(g,o.sky,a);
        }
    }
    if rebound {
        let view = if o.sky.lut[2] == 0 { blank } else { o.sky.lut[2] };
        let clouds = if o.sky.clouds == 0 { blank } else { o.sky.clouds };
        let trans = if o.sky.lut[0] == 0 { blank } else { o.sky.lut[0] };
        g_bind(g,o.atmosphere_group,o.atmosphere_layout,[
            o.atmosphere,source,o.depth_view,o.ao,g.linear,o.fog,o.volume_image,view,clouds,trans]);
    }
    g_upload(g,o.atmosphere,0,bytes_of(a[..]));
    g_upload(g,o.fog,0,bytes_of(fog[..]));
    return rebound;
}

// Borrow mip zero of the opaque scene as scratch before it is
// populated for transmission. Both passes read the original stencil.
fn opaque_diffuse(g: GpuFrame&, o: OpaqueScene&, source: u32, depth: u32, p: const f32[:]) {
    if o.diffuse_pipeline == 0 {
        var code: u8[>..] = [];
        sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/subsurface.wgsl"),o.samples,code);
        let fs = g_shader(g,code);
        let ms: u32 = if o.samples > 1 { 1 } else { 0 };
        let layout = g_id(g);
        let marks = g_id(g);
        g_words(g,[G_LAYOUT,layout,4,0,G_FS,G_BIND_UNIFORM,0,0,1,G_FS,G_BIND_IMAGE,G_D2,0,
                   2,G_FS,G_BIND_DEPTH,G_D2,ms,3,G_FS,G_BIND_UINT,G_D2,ms,
                   G_VIEW,marks,depth,G_STENCIL,G_D2,2,0,1,0,1]);
        o.diffuse_pipeline = g_screen_pipeline(g,fs,layout,G_RGBA16F,1,G_REPLACE);
        for i in 2 {
            let input = if i == 0 { source } else { o.colors[0] };
            o.diffuse_uniforms[i] = g_buffer(g,96,G_BUF_UNIFORM);
            o.diffuse_groups[i] = g_bind_group(g,layout,[o.diffuse_uniforms[i],input,o.depth_view,marks]);
        }
    }
    var data: f32[24] = [0.0;24];
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let inverse = mat4_inverse(projection);
    write_matrix(data,0,inverse);
    let w = g.scene_w as f32;
    let h = g.scene_h as f32;
    copy_lanes(data,18,[0.01,0.0,w,h,1.0/w,1.0/h]);
    for i in 2 {
        data[16+i] = 1.0;
        g_upload(g,o.diffuse_uniforms[i],0,bytes_of(data[..]));
        data[16+i] = 0.0;
        g_fullscreen(g,if i == 0 { o.colors[0] } else { source },o.diffuse_pipeline,o.diffuse_groups[i]);
    }
}

fn opaque_occlusion(g: GpuFrame&, o: const OpaqueScene&, p: const f32[:]) {
    var data: f32[40] = [0.0;40];
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let inverse = mat4_inverse(proj);
    write_matrix(data,0,proj);
    write_matrix(data,16,inverse);
    let w = g.scene_w as f32;
    let h = g.scene_h as f32;
    copy_lanes(data,32,[0.95,1.5,0.04,g_reverse_flag(g),w,h,w/(((g.scene_w+1)/2) as f32),h/(((g.scene_h+1)/2) as f32)]);
    g_upload(g,o.ao_uniform,0,bytes_of(data[..]));
    g_fullscreen(g,o.ao,o.ao_pipeline,o.ao_group);
}

fn opaque_resolve(g: GpuFrame&, o: const OpaqueScene&, source: u32, color: u32, resolve: u32,
                  translucent: bool, p: const f32[:], traced: bool, diffused: bool) {
    if opaque_enabled(p) {
        let bounce = p[HDR_QUALITY_SSGI] > 0.0;
        if atmosphere_enabled(p) {
            if p[HDR_QUALITY_PHYSICAL_SKY] > 0.0 && p[HDR_CLOUDS_COVER] > 0.001 { cloud_march(g,o.sky); }
            if !traced && p[HDR_QUALITY_OCCLUSION] > 0.0 { opaque_occlusion(g,o,p); }
            g_fullscreen(g,if bounce { o.misted } else { o.colors[0] },o.atmosphere_pipeline,o.atmosphere_group);
        }
        if bounce { g_fullscreen(g,o.colors[0],o.bounce_pipeline,o.bounce_group); }
        if !translucent {
            g_words(g,[G_COPY,o.color,source,g.scene_w,g.scene_h,0,0]);
            return;
        }
        // Overwrite every sample with the same misted picture. Depth and
        // stencil stay intact until the translucent geometry has drawn.
        g_words(g,[G_BEGIN,1,color,resolve,2,0,0,0,0,0,G_SET_PIPELINE,o.backdrop_pipeline,
                   G_SET_GROUP,0,o.backdrop_group,0,G_DRAW,3,1,0,0,G_END]);
    } else {
        g_words(g,[G_COPY,source,o.color,g.scene_w,g.scene_h,0,0]);
        if (traced || diffused) && resolve != 0 {
            g_words(g,[G_BEGIN,1,color,resolve,2,0,0,0,0,0,G_SET_PIPELINE,o.backdrop_pipeline,
                       G_SET_GROUP,0,o.backdrop_group,0,G_DRAW,3,1,0,0,G_END]);
        }
    }
    if !traced { g_fullscreen(g,o.nearest,o.depth_pipeline,o.depth_group); }
    for i in 1..o.levels { g_fullscreen(g,o.colors[i],o.mip_pipeline,o.groups[i]); }
}
