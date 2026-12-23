// ReSTIR DI, GI and specular reuse. Sparse layouts keep the portable
// passes within eight storage buffers per compute stage.
import std;
import os;
import gpu;
import gpu_wire;
import ray_scene;
import gpu_ddgi;
import math_ext;
import scene_data;
import packets;
import protocol;

struct ReservoirPass {
    layout: u32 = 0, pipeline: u32 = 0, group: u32 = 0,
    slots: u32[16] = [0;16], count: i64 = 0,
}

struct ReservoirSet {
    buffers: u32[3] = [0;3],
    initial: ReservoirPass = ReservoirPass {},
    temporal: ReservoirPass = ReservoirPass {},
    spatial: ReservoirPass = ReservoirPass {},
}

struct RadianceCache {
    keys: u32 = 0, accum: u32 = 0, values: u32 = 0, params: u32 = 0,
    clear: ReservoirPass = ReservoirPass {}, resolve: ReservoirPass = ReservoirPass {},
    bounce: ReservoirPass = ReservoirPass {}, deposit: ReservoirPass = ReservoirPass {},
}

struct Reservoirs {
    cache: RadianceCache = RadianceCache {},
    di: ReservoirSet = ReservoirSet {}, gi: ReservoirSet = ReservoirSet {}, spec: ReservoirSet = ReservoirSet {},
    store: ReservoirPass = ReservoirPass {},
    shader: u32 = 0, lighting: u32 = 0, transforms: u32 = 0, points: u32 = 0, lights: u32 = 0, casters: u32 = 0,
    uniform: u32 = 0, shadowing: u32 = 0, direct: u32 = 0, indirect: u32 = 0, reflection: u32 = 0, motion: u32 = 0,
    diffuse_geometry: u32[2] = [0;2], spec_geometry: u32[2] = [0;2],
    eye: f32[3] = [0.0;3], ids: f32[256] = [0.0;256], count: i64 = 0, has_direct: bool = false,
}

fn sample_pass(g: GpuFrame&, shader: u32, name: const u8[:], kinds: const u32[:], slots: const u32[:]) -> ReservoirPass {
    var pass = ReservoirPass { layout: g_id(g), group: g_id(g), count: slots.len };
    g_words(g,[G_LAYOUT,pass.layout,slots.len as u32]);
    for slot,i in slots {
        pass.slots[i] = slot;
        let kind = kinds[slot as i64];
        if kind == G_RGBA16F || kind == G_RGBA32F {
            g_words(g,[slot,G_CS,G_BIND_WRITE,G_D2,kind]);
        } else {
            g_words(g,[slot,G_CS,kind,if kind == G_BIND_FLOAT { G_D2 } else { 0 },0]);
        }
    }
    pass.pipeline = g_compute(g,shader,name,[pass.layout]);
    return pass;
}

fn sample_run(g: GpuFrame&, pass: const ReservoirPass&, ids: const u32[:], x: u32, y: u32) {
    g_words(g,[G_GROUP,pass.group,pass.layout,pass.count as u32]);
    for slot in pass.slots[..pass.count] { g_words(g,[slot,ids[slot as i64],0,0]); }
    g_words(g,[G_DISPATCH,pass.pipeline,1,pass.group,x,y,1]);
}

