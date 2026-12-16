// The fog grid stores in-scattered light and extinction in logarithmic
// depth slices. Alternate injection targets so history never aliases a write.
import std;
import packets;
import protocol;
import gpu;
import gpu_wire;
import scene_data;
import math_ext;

struct GpuVolume {
    level: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    slices: u32 = 0,
    inject: u32 = 0,
    integrate: u32 = 0,
    inject_layout: u32 = 0,
    integrate_layout: u32 = 0,
    inject_group: u32[2] = [0;2],
    integrate_group: u32[2] = [0;2],
    local: u32 = 0,
    injected: u32[2] = [0;2],
    integrated: u32 = 0,
    frame: u32 = 0,
    remembered: bool = false,
    distance: f32 = 0.0,
    previous: f32[16] = [0.0;16],
    position: f32[3] = [0.0;3],
}

fn fog_level(p: const f32[:]) -> u32 {
    if p[HDR_PROJECTION+11] >= -0.5 || p[HDR_FOG_DISTANCE] <= 0.0 ||
       (p[HDR_FOG_DENSITY] <= 0.0 && p[HDR_FOG_VOLUME_COUNT] == 0.0) { return 0; }
    if p[HDR_QUALITY_VOLUMETRICS] >= 2.0 { return 2; }
    if p[HDR_QUALITY_VOLUMETRICS] >= 1.0 { return 1; }
    return 0;
}

fn volume_init(g: GpuFrame&, v: GpuVolume&, scene: u32, lights: u32) {
    v.local = g_buffer(g,MAX_FOG_VOLUMES*64,G_BUF_STORAGE);
    v.inject_layout = g_id(g);
    v.integrate_layout = g_id(g);
    g_words(g,[G_LAYOUT,v.inject_layout,6,
        0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_UNIFORM,0,0,2,G_CS,G_BIND_STORAGE,0,0,
        3,G_CS,G_BIND_IMAGE,G_D3,0,4,G_CS,G_BIND_SAMPLER,0,0,5,G_CS,G_BIND_WRITE,G_D3,G_RGBA16F,
        G_LAYOUT,v.integrate_layout,3,0,G_CS,G_BIND_UNIFORM,0,0,1,G_CS,G_BIND_FLOAT,G_D3,0,
        2,G_CS,G_BIND_WRITE,G_D3,G_RGBA16F]);
    var code: u8[>..] = [];
    code.append(embed_file("../out/volume-scene.wgsl"));
    let shadows = embed_file("../../crates/pen-render/src/shaders/shadows.wgsl");
    let site = "let mode = u32(scene.cascades.z);";
    let at = find(shadows,site);
    if at < 0 { abort("missing volume shadow filter"); }
    code.append(shadows[0..at]);
    code.append("let mode = volume_filter(u32(scene.cascades.z));");
    code.append(shadows[at+site.len..]);
    code.append(embed_file("../../crates/pen-render/src/shaders/environment.wgsl"));
    code.append(embed_file("../../crates/pen-render/src/shaders/lights.wgsl"));
    code.append(embed_file("../../crates/pen-render/src/shaders/atmosphere_common.wgsl"));
    code.append(embed_file("../../crates/pen-render/src/shaders/volume_common.wgsl"));
    code.append(embed_file("../../crates/pen-render/src/shaders/volume_inject.wgsl"));
    let inject = g_shader(g,code);
    v.inject = g_compute(g,inject,"inject",[scene,v.inject_layout,lights]);
    code.clear();
    code.append(embed_file("../../crates/pen-render/src/shaders/volume_common.wgsl"));
    code.append(embed_file("../../crates/pen-render/src/shaders/volume_integrate.wgsl"));
    let integrate = g_shader(g,code);
    v.integrate = g_compute(g,integrate,"integrate",[v.integrate_layout]);
    v.integrated = g_id(g);
    for i in 2 {
        v.injected[i] = g_id(g);
        v.inject_group[i] = g_id(g);
        v.integrate_group[i] = g_id(g);
    }
}

