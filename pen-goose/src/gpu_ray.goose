// Native and browser players share the ray grid and lighting passes.
import std;
import packets;
import protocol;
import gpu;
import gpu_neural;
import gpu_wire;
import gpu_reservoir;
import gpu_velocity;
import gpu_ddgi;
import math_ext;
import scene_data;
import ray_scene;

struct LightingStage {
    layout: u32 = 0, pipeline: u32 = 0,
    group: u32 = 0, uniform: u32 = 0,
}

struct VarianceFilter {
    temporal: LightingStage = LightingStage {},
    wavelet: LightingStage[3] = [LightingStage {};3],
    colors: u32[3] = [0;3], moments: u32[2] = [0;2],
    shadows: u32[3] = [0;3], bounce: u32[3] = [0;3],
    history: i64 = 0,
}

struct RayLighting {
    w: u32 = 0, h: u32 = 0,
    // The same passes over the thin G-buffer, before the scene is drawn.
    early_sync: LightingStage = LightingStage {}, early_prep: LightingStage = LightingStage {},
    sync: LightingStage = LightingStage {}, trace: LightingStage = LightingStage {},
    prep: LightingStage = LightingStage {}, composite: LightingStage = LightingStage {},
    lights: u32 = 0, empty_cache: u32 = 0, cache_params: u32 = 0,
    depth: u32 = 0, normal: u32 = 0, diffuse: u32 = 0,
    visibility: u32 = 0, reflection: u32 = 0, indirect: u32 = 0,
    z: u32[2] = [0;2], normals: u32[2] = [0;2], motion: u32 = 0,
    reservoirs: Reservoirs = Reservoirs {},
    direct: bool = false,
    surfels: bool = false, neural_enabled: bool = false,
    use_neural: bool = false, neural: NeuralFilter = NeuralFilter {},
    filter: VarianceFilter = VarianceFilter {}, gloss: VarianceFilter = VarianceFilter {},
    shadows: VarianceFilter = VarianceFilter {},
    shader: u32 = 0, side: i64 = 0,
    active: bool = false, remembered: bool = false, probes: bool = false,
    tier: i64 = 0, occlusion: bool = false,
    previous: f32[16] = [0.0;16], light: f32[16] = [0.0;16], offset: f32[2] = [0.0;2],
}

fn ray_stage(g: GpuFrame&, shader: u32, entry: const u8[:], size: i64, kinds: const u32[:], arrays: u32) -> LightingStage {
    let layout = g_id(g);
    let visibility = if entry.len == 0 { G_FS } else { G_CS };
    g_words(g,[G_LAYOUT,layout,kinds.len as u32]);
    // Storage images default to RGBA16F. Depth and lightmaps use 32-bit
    // floats. The array mask selects layered SVGF images.
    for binding,i in kinds {
        var kind = binding;
        var dim: u32 = 0;
        var format: u32 = 0;
        if kind == G_R32F || kind == G_RGBA32F { format = kind; kind = G_BIND_WRITE; }
        else if kind == G_BIND_WRITE { format = G_RGBA16F; }
        if kind == G_BIND_WRITE || kind == G_BIND_FLOAT || kind == G_BIND_DEPTH {
            dim = if (arrays & (1 << (i as u32))) != 0 { G_ARRAY } else { G_D2 };
        }
        g_words(g,[i as u32,visibility,kind,dim,format]);
    }
    let uniform: u32 = if size > 0 { g_buffer(g,size,G_BUF_UNIFORM) } else { 0 };
    var stage = LightingStage { layout: layout, group: g_id(g), uniform: uniform };
    if entry.len > 0 { stage.pipeline = g_compute(g,shader,entry,[layout]); }
    return stage;
}

fn ray_image(g: GpuFrame&, w: u32, h: u32, array: bool) -> u32 {
    let id = g_id(g);
    let layers: u32 = if array { 3 } else { 1 };
    let dim = if array { G_ARRAY } else { G_D2 };
    g_words(g,[G_TEXTURE,id,w,h,layers,1,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_STORAGE,dim]);
    return id;
}