fn cache_prepare(g: GpuFrame&, c: RadianceCache&, eye: const f32[:], frame: u32, reset: bool) {
    let first = c.params == 0;
    if first {
        if g.surfels { write_stderr("Pen: Gaussian surface cache enabled (131072 entries)\n"); }
        let source = embed_file("../../crates/pen-render/src/shaders/sharc.wgsl");
        let shader = g_shader(g,source);
        let u = G_BIND_UNIFORM;
        let t = G_BIND_FLOAT;
        let m = G_BIND_MUTABLE;
        let kinds = [u,m,m,m];
        c.params = g_buffer(g,64,G_BUF_UNIFORM);
        c.keys = g_buffer(g,131072*8,G_BUF_STORAGE);
        c.accum = g_buffer(g,if g.surfels { 131072*28 } else { 131072*16 },G_BUF_STORAGE);
        c.values = g_buffer(g,if g.surfels { 131072*32 } else { 131072*16 },G_BUF_STORAGE);
        c.clear = sample_pass(g,shader,"sharc_clear",kinds,[0,1,2,3]);
        c.resolve = sample_pass(g,shader,"sharc_resolve",kinds,[0,1,2,3]);
        // Split the cache query from GI tracing so that the software
        // traversal and the cache do not compete for storage bindings.
        var code: u8[>..] = [];
        code.append(source[..find(source,"// __SHARC_ENTRYPOINTS__")]);
        code.append(embed_file("../../crates/pen-render/src/shaders/restir_sharc.wgsl"));
        let aux = g_shader(g,code);
        let extra = [u,t,t,m,u,m,m,G_BIND_STORAGE,t];
        c.bounce = sample_pass(g,aux,"restir_gi_sharc_bounce",extra,[0,1,2,3,4,5,7]);
        c.deposit = sample_pass(g,aux,"restir_gi_sharc_deposit",extra,[0,1,2,4,5,6,8]);
    }
    g_words(g,[G_UPLOAD,c.params,0,64]);
    g_floats(g,[eye[0],eye[1],eye[2],0.25,0.15,1024.0,64.0,frame as f32]);
    g_words(g,[131072,120,1,if g.surfels { 1 } else { 0 },0,0,0,0]);
    let ids = [c.params,c.keys,c.accum,c.values];
    if first || reset { sample_run(g,c.clear,ids,2048,1); }
    else { sample_run(g,c.resolve,ids,2048,1); }
}

fn reservoir_buffers(g: GpuFrame&, set: ReservoirSet&, bytes: i64) {
    for &buffer in set.buffers { buffer = g_buffer(g,bytes,G_BUF_STORAGE); }
}

fn reservoir_image(g: GpuFrame&, w: u32, h: u32, format: u32) -> u32 {
    return g_texture(g,w,h,format,G_TEX_STORAGE|G_TEX_SAMPLE);
}

