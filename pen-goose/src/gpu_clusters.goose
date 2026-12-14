// Static mesh clusters. Submit a flat meshlet list or a screen-error cut
// of the baked hierarchy. Ordinary indexed geometry remains available to
// shadow maps, motion, reflection captures and outlined draws.
import std;
import math;
import binary;
import math_ext;
import packets;
import protocol;
import asset_data;
import retained_scene;
import gpu;
import gpu_pyramid;
import gpu_draw;
import gpu_velocity;
import scene_lights;
import scene_data;
import gpu_wire;

struct ClusterSlot {
    params: u32 = 0, group: u32 = 0, draws: u32 = 0, stats: u32 = 0,
    selected: u32 = 0, capacity: u32 = 0, descriptors: u32 = 0,
    deferred: u32 = 0, retry_params: u32 = 0, retry_group: u32 = 0,
    depth: u32 = 0, count: u32 = 0, kind: i64 = 0,
}

struct ClusterPass {
    layout: u32[2] = [0;2], pipeline: u32[2] = [0;2],
    retry: u32[2] = [0;2],
    used: i64 = 0,
    two_phase: bool = false,
    slots: ClusterSlot[>..] = [],
}

fn cluster_settings(p: const f32[:], lay: const PacketLayout&) -> i64, f32 {
    var at = lay.extras_end+2;
    var mode: i64 = 2;
    var error: f32 = 1.5;
    for _ in lay.extensions_count {
        let n = p[at+1] as! i64;
        if p[at] == 65010.0 && n > 0 {
            mode = if p[at+2] < 0.5 { 0 } else if p[at+2] < 1.5 { 1 } else { 2 };
            error = if n > 1 && p[at+3] > 0.0 { clamp_f32(p[at+3],0.25,16.0) } else { 1.5 };
        }
        at += n+2;
    }
    return mode,error;
}

fn cluster_init(g: GpuFrame&, pass: ClusterPass&, kind: i64) {
    let dag = kind == 1;
    let layout = g_id(g);
    pass.layout[kind] = layout;
    g_words(g,[G_LAYOUT,layout,if dag { 7 } else { 6 },0,G_CS,G_BIND_UNIFORM,0,0,
               1,G_CS,G_BIND_STORAGE,0,0,2,G_CS,G_BIND_MUTABLE,0,0,
               3,G_CS,G_BIND_MUTABLE,0,0,4,G_CS,G_BIND_FLOAT,G_D2,0]);
    g_words(g,[5,G_CS,G_BIND_MUTABLE,0,0]);
    if dag { g_words(g,[6,G_CS,G_BIND_MUTABLE,0,0]); }
    let shader = if dag { g_shader(g,embed_file("../../crates/pen-render/src/shaders/meshlet_dag_cut.wgsl")) }
                 else { g_shader(g,embed_file("../../crates/pen-render/src/shaders/meshlet_cull.wgsl")) };
    pass.pipeline[kind] = g_compute(g,shader,if dag { "cull_meshlet_dag_phase1" } else { "cull_meshlets_phase1" },[layout]);
    pass.retry[kind] = g_compute(g,shader,if dag { "cull_meshlet_dag_phase2" } else { "cull_meshlets_phase2" },[layout]);
}

fn cluster_upload(g: GpuFrame&, data: const u8[:], c: ClusterRange) -> ClusterBuffers {
    let bytes = c.indices-c.descriptors;
    let descriptors = g_buffer(g,bytes,G_BUF_STORAGE);
    let indices = g_buffer(g,c.size,G_BUF_INDEX);
    g_upload(g,descriptors,0,data[c.descriptors..c.indices]);
    g_upload(g,indices,0,data[c.indices..c.indices+c.size]);
    return ClusterBuffers { descriptors: descriptors, indices: indices, bytes: c.size as u32, count: c.count as u32 };
}