fn volume_grid(g: GpuFrame&, v: GpuVolume&, level: u32, fog: u32, atmosphere: u32) {
    v.level = level;
    v.width = 80*level;
    v.height = 45*level;
    v.slices = 32*level;
    v.remembered = false;
    for i in 2 {
        g_words(g,[G_TEXTURE,v.injected[i],v.width,v.height,v.slices,1,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE,G_D3]);
    }
    g_words(g,[G_TEXTURE,v.integrated,v.width,v.height,v.slices+1,1,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE,G_D3]);
    for i in 2 {
        g_bind(g,v.inject_group[i],v.inject_layout,[fog,atmosphere,v.local,v.injected[1-i],g.linear,v.injected[i]]);
        g_bind(g,v.integrate_group[i],v.integrate_layout,[fog,v.injected[i],v.integrated]);
    }
}

fn halton_value(index: u32, base: u32) -> f32 {
    var n = index;
    var fraction: f32 = 1.0;
    var result: f32 = 0.0;
    while n > 0 {
        fraction /= base as f32;
        result += fraction*((n%base) as f32);
        n /= base;
    }
    return result-0.5;
}

fn volume_uniform(g: GpuFrame&, v: GpuVolume&, data: f32[:], a: const f32[:], p: const f32[:], lay: const PacketLayout&) {
    let distance = p[HDR_FOG_DISTANCE];
    var moved: f64 = 0.0;
    for i in 3 {
        let d = (a[16+i]-v.position[i]) as f64;
        moved += d*d;
        v.position[i] = a[16+i];
    }
    let limit = 0.1*(distance as f64);
    let history = v.remembered && distance == v.distance && moved <= limit*limit && p[HDR_EXPOSURE_CUT] == 0.0;
    var history_mode: f32 = 0.0;
    if history {
        history_mode = if same_lanes(v.previous,data[68..84]) { 2.0 } else { 1.0 };
        copy_lanes(data,16,v.previous);
    } else { copy_lanes(data,16,data[68..84]); }
    copy_lanes(v.previous,0,data[68..84]);
    v.remembered = true;
    v.distance = distance;
    let proj = HDR_PROJECTION;
    copy_lanes(data,32,[p[proj],p[proj+5],p[proj+8],p[proj+9]]);
    copy_lanes(data,36,[v.width as f32,v.height as f32,v.slices as f32,distance]);
    // The knee is distance / 64, so log(1 + distance / knee) is constant.
    copy_lanes(data,40,[distance/64.0,4.17438727,history_mode,0.9]);
    let tick = v.frame%16+1;
    copy_lanes(data,44,[halton_value(tick,2),halton_value(tick,3),halton_value(tick,5),(v.frame%4096) as f32]);
    data[58] = (1+v.level) as f32;
    data[59] = p[HDR_FOG_VOLUME_COUNT];
    data[63] = (v.level-1) as f32;
    data[67] = 1.0;
    data[89] = 1.0;
    let count = p[HDR_FOG_VOLUME_COUNT] as! i64;
    if count > 0 {
        g_words(g,[G_UPLOAD,v.local,0,(count*64) as u32]);
        for i in count {
            let at = lay.fog_start+i*FOG_VOLUME_FLOATS;
            g_floats(g,p[at+1..at+4]);
            g_floats(g,[p[at],max(p[at+4],0.0001),max(p[at+5],0.0001),max(p[at+6],0.0001),p[at+7]]);
            g_floats(g,p[at+8..at+11]);
            g_floats(g,[p[at+14],p[at+11],p[at+12],p[at+13],0.0]);
        }
    }
}

fn volume_dispatch(g: GpuFrame&, v: GpuVolume&, scene: u32, lights: u32) {
    let turn = (v.frame%2) as i64;
    g_words(g,[G_DISPATCH,v.inject,3,scene,v.inject_group[turn],lights,(v.width+3)/4,(v.height+3)/4,(v.slices+3)/4,
               G_DISPATCH,v.integrate,1,v.integrate_group[turn],(v.width+7)/8,(v.height+7)/8,1]);
    v.frame += 1;
}