fn filter_init(g: GpuFrame&, f: VarianceFilter&, shader: u32, w: u32, h: u32, multi: bool) {
    let t = G_BIND_FLOAT;
    let u = G_BIND_UNIFORM;
    let o = G_BIND_WRITE;
    for i in 3 {
        f.colors[i] = ray_image(g,w,h,multi);
        if i < 2 { f.moments[i] = ray_image(g,w,h,multi); }
        if multi {
            f.shadows[i] = g_id(g);
            f.bounce[i] = g_id(g);
            g_words(g,[G_VIEW,f.shadows[i],f.colors[i],G_RGBA16F,G_D2,1,0,1,0,1,
                       G_VIEW,f.bounce[i],f.colors[i],G_RGBA16F,G_D2,1,0,1,1,1]);
        }
    }
    if multi {
        f.temporal = ray_stage(g,shader,"svgf_temporal_multi",80,[u,t,t,t,t,t,t,t,t,t,t,o,o],0x1830);
        f.wavelet[0] = ray_stage(g,shader,"svgf_atrous_multi",80,[u,t,t,t,o],0x12);
    } else {
        f.temporal = ray_stage(g,shader,"svgf_temporal",48,[u,t,t,t,t,t,t,t,t,o,o],0);
        f.wavelet[0] = ray_stage(g,shader,"svgf_atrous",48,[u,t,t,t,o,t],0);
    }
    for i in 1..3 {
        let first = f.wavelet[0];
        let size: i64 = if multi { 80 } else { 48 };
        f.wavelet[i] = LightingStage { layout: first.layout, pipeline: first.pipeline,
                                      group: g_id(g), uniform: g_buffer(g,size,G_BUF_UNIFORM) };
    }
}

fn ray_shader(g: GpuFrame&) -> u32 {
    let source = embed_file("../../crates/pen-render/src/shaders/tlas_raytrace.wgsl");
    let cache = embed_file("../../crates/pen-render/src/shaders/sharc.wgsl");
    var code: u8[>..] = [];
    code.append(traversal_source(g.ray_query));
    code.append("\n");
    code.append(cache[..find(cache,"// __SHARC_LOOKUP__")]);
    code.append(embed_file("sharc_read.wgsl"));
    traversal_shader(code,source,g.ray_query);
    return g_shader(g,code);
}

// The largest reservoir uses 64 bytes per ray. Keep the same divisor
// along both axes so odd viewports and reduced grids cover every pixel.
fn ray_grid(width: u32, height: u32, budget: u32, tier: i64) -> u32,u32 {
    let capacity = max(budget/64,1);
    var divisor: u32 = if tier >= 3 || (width <= 128 && height <= 128) { 1 } else { 2 };
    while true {
        let w = (width+divisor-1)/divisor;
        let h = (height+divisor-1)/divisor;
        if w*h <= capacity { return w,h; }
        divisor += 1;
    }
}