fn reservoir_init(g: GpuFrame&, r: Reservoirs&, w: u32, h: u32, direct: bool, indirect: bool) {
    let t = G_BIND_FLOAT;
    let u = G_BIND_UNIFORM;
    let s = G_BIND_STORAGE;
    let m = G_BIND_MUTABLE;
    let o = G_RGBA16F;
    let kinds = [u,traversal_binding(g.ray_query),s,s,s,t,t,t,t,s,s,t,o,s,s,m,o,s,s,m,o,u,u,t,G_RGBA32F,s,s,m,o,o,u,s,s];
    let pixels = (w as i64)*(h as i64);
    if r.shader == 0 {
        let source = embed_file("../../crates/pen-render/src/shaders/restir.wgsl");
        let cache = embed_file("../../crates/pen-render/src/shaders/sharc.wgsl");
        var code: u8[>..] = [];
        code.append(traversal_source(g.ray_query));
        code.append("\n");
        traversal_shader(code,source,g.ray_query);
        code.append("\n");
        code.append(cache[..find(cache,"// __SHARC_LOOKUP__")]);
        code.append(embed_file("sharc_read.wgsl"));
        code.append(embed_file("../../crates/pen-render/src/shaders/restir_specular.wgsl"));
        r.shader = g_shader(g,code);
        r.uniform = g_buffer(g,288,G_BUF_UNIFORM);
        r.lighting = g_buffer(g,288,G_BUF_UNIFORM);
        r.transforms = g_buffer(g,128,G_BUF_UNIFORM);
        r.lights = g_buffer(g,256*48,G_BUF_UNIFORM);
        r.points = g_buffer(g,256*48,G_BUF_STORAGE);
        r.casters = g_buffer(g,256*48,G_BUF_STORAGE);
        r.shadowing = g_buffer(g,288,G_BUF_UNIFORM);
        r.direct = reservoir_image(g,w,h,o);
        r.indirect = reservoir_image(g,w,h,o);
        r.reflection = reservoir_image(g,w,h,o);
        r.motion = reservoir_image(g,w,h,o);
        for i in 2 {
            r.diffuse_geometry[i] = reservoir_image(g,w,h,o);
            r.spec_geometry[i] = reservoir_image(g,w,h,G_RGBA32F);
        }
        r.store = sample_pass(g,r.shader,"restir_store_geometry",kinds,[0,5,6,12,16,20]);
        reservoir_buffers(g,r.spec,pixels*64);
        r.spec.initial = sample_pass(g,r.shader,"spec_initial",kinds,[0,1,2,3,4,5,6,7,10,22,27,30,31,32]);
        r.spec.temporal = sample_pass(g,r.shader,"spec_temporal",kinds,[0,5,6,7,8,21,23,24,25,26,27]);
        r.spec.spatial = sample_pass(g,r.shader,"spec_spatial_resolve",kinds,[0,1,2,3,4,5,6,7,8,21,25,27,28,29]);
    }
    if direct && r.di.buffers[0] == 0 {
        reservoir_buffers(g,r.di,pixels*32);
        r.di.initial = sample_pass(g,r.shader,"restir_di_initial",kinds,[0,1,2,3,4,5,6,7,9,15]);
        r.di.temporal = sample_pass(g,r.shader,"restir_di_temporal",kinds,[0,5,6,7,8,9,11,13,14,15]);
        r.di.spatial = sample_pass(g,r.shader,"restir_di_spatial",kinds,[0,1,2,3,4,5,6,7,9,13,15,16]);
    }
    if indirect && r.gi.buffers[0] == 0 {
        reservoir_buffers(g,r.gi,pixels*64);
        r.gi.initial = sample_pass(g,r.shader,"restir_gi_initial",kinds,[0,1,2,3,4,5,6,9,10,19]);
        r.gi.temporal = sample_pass(g,r.shader,"restir_gi_temporal",kinds,[0,5,6,8,11,17,18,19]);
        r.gi.spatial = sample_pass(g,r.shader,"restir_gi_spatial",kinds,[0,1,2,3,4,5,6,17,20]);
    }
}

fn reservoir_reuse(g: GpuFrame&, set: const ReservoirSet&, ids: u32[:], at: i64, i: i64, x: u32, y: u32) {
    ids[at] = set.buffers[2];
    ids[at+1] = set.buffers[1-i];
    ids[at+2] = set.buffers[i];
    sample_run(g,set.temporal,ids,x,y);
    ids[at] = set.buffers[i];
    ids[at+2] = set.buffers[2];
    sample_run(g,set.spatial,ids,x,y);
}

// `tail` holds the light count, the frame, whether each reservoir has
// history, whether there is motion, and the enabled passes.
fn reservoir_uniform(g: GpuFrame&, target: u32, r: const Reservoirs&, pool: const RayPool&, data: const f32[:],
                     previous: const f32[:], jitter: const f32[:], bounce: f32, w: u32, h: u32, tail: const u32[:]) {
    g_words(g,[G_UPLOAD,target,0,288]);
    g_floats(g,data[..16]);
    g_floats(g,previous);
    g_floats(g,data[16..20]);
    g_floats(g,[r.eye[0],r.eye[1],r.eye[2],0.0,jitter[0],jitter[1],0.0,0.0,
                data[20],data[21],data[22],64.0,data[24],data[25],data[26],0.015,
                0.0,0.0,0.0,1.0,0.0,0.0,0.0,bounce]);
    g_words(g,[pool.node_count as u32,pool.count as u32,pool.tri_count as u32,0xffffffff,w,h]);
    g_words(g,tail);
}

