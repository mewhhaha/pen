// Mesh particles (65005). The persistent pool, spawn queue, compaction
// and indexed draw arguments stay on the GPU between accepted frames.
import std;
import math_ext;
import packets;
import protocol;
import scene_data;
import gpu;
import gpu_wire;

struct Swarm {
    pending: bool = false, reset: bool = true, time: f32 = 0.0,
    slots: u32 = 0,
    particles: u32 = 0, queue: u32 = 0, alive: u32 = 0,
    args: u32 = 0, counters: u32 = 0, params: u32 = 0, camera: u32 = 0,
    vertices: u32 = 0, indices: u32 = 0,
    compute: u32[3] = [0;3], sim_layout: u32 = 0, sim_group: u32 = 0,
    draw_layout: u32 = 0, draw_group: u32 = 0, shader: u32 = 0,
    pipeline: u32 = 0, samples: u32 = 0, depth: u32 = 0,
    seed: f32[>..] = [],
}

fn swarm_offset(p: const f32[:], lay: const PacketLayout&) -> i64 {
    var at = lay.extras_end+2;
    for _ in lay.extensions_count {
        let n = p[at+1] as! i64;
        if p[at] == 65005.0 && n >= 16 { return at+2; }
        at += n+2;
    }
    return 0;
}

fn swarm_cube(g: GpuFrame&, s: Swarm&) {
    // Each face has independent normals and counterclockwise winding.
    var vertices: f32[>..] = [];
    var indices: u32[>..] = [];
    let normals: f32[18] = [0,0,1, 0,0,-1, 1,0,0, -1,0,0, 0,1,0, 0,-1,0];
    let corners: f32[8] = [-0.5,-0.5, 0.5,-0.5, 0.5,0.5, -0.5,0.5];
    for i in 6 {
        let n = v3(normals[i*3],normals[i*3+1],normals[i*3+2]);
        let up = if i < 4 { v3(0,1,0) } else { v3(0,0,-n.y) };
        let right = v3_cross(up,n);
        for j in 4 {
            let pt = v3_add(v3_scale(n,0.5),v3_add(v3_scale(up,corners[2*j+1]),v3_scale(right,corners[2*j])));
            vertices.append([pt.x as f32,pt.y as f32,pt.z as f32,n.x as f32,n.y as f32,n.z as f32]);
        }
        let base = (4*i) as u32;
        indices.append([base,base+1,base+2,base,base+2,base+3]);
    }
    s.vertices = g_buffer(g,576,G_BUF_VERTEX);
    s.indices = g_buffer(g,144,G_BUF_INDEX);
    g_upload(g,s.vertices,0,bytes_of(vertices[..]));
    g_upload(g,s.indices,0,bytes_of(indices[..]));
}

fn swarm_init(g: GpuFrame&, s: Swarm&) {
    swarm_cube(g,s);
    s.particles = g_id(g);
    s.queue = g_id(g);
    s.alive = g_id(g);
    s.args = g_buffer(g,20,G_BUF_STORAGE|G_BUF_INDIRECT);
    s.counters = g_buffer(g,16,G_BUF_STORAGE);
    s.params = g_buffer(g,224,G_BUF_UNIFORM);
    s.camera = g_buffer(g,96,G_BUF_UNIFORM);
    s.sim_layout = g_id(g);
    s.draw_layout = g_id(g);
    s.sim_group = g_id(g);
    s.draw_group = g_id(g);
    g_words(g,[G_LAYOUT,s.sim_layout,7,0,G_CS,G_BIND_UNIFORM,0,0]);
    for i in 5 { g_words(g,[(i+1) as u32,G_CS,G_BIND_MUTABLE,0,0]); }
    g_words(g,[6,G_CS,G_BIND_FLOAT,G_D2,0,G_LAYOUT,s.draw_layout,3,0,G_VS|G_FS,G_BIND_UNIFORM,0,0,
               1,G_VS,G_BIND_STORAGE,0,0,2,G_VS,G_BIND_STORAGE,0,0]);
    let sim = g_shader(g,embed_file("../../crates/pen-render/src/shaders/gpu_particles_sim.wgsl"));
    s.compute[0] = g_compute(g,sim,"simulate_step",[s.sim_layout]);
    s.compute[1] = g_compute(g,sim,"apply_spawns",[s.sim_layout]);
    s.compute[2] = g_compute(g,sim,"compact_alive",[s.sim_layout]);
    s.shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/gpu_particles_draw.wgsl"));
    s.pipeline = g_id(g);
}