fn ray_init(g: GpuFrame&, r: RayLighting&, tier: i64) {
    r.w,r.h = ray_grid(g.scene_w,g.scene_h,g.storage_budget,tier);
    let w = r.w;
    let h = r.h;
    let t = G_BIND_FLOAT;
    let o = G_BIND_WRITE;
    let u = G_BIND_UNIFORM;
    let s = G_BIND_STORAGE;
    let z = G_BIND_DEPTH;
    r.surfels = g.surfels;
    r.neural_enabled = g.neural_enabled;
    r.use_neural = g.neural_enabled && neural_fits(w,h,g.storage_budget);
    r.depth = g_texture(g,w,h,G_R32F,G_TEX_STORAGE|G_TEX_SAMPLE);
    r.normal = ray_image(g,w,h,false);
    r.diffuse = ray_image(g,w,h,false);
    r.visibility = ray_image(g,w,h,false);
    r.reflection = ray_image(g,w,h,false);
    r.indirect = ray_image(g,w,h,false);
    r.motion = ray_image(g,w,h,false);
    for i in 2 {
        r.z[i] = ray_image(g,w,h,false);
        r.normals[i] = ray_image(g,w,h,false);
    }
    r.lights = g_buffer(g,64*48,G_BUF_STORAGE);
    r.empty_cache = g_buffer(g,64,G_BUF_STORAGE|G_BUF_UNIFORM);
    r.cache_params = g_buffer(g,64,G_BUF_UNIFORM);
    let sync = g_shader(g,embed_file("../../crates/pen-render/src/shaders/gbuf_sync.wgsl"));
    r.sync = ray_stage(g,sync,"sync_gbuf",96,[u,t,z,t,t,o,o,G_R32F],0);
    r.early_sync = ray_stage(g,sync,"sync_thin",96,[u,t,z,t,t,o,o,G_R32F],0);
    let trace = ray_shader(g);
    r.trace = ray_stage(g,trace,"trace_scene",208,[u,traversal_binding(g.ray_query),s,s,s,t,o,o,o,s,s,t,t,s,s,u],0);
    let prep = g_shader(g,embed_file("../../crates/pen-render/src/shaders/svgf_prep.wgsl"));
    r.prep = ray_stage(g,prep,"prep",176,[u,t,o,o,o,t,t,t,t],0);
    r.early_prep = LightingStage { layout: r.prep.layout, pipeline: r.prep.pipeline,
                                   group: g_id(g), uniform: g_buffer(g,176,G_BUF_UNIFORM) };
    r.shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/svgf.wgsl"));
    filter_init(g,r.filter,r.shader,w,h,true);
    let comp = g_shader(g,embed_file("../../crates/pen-render/src/shaders/rt_combined.wgsl"));
    r.composite = ray_stage(g,comp,"",32,[t,t,t,t,u,t,t,z],0);
    r.composite.pipeline = g_id(g);
    g_words(g,[G_PIPELINE,r.composite.pipeline,comp]);
    g_blob(g,"vs");
    g_words(g,[comp]);
    g_blob(g,"fs_combined");
    g_words(g,[1,r.composite.layout,0,4,G_CULL_NONE,1,1,0,1,G_RGBA16F,G_PREMULTIPLIED,7]);
}

fn ray_dispatch(g: GpuFrame&, stage: const LightingStage&, w: u32, h: u32, ids: const u32[:]) {
    g_bind(g,stage.group,stage.layout,ids);
    g_words(g,[G_DISPATCH,stage.pipeline,1,stage.group,(w+7)/8,(h+7)/8,1]);
}

enum FilterKind {
    Diffuse,
    Gloss,
    Shadows,
}