// Trace the lights that ask for shadows, before the material pass. The image
// holds the part of their light that arrives.
fn shadow_run(g: GpuFrame&, r: Reservoirs&, w: u32, h: u32, i: i64, pool: const RayPool&,
              data: const f32[:], previous: const f32[:], jitter: const f32[:], frame: u32, valid: bool,
              depth: u32, normal: u32, albedo: u32, velocity: u32, points: const f32[:], light_ids: const f32[:]) {
    let same_lights = r.ids[..r.count] == light_ids;
    reservoir_init(g,r,w,h,true,false);
    g_upload(g,r.casters,0,bytes_of(points));
    reservoir_uniform(g,r.shadowing,r,pool,data,previous,jitter,0.0,w,h,
                      [(points.len/12) as u32,frame,if valid && same_lights { 1 } else { 0 },0,1,5]);
    r.count = light_ids.len;
    copy_lanes(r.ids,0,light_ids);
    var ids: u32[33] = [0;33];
    for id,k in [r.shadowing,pool.tree,pool.instances,pool.geometry,pool.triangles,
        depth,normal,albedo,velocity,r.casters,0,r.diffuse_geometry[1-i],0,0,0,r.di.buffers[2],r.direct] { ids[k] = id; }
    sample_run(g,r.di.initial,ids,(w+7)/8,(h+7)/8);
    reservoir_reuse(g,r.di,ids,13,i,(w+7)/8,(h+7)/8);
}

fn reservoir_run(g: GpuFrame&, r: Reservoirs&, w: u32, h: u32, i: i64, pool: const RayPool&,
                 data: const f32[:], vp: const f32[:], old: const f32[:], jitter: const f32[:], frame: u32,
                 valid: bool, probes: bool, depth: u32, normal: u32, albedo: u32, velocity: u32,
                 packed: u32, lights: const f32[:], fallback: u32) {
    let indirect = !probes;
    reservoir_init(g,r,w,h,false,indirect);
    let x = (w+7)/8;
    let y = (h+7)/8;
    if lights.len > 0 {
        g_upload(g,r.points,0,bytes_of(lights));
        g_upload(g,r.lights,0,bytes_of(lights));
    }
    let previous = if valid { old } else { vp };
    let transform = mat4_from_f32(previous,0);
    let inverse = mat4_inverse(transform);
    var transforms: f32[32] = [0.0;32];
    copy_lanes(transforms,0,vp);
    write_matrix(transforms,16,inverse);
    g_upload(g,r.transforms,0,bytes_of(transforms[..]));
    let count = (lights.len/12) as u32;
    let known: u32 = if valid { 1 } else { 0 };
    let bounced: u32 = if indirect { 1 } else { 0 };
    reservoir_uniform(g,r.uniform,r,pool,data,previous,jitter,0.0,w,h,[count,frame,0,known*bounced,1,2*bounced]);
    reservoir_uniform(g,r.lighting,r,pool,data,previous,jitter,0.72,w,h,[count,frame,known,bounced,1,0]);
    for k in 3 { r.eye[k] = data[16+k]; }
    var ids: u32[33] = [r.uniform,pool.tree,pool.instances,pool.geometry,pool.triangles,
        depth,normal,albedo,velocity,r.points,packed,r.diffuse_geometry[1-i],r.diffuse_geometry[i],
        0,0,r.di.buffers[2],r.direct,0,0,r.gi.buffers[2],r.indirect,
        r.transforms,r.lights,r.spec_geometry[1-i],r.spec_geometry[i],0,0,r.spec.buffers[2],r.reflection,r.motion,
        fallback,fallback,fallback];
    if indirect {
        let c = r.cache;
        let aux = [r.uniform,depth,normal,r.gi.buffers[2],c.params,c.keys,c.accum,c.values,r.indirect];
        sample_run(g,r.gi.initial,ids,x,y);
        sample_run(g,c.bounce,aux,x,y);
        reservoir_reuse(g,r.gi,ids,17,i,x,y);
        sample_run(g,c.deposit,aux,x,y);
        ids[30] = c.params;
        ids[31] = c.keys;
        ids[32] = c.values;
    }
    sample_run(g,r.store,ids,x,y);
    ids[0] = r.lighting;
    sample_run(g,r.spec.initial,ids,x,y);
    reservoir_reuse(g,r.spec,ids,25,i,x,y);
}