fn cluster_bind(g: GpuFrame&, slot: ClusterSlot&, mesh: ClusterBuffers, layout: u32, kind: i64, depth: u32) {
    let dag = kind == 1;
    if slot.group == 0 {
        slot.group = g_id(g);
        slot.params = g_buffer(g,320,G_BUF_UNIFORM);
        slot.stats = g_buffer(g,16,G_BUF_STORAGE|G_BUF_INDIRECT);
        slot.selected = g_id(g);
        slot.draws = g_id(g);
        slot.deferred = g_id(g);
        slot.retry_params = g_buffer(g,320,G_BUF_UNIFORM);
        slot.retry_group = g_id(g);
    }
    if slot.capacity < mesh.count {
        slot.capacity = mesh.count;
        g_words(g,[G_BUFFER,slot.draws,slot.capacity*20,G_BUF_STORAGE|G_BUF_INDIRECT,
                   G_BUFFER,slot.selected,slot.capacity*4,G_BUF_STORAGE,
                   G_BUFFER,slot.deferred,slot.capacity*4,G_BUF_STORAGE]);
    }
    if slot.descriptors != mesh.descriptors || slot.depth != depth || slot.kind != kind {
        slot.descriptors = mesh.descriptors;
        slot.depth = depth;
        slot.kind = kind;
        var ids = [slot.params,mesh.descriptors,slot.draws,slot.stats,depth,if dag { slot.selected } else { slot.deferred },slot.deferred];
        let count = if dag { 7 } else { 6 };
        g_bind(g,slot.group,layout,ids[..count]);
        ids[0] = slot.retry_params;
        g_bind(g,slot.retry_group,layout,ids[..count]);
    }
    slot.count = mesh.count;
    // A compacted cut may shrink between views. Only the fallback
    // reads unused slots after the GPU-written count.
    g_words(g,[G_CLEAR_BUFFER,slot.stats,0,16]);
    if dag && !g.multi_draw { g_words(g,[G_CLEAR_BUFFER,slot.draws,0,mesh.count*20]); }
}

fn cluster_scale(model: const Mat4&) -> f32 {
    // Bound the squared stretch by the largest absolute row sum of MᵀM.
    var bound: f64 = 0.0;
    for row in 3 {
        var sum: f64 = 0.0;
        for col in 3 {
            var dot: f64 = 0.0;
            for k in 3 { dot += model.m[row*4+k]*model.m[col*4+k]; }
            sum += abs_f64(dot);
        }
        bound = max(bound,sum);
    }
    return binary::f32_of_bits(binary::bits_of_f32(sqrt(bound) as! f32)+1);
}

fn cluster_planes(values: f32[:], offset: i64, frustum: const Frustum&) {
    for plane,i in frustum.planes {
        let n = plane.normal;
        copy_lanes(values,offset+4*i,[n.x as! f32,n.y as! f32,n.z as! f32,plane.offset as! f32]);
    }
}