fn ray_filter(g: GpuFrame&, f: VarianceFilter&, r: const RayLighting&, kind: FilterKind, reset: bool, stable: bool) -> i64 {
    let multi = kind == FilterKind.Diffuse;
    let shadows = kind == FilterKind.Shadows;
    let a = r.side;
    let b = 1-a;
    let hist = f.history;
    let first = (hist+1)%3;
    let next = (hist+2)%3;
    let w = r.w;
    let h = r.h;
    let reuse = r.tier >= 3;
    let indirect = if reuse { r.reservoirs.indirect } else { r.indirect };
    let glossy = if shadows { r.reservoirs.direct } else if reuse { r.reservoirs.reflection } else { r.reflection };
    let motion = if reuse && !shadows { r.reservoirs.motion } else { r.motion };
    var flags: u32 = if reset { 3 } else { 2 };
    if reuse { flags |= 4; }
    if shadows { flags = if reset { 9 } else { 8 }; }
    let gloss_alpha: f32 = if shadows { if stable { 0.045 } else { 0.10 } } else if reuse && stable { 0.065 } else { 0.12 };
    let alpha: f32 = if stable { 0.025 } else { 0.05 };
    let limit: f32 = if stable { 48.0 } else { 32.0 };
    if multi {
        var mask: u32 = if r.tier >= 2 && !r.probes { 3 } else { 1 };
        if reuse && r.use_neural { mask = 1; }
        flags = mask << 4;
        if reset { flags |= mask & 3; }
    }
    for i in 4 {
        var stage = f.temporal;
        var step: u32 = 1;
        if shadows && i == 3 { flags |= 16; }
        if i > 0 { stage = f.wavelet[i-1]; step = 1 << ((i-1) as u32); }
        if multi {
            g_words(g,[G_UPLOAD,stage.uniform,0,80,w,h,step,flags]);
            g_floats(g,[limit,0.015,0.9,4.0,alpha,alpha,alpha,0.0,4.0,4.5,4.0,0.0,128.0,1.0,0.0,0.0]);
        } else {
            g_words(g,[G_UPLOAD,stage.uniform,0,48,w,h,step,flags]);
            g_floats(g,[gloss_alpha,32.0,0.015,0.9,4.0,128.0,1.0,4.0]);
        }
        if i == 0 {
            if multi {
                ray_dispatch(g,stage,w,h,[stage.uniform,r.visibility,indirect,indirect,f.colors[hist],f.moments[b],
                                          r.z[a],r.z[b],r.normals[a],r.normals[b],r.motion,f.colors[first],f.moments[a]]);
            } else {
                ray_dispatch(g,stage,w,h,[stage.uniform,glossy,f.colors[hist],f.moments[b],
                                          r.z[a],r.z[b],r.normals[a],r.normals[b],motion,f.colors[first],f.moments[a]]);
            }
        } else {
            // Keep the first wavelet output as history. Reuse the old history
            // texture for the final pass after its last read this frame.
            let src = if i == 2 { next } else { first };
            var dst = if i == 1 { next } else { first };
            if i == 3 { dst = hist; }
            let ids = [stage.uniform,f.colors[src],r.z[a],r.normals[a],f.colors[dst],f.moments[a]];
            ray_dispatch(g,stage,w,h,ids[..if multi { 5 } else { 6 }]);
        }
    }
    f.history = next;
    return hist;
}

// Surface reuse replaces dynamic diffuse probes only at the Ultra tier.
fn use_indirect_probes(g: const GpuFrame&, p: const f32[:]) -> bool {
    return p[HDR_QUALITY_DDGI] > 0.0 && !(g.surfels && p[HDR_QUALITY_RAY_TRACING] >= 3.0);
}

// The camera as every ray pass reads it: its inverse, eye and clear depth.
fn ray_camera(g: const GpuFrame&, p: const f32[:], data: f32[:], vp: f32[:]) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let clip = gpu_view_projection(projection,view);
    let eye = mat4_inverse(view);
    write_matrix(vp,0,clip);
    let inverse = mat4_inverse(clip);
    write_matrix(data,0,inverse);
    for k in 3 { data[16+k] = eye.m[12+k] as! f32; }
    data[19] = 1.0-g_reverse_flag(g);
}

fn ray_history(g: const GpuFrame&, r: const RayLighting&, p: const f32[:]) -> bool {
    return r.remembered && p[HDR_EXPOSURE_CUT] == 0.0 && r.probes == use_indirect_probes(g,p) &&
           r.tier == p[HDR_QUALITY_RAY_TRACING] as i64 && r.occlusion == (p[HDR_QUALITY_OCCLUSION] > 0.0);
}

fn ray_sync(g: GpuFrame&, r: const RayLighting&, stage: const LightingStage&, v: const VelocityPass&,
            data: const f32[:], depth: u32) {
    g_words(g,[G_UPLOAD,stage.uniform,0,96]);
    g_floats(g,data[..20]);
    g_words(g,[r.w,r.h,0,0]);
    ray_dispatch(g,stage,r.w,r.h,[stage.uniform,depth,v.depth,v.normal,v.albedo,r.normal,r.diffuse,r.depth]);
}