fn swarm_prepare(g: GpuFrame&, s: Swarm&, v: const f32[:], samples: u32, depth: u32) {
    if s.params == 0 { swarm_init(g,s); }
    if s.samples != samples {
        s.samples = samples;
        g_words(g,[G_PIPELINE,s.pipeline,s.shader]); g_blob(g,"vs_main");
        g_words(g,[s.shader]); g_blob(g,"fs_main");
        g_words(g,[1,s.draw_layout,1,1,24,2,G_FLOAT3,0,0,G_FLOAT3,12,1,4,G_CULL_BACK,1,samples,
                   G_DEPTH_STENCIL,g_nearer_equal(g),1,0,0,0,1,G_RGBA16F,G_REPLACE,15]);
    }
    let slots = clamp_f64((v[0] as f64)+0.5,1.0,262144.0) as! u32;
    if s.slots != slots {
        s.slots = slots;
        s.reset = true;
        s.pending = true;
        s.depth = 0;
        g_words(g,[G_BUFFER,s.particles,slots*64,G_BUF_STORAGE,G_BUFFER,s.queue,slots*64,G_BUF_STORAGE,
                   G_BUFFER,s.alive,slots*4,G_BUF_STORAGE]);
        g_bind(g,s.draw_group,s.draw_layout,[s.camera,s.particles,s.alive]);
    }
    if s.depth != depth {
        s.depth = depth;
        g_bind(g,s.sim_group,s.sim_layout,[s.params,s.particles,s.queue,s.alive,s.args,s.counters,depth]);
    }
}

fn swarm_seed(g: GpuFrame&, s: Swarm&, v: const f32[:], force: bool) {
    let count = min((v.len-16)/16,s.slots as i64);
    let seed = v[16..16+count*16];
    // An omitted seed leaves the simulation running. Forced empty seeds
    // explicitly clear the pool. Recreate a resized pool from the last seed.
    if force || count > 0 {
        if !force && !s.reset && bytes_of(seed) == bytes_of(s.seed[..]) { return; }
        s.seed.clear();
        s.seed.append(seed);
    } else if !s.reset { return; }
    let used = min(s.seed.len,16*(s.slots as i64));
    if used > 0 { g_upload(g,s.particles,0,bytes_of(s.seed[..used])); }
    let start = (used*4) as u32;
    if start < s.slots*64 { g_words(g,[G_CLEAR_BUFFER,s.particles,start,s.slots*64-start]); }
    s.reset = false;
}

fn swarm_draw(g: GpuFrame&, s: Swarm&, p: const f32[:], v: const f32[:], color: u32, resolve: u32, depth: u32) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = gpu_view_projection(proj,view);
    let flags = clamp_f64((v[11] as f64)+0.5,0.0,4294967295.0) as! u32;
    var params: f32[56] = [0.0;56];
    write_matrix(params,0,vp);
    if s.pending {
        s.pending = false;
        swarm_seed(g,s,v,(flags&16) != 0);
        let dt = clamp_f32(v[1],0.0,0.1);
        s.time += dt;
        let camera = mat4_inverse(view);
        let inv = mat4_inverse(vp);
        write_matrix(params,16,inv);
        for i in 3 {
            params[32+i] = camera.m[12+i] as! f32;
            params[36+i] = v[2+i];
            params[52+i] = ((flags>>(i as u32))&1) as f32;
        }
        params[35] = 1.0;
        params[39] = dt;
        copy_lanes(params,40,[max(v[5],0.0),v[6],max(v[7],0.05),s.time]);
        copy_lanes(params,44,[clamp_f32(v[8],0.0,1.0),clamp_f32(v[9],0.0,1.0),clamp_f32(v[10],0.01,20.0),g_reverse_flag(g)]);
        let children = clamp_f64((v[12] as f64)+0.5,0.0,8.0) as! u32;
        copy_lanes(params,48,[s.slots as f32,children as f32,max(v[13],0.5),max(v[14],0.15)]);
        params[55] = 36.0;
        g_upload(g,s.params,0,bytes_of(params[..]));
        g_words(g,[G_UPLOAD,s.args,0,20,36,0,0,0,0,G_UPLOAD,s.counters,0,16,0,0,0,0]);
        // End each pass before the next stage consumes its storage writes.
        for pipeline in s.compute {
            g_words(g,[G_DISPATCH,pipeline,1,s.sim_group,(s.slots+63)/64,1,1]);
        }
    }
    let d = HDR_LIGHT_DIRECTION;
    let sun = v3(-p[d],-p[d+1],-p[d+2]);
    let dir = if v3_len(sun) > 0.000001 { v3_norm(sun) } else { v3(0,1,0) };
    copy_lanes(params,16,[dir.x as f32,dir.y as f32,dir.z as f32,max(v[15],0.0)]);
    for i in 3 { params[20+i] = max(p[HDR_LIGHT_COLOR+i],0.0); }
    params[23] = ((flags>>3)&1) as f32;
    g_upload(g,s.camera,0,bytes_of(params[..24]));
    g_words(g,[G_BEGIN,1,color,resolve,1,0,0,0,0,depth,1,0x3f800000,1,
               G_SET_PIPELINE,s.pipeline,G_SET_GROUP,0,s.draw_group,0,
               G_VERTEX,0,s.vertices,0,576,G_INDEX,2,s.indices,0,144,G_DRAW_INDEXED_INDIRECT,s.args,0,G_END]);
}