fn cluster_prepare<Prepare,Flush>(g: GpuFrame&, pass: ClusterPass&, z: const DepthPyramid&, assets: AssetStore&, p: const f32[:],
                           lay: const PacketLayout&, retained: const RetainedScene&, targets: const u32[:],
                           draws: MeshDraw[:], meshes: MeshBuffers[:], uniforms: const f32[:]) {
    pass.used = 0;
    pass.two_phase = false;
    let mode,error = cluster_settings(p,lay);
    if mode == 0 { return; }
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(proj,view);
    let planes = clipping_planes(vp);
    let camera = mat4_inverse(view);
    let eye = v3(camera.m[12],camera.m[13],camera.m[14]);
    var near: f64 = 0.0;
    let denom = if g.reversed_z { 1.0+proj.m[10] } else { proj.m[10] };
    if mode == 2 && proj.m[11] < -0.5 && abs_f64(proj.m[15]) <= 0.5 &&
       abs_f64(proj.m[5]) > 1.0e-5 && abs_f64(denom) > 1.0e-6 {
        near = proj.m[14]/denom;
    }
    for &draw in draws {
        // A transform batch owns its instance ranges and culling. Only
        // standalone mesh draws can use a separate cluster index stream.
        if draw.hidden || draw.translucent || draw.solid || draw.batch != 0 || draw.first != 0 { continue; }
        let geometry = assets.meshes[draw.mesh];
        if geometry.joints >= 0 || geometry.targets > 0 || geometry.instance_count > 0 ||
           g.programs[assets.materials[draw.material].shader_id].stages.margin > 0.0 { continue; }
        if targets.len > 0 && (draw.source < lay.retained_after || draw.source >= lay.retained_after+retained.order.len) {
            let index = packet_draw(draw.source,lay,retained);
            if index >= 0 && index < targets.len && targets[index] != 0 { continue; }
        }
        Prepare(assets,draw.mesh,near > 1.0e-5);
        let rec = assets.meshes[draw.mesh];
        let kind: i64 = if near > 1.0e-5 && rec.clusters[1].count > 1 { 1 } else { 0 };
        let c = rec.clusters[kind];
        if c.count <= 1 { continue; }
        let dag = kind == 1;
        if pass.layout[kind] == 0 { cluster_init(g,pass,kind); }
        var mesh = meshes[draw.mesh].clusters[kind];
        if mesh.descriptors == 0 {
            mesh = cluster_upload(g,assets.clusters,c);
            meshes[draw.mesh].clusters[kind] = mesh;
        }
        if pass.used == pass.slots.len { pass.slots.push(ClusterSlot {}); }
        var slot = pass.slots[pass.used];
        cluster_bind(g,slot,mesh,pass.layout[kind],kind,if z.ready { z.image } else { g.white });
        pass.slots[pass.used] = slot;
        pass.used += 1;

        var values: f32[80] = [0.0;80];
        let model = mat4_from_f32(uniforms,(draw.offset as i64)/4);
        let inv = mat4_inverse(model);
        let m = model.m;
        let det = m[0]*(m[5]*m[10]-m[6]*m[9])-m[4]*(m[1]*m[10]-m[2]*m[9])+m[8]*(m[1]*m[6]-m[2]*m[5]);
        write_matrix(values,0,model);
        let flags: i64 = if dag { 64 } else { 76 };
        let cam: i64 = if dag { 56 } else { 72 };
        copy_lanes(values,cam,[eye.x as! f32,eye.y as! f32,eye.z as! f32]);
        values[flags] = binary::f32_of_bits(mesh.count);
        var bits: u32 = if det > 1.0e-6 { 1 } else { 0 };
        if g.reversed_z { bits |= 2; }
        values[flags+3] = binary::f32_of_bits(bits);
        if dag {
            let local = mat4_mul(vp,model);
            let local_planes = clipping_planes(local);
            cluster_planes(values,32,local_planes);
            let point = mat4_mul_point(inv,eye);
            copy_lanes(values,60,[point.x as! f32,point.y as! f32,point.z as! f32]);
            let scale = (0.5*(g.scene_h as f64)*abs_f64(proj.m[5])) as! f32;
            copy_lanes(values,68,[cluster_scale(model),scale,near as! f32,error]);
        } else {
            write_matrix(values,16,inv);
            cluster_planes(values,48,planes);
        }
        if z.ready {
            // Queue writes precede both passes. Keep the two projections
            // separate so the first dispatch sees the previous camera.
            pass.two_phase = true;
            values[flags+1] = binary::f32_of_bits(1);
            values[flags+2] = binary::f32_of_bits(z.levels as u32);
            let matrix = if dag { 16 } else { 32 };
            write_matrix(values,matrix,vp);
            g_upload(g,slot.retry_params,0,bytes_of(values[..]));
            copy_lanes(values,matrix,z.matrix);
        }
        g_upload(g,slot.params,0,bytes_of(values[..]));
        g_words(g,[G_DISPATCH,pass.pipeline[kind],1,slot.group,(mesh.count+63)/64,1,1]);
        draw.indirect = slot.draws;
        draw.indirect_count = if dag { slot.stats } else { 0 };
        draw.cluster_kind = kind;
        if g.bytes.len >= G_CHUNK { Flush(g); }
    }
}

// Reuse the indirect tables only after the first opaque pass has read
// them. The second dispatch retests just the previously occluded subset.
fn cluster_retry(g: GpuFrame&,pass: const ClusterPass&) {
    for slot in pass.slots[..pass.used] {
        if slot.kind == 1 {
            g_words(g,[G_CLEAR_BUFFER,slot.stats,0,16]);
            if !g.multi_draw { g_words(g,[G_CLEAR_BUFFER,slot.draws,0,slot.count*20]); }
        }
        g_words(g,[G_DISPATCH,pass.retry[slot.kind],1,slot.retry_group,(slot.count+63)/64,1,1]);
    }
}

fn cluster_draw(g: GpuFrame&, mesh: const MeshBuffers&, draw: const MeshDraw&, size: u32) {
    let c = mesh.clusters[draw.cluster_kind];
    g_words(g,[G_VERTEX,0,draw.vertex,draw.vertex_offset,size,G_VERTEX,1,mesh.vertex,size,size,
               G_INDEX,2,c.indices,0,c.bytes]);
    g.stats.meshlet_slots += c.count as i64;
    if g.multi_draw {
        g.stats.calls += 1;
        g_words(g,[G_MULTI_INDEXED,draw.indirect,draw.indirect_count,c.count]);
    } else {
        g.stats.calls += c.count as i64;
        for i in c.count { g_words(g,[G_DRAW_INDEXED_INDIRECT,draw.indirect,(i as u32)*20]); }
    }
}