fn ray_prepare(g: GpuFrame&, r: const RayLighting&, stage: const LightingStage&, data: const f32[:],
               previous: const f32[:], jitter: const f32[:], valid: bool, velocity: u32, specular: u32) {
    g_words(g,[G_UPLOAD,stage.uniform,0,176]);
    g_floats(g,data[..16]);
    g_floats(g,previous);
    g_floats(g,data[16..20]);
    g_floats(g,[jitter[0],jitter[1],0.0,0.0]);
    g_words(g,[r.w,r.h,if valid { 1 } else { 0 },3]);
    ray_dispatch(g,stage,r.w,r.h,[stage.uniform,r.depth,r.z[r.side],r.normals[r.side],r.motion,velocity,
                                 r.visibility,specular,r.normal]);
}

// The visibility of the lights that ask for shadows, for the material pass
// to read. The thin G-buffer stands in for the scene, which is not drawn yet.
fn ray_direct(g: GpuFrame&, r: RayLighting&, pool: const RayPool&, v: const VelocityPass&, velocity: u32,
              p: const f32[:], lay: const PacketLayout&, offset: const f32[:], still: bool, frame: u32) -> u32 {
    if r.w == 0 { ray_init(g,r,p[HDR_QUALITY_RAY_TRACING] as i64); }
    if r.shadows.temporal.pipeline == 0 { filter_init(g,r.shadows,r.shader,r.w,r.h,false); }
    var data: f32[52] = [0.0;52];
    var vp: f32[16] = [0.0;16];
    ray_camera(g,p,data,vp);
    let valid = ray_history(g,r,p) && r.direct;
    let previous = if valid { r.previous } else { vp };
    var jitter: f32[2] = [0.0;2];
    if valid { jitter = [offset[0]-r.offset[0],offset[1]-r.offset[1]]; }
    ray_sync(g,r,r.early_sync,v,data,v.normal);
    ray_prepare(g,r,r.early_prep,data,previous,jitter,valid,velocity,r.reflection);
    var points: f32[>..] = [];
    ray_local_lights(p,lay,points,true);
    shadow_run(g,r.reservoirs,r.w,r.h,pool,data,previous,frame,r.depth,r.normal,r.diffuse,points);
    let index = ray_filter(g,r.shadows,r,FilterKind.Shadows,!valid,valid && still);
    return r.shadows.colors[index];
}

fn ray_light(g: GpuFrame&, r: RayLighting&, pool: const RayPool&, v: const VelocityPass&, velocity: u32,
             p: const f32[:], lay: const PacketLayout&, offset: const f32[:], still: bool, frame: u32,
             probe_data: u32, depth: u32, color: u32) {
    let tier = p[HDR_QUALITY_RAY_TRACING] as i64;
    if r.w == 0 { ray_init(g,r,tier); }
    let w = r.w;
    let h = r.h;
    let probes = use_indirect_probes(g,p);
    let ao = p[HDR_QUALITY_OCCLUSION] > 0.0;
    var data: f32[52] = [0.0;52];
    var vp: f32[16] = [0.0;16];
    ray_camera(g,p,data,vp);
    let valid = ray_history(g,r,p);
    let previous = if valid { r.previous } else { vp };
    var jitter: f32[2] = [0.0;2];
    if valid { jitter = [offset[0]-r.offset[0],offset[1]-r.offset[1]]; }
    // Jitter moves the projection every frame. Compare the cameras without
    // it, so a still view accumulates as long under TAA and FSR as with MSAA.
    let stable = valid && still;
    ray_sync(g,r,r.sync,v,data,depth);

    var lights: f32[>..] = [];
    indirect_lights(p,lay,lights);
    if lights.len > 0 { g_upload(g,r.lights,0,bytes_of(lights[..])); }
    indirect_sky(data[12..36],p);
    var cut = false;
    for i in 16 {
        let value = data[20+i];
        let last = r.light[i];
        if abs(value-last) > 0.25*max(0.1,max(abs(value),abs(last))) { cut = true; }
        r.light[i] = value;
    }
    let bounce = tier >= 2;
    data[23] = 0.015;
    data[27] = if bounce { 0.12 } else { 0.45 };
    data[31] = 2.0;
    data[35] = 64.0;
    data[36] = 1.0;
    if ao { data[37] = 4.0; }
    let reuse = tier >= 3;
    if bounce && !reuse && !probes { data[38] = 1.0; }
    data[39] = ((frame%4096) as f32)*0.618034;
    data[40] = 0.015;
    if bounce && !reuse { data[41] = 2.0; }
    data[42] = 1.0;
    let flags: u32 = if probes { 7 } else { 5 };
    g_words(g,[G_UPLOAD,r.trace.uniform,0,208]);
    g_floats(g,data[..44]);
    g_words(g,[pool.node_count as u32,pool.count as u32,pool.tri_count as u32,0xffffffff,(lights.len/12) as u32,w,h,flags]);
    var keys = r.empty_cache;
    var values = r.empty_cache;
    var params = r.cache_params;
    if reuse && !probes {
        cache_prepare(g,r.reservoirs.cache,data[16..19],frame,!r.remembered || (g.surfels && !valid));
        keys = r.reservoirs.cache.keys;
        values = r.reservoirs.cache.values;
        params = r.reservoirs.cache.params;
    }
    ray_dispatch(g,r.trace,w,h,[r.trace.uniform,pool.tree,pool.instances,pool.geometry,pool.triangles,
                               r.depth,r.visibility,r.reflection,r.indirect,r.lights,probe_data,r.normal,r.diffuse,
                               keys,values,params]);
    scene_stamp(g,G_RAY_TRACE_MS);

    let i = r.side;
    r.direct = r.reservoirs.has_direct;
    if reuse {
        let packed = if probes { probe_data } else { r.empty_cache };
        reservoir_run(g,r.reservoirs,w,h,i,pool,data,vp,r.previous,jitter,frame,valid,probes,
                      r.depth,r.normal,r.diffuse,velocity,packed,lights,r.empty_cache);
        scene_stamp(g,G_RESERVOIRS_MS);
    }
    let specular = if reuse { r.reservoirs.reflection } else { r.reflection };
    ray_prepare(g,r,r.prep,data,previous,jitter,valid,velocity,specular);
    r.probes = probes;
    r.tier = tier;
    r.occlusion = ao;
    let index = ray_filter(g,r.filter,r,FilterKind.Diffuse,!valid || cut,stable);
    var reflection = r.reflection;
    let neural = reuse && r.use_neural;
    if neural {
        if r.neural.output == 0 { neural_init(g,r.neural,w,h); }
        neural_run(g,r.neural,w,h,i,r.z,r.normals,r.motion,r.diffuse,r.reservoirs,
                   !valid || cut,probes,p[HDR_PROJECTION+5]);
        reflection = r.neural.output;
    } else if bounce {
        if r.gloss.temporal.pipeline == 0 { filter_init(g,r.gloss,r.shader,w,h,false); }
        let spec = ray_filter(g,r.gloss,r,FilterKind.Gloss,!valid,stable);
        reflection = r.gloss.colors[spec];
    }
    scene_stamp(g,G_DENOISE_MS);
    let csm = p[HDR_SHADOW_TEXELS] > 0.0 && p[HDR_CASCADE_COUNT] > 0.0;
    g_words(g,[G_UPLOAD,r.composite.uniform,0,32]);
    g_floats(g,[data[19],if bounce { 1.0 } else { 0.0 },if bounce && !probes && !neural { 0.85 } else { 0.0 },
                if csm { 0.84 } else { 0.25 },if reuse && !probes { 1.0 } else { 0.0 },
                0.0,1.0,0.0]);
    g_bind(g,r.composite.group,r.composite.layout,[depth,reflection,r.filter.bounce[index],r.filter.shadows[index],
                                                  r.composite.uniform,v.albedo,r.filter.bounce[index],v.depth]);
    g_words(g,[G_BEGIN,1,color,0,1,0,0,0,0,0,G_SET_PIPELINE,r.composite.pipeline,
               G_SET_GROUP,0,r.composite.group,0,G_DRAW,3,1,0,0,G_END]);
    r.side = 1-i;
    r.previous = vp;
    r.remembered = true;
    r.offset = [offset[0],offset[1]];
}
