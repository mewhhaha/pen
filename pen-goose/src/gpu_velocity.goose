// The depth-tested velocity image contains unjittered UV deltas. A
// sentinel leaves reprojection to the camera for uncovered pixels.
import std;
import asset_data;
import ray_scene;
import packets;
import protocol;
import retained_scene;
import gpu;
import gpu_draw;
import gpu_wire;
import gpu_temporal;
import scene_data;
import math_ext;

struct SkinRange {
    buffer: u32 = 0,
    offset: u32 = 0,
    size: u32 = 0,
    epoch: i64 = 0,
    mesh: i64 = -1,
}

struct SkinSlot {
    now: SkinRange = SkinRange {},
    before: SkinRange = SkinRange {},
    // Keep a binding for each ping-pong buffer. Growing the buffer
    // invalidates its old ranges even when the register stays the same.
    groups: u32[2] = [0;2],
    bound: SkinRange[2] = [SkinRange {};2],
    capacities: i64[2] = [0;2],
    motion: u32 = 0,
}

struct VelocityPass {
    depth: u32 = 0,
    camera: u32 = 0,
    camera_group: u32 = 0,
    draw_layout: u32 = 0,
    draw_group: u32 = 0,
    draw_buffer: u32 = 0,
    skin_layout: u32 = 0,
    capacity: i64 = 0,
    plain: u32 = 0,
    skinned: u32 = 0,
    normal: u32 = 0, albedo: u32 = 0,
    plain_rt: u32 = 0, skinned_rt: u32 = 0, instanced_rt: u32 = 0,
    camera_layout: u32 = 0,
    dirty: bool = true,
}

fn velocity_pipeline(g: GpuFrame&, shader: u32, camera: u32, draws: u32, skin: u32, thin: bool, instanced: bool) -> u32 {
    let pipeline = g_id(g);
    g_words(g,[G_PIPELINE,pipeline,shader]);
    if instanced { g_blob(g,"vertex_instanced_vel"); }
    else if thin { g_blob(g,if skin == 0 { "vertex_plain_vel" } else { "vertex_skinned_vel" }); }
    else { g_blob(g,if skin == 0 { "vertex_plain" } else { "vertex_skinned" }); }
    g_words(g,[shader]);
    g_blob(g,if thin { "fragment_vel" } else { "fragment" });
    if skin == 0 { g_words(g,[2,camera,draws,if instanced { 2 } else { 1 }]); }
    else { g_words(g,[3,camera,draws,skin,2]); }
    if thin { g_words(g,[1,(MESH_STRIDE*4) as u32,2,G_FLOAT3,0,0,G_FLOAT3,12,1]); }
    else { g_words(g,[1,(MESH_STRIDE*4) as u32,1,G_FLOAT3,0,0]); }
    if instanced { g_words(g,[2,80,5,G_FLOAT4,0,3,G_FLOAT4,16,4,G_FLOAT4,32,5,G_FLOAT4,48,6,G_FLOAT4,64,7]); }
    if skin != 0 { g_words(g,[1,24,2,G_UINT16X4,0,9,G_FLOAT4,8,10]); }
    g_words(g,[4,G_CULL_BACK,1,1,G_DEPTH,g_nearer(g),1,0,0,0]);
    if thin { g_words(g,[3,G_RGBA16F,G_REPLACE,15,G_RGBA16F,G_REPLACE,15]); }
    else { g_words(g,[1]); }
    g_words(g,[G_RG16F,G_REPLACE,15]);
    return pipeline;
}

fn velocity_init(g: GpuFrame&, v: VelocityPass&) {
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/velocity.wgsl"));
    v.depth = g_texture(g,g.scene_w,g.scene_h,G_DEPTH,G_TEX_DRAW|G_TEX_SAMPLE);
    let camera = g_id(g);
    v.camera_layout = camera;
    v.draw_layout = g_id(g);
    v.skin_layout = g_id(g);
    g_words(g,[G_LAYOUT,camera,1,0,G_VS,G_BIND_UNIFORM,0,0,
               G_LAYOUT,v.draw_layout,1,0,G_VS|G_FS,G_BIND_UNIFORM,0,1,
               G_LAYOUT,v.skin_layout,2,0,G_VS,G_BIND_STORAGE,0,0,1,G_VS,G_BIND_STORAGE,0,0]);
    v.camera = g_buffer(g,192,G_BUF_UNIFORM);
    v.camera_group = g_bind_group(g,camera,[v.camera]);
    v.draw_group = g_id(g);
    v.draw_buffer = g_id(g);
    v.plain = velocity_pipeline(g,shader,camera,v.draw_layout,0,false,false);
    v.skinned = velocity_pipeline(g,shader,camera,v.draw_layout,v.skin_layout,false,false);
}

fn earlier_skin(slot: const SkinSlot&) -> bool {
    return slot.now.epoch == slot.before.epoch+1 && slot.now.mesh == slot.before.mesh &&
           slot.now.size == slot.before.size && slot.before.buffer != 0;
}

fn packet_draw(index: i64, lay: const PacketLayout&, retained: const RetainedScene&) -> i64 {
    if index < lay.retained_after { return index; }
    return index-retained.order.len;
}

fn velocity_pass(g: GpuFrame&, v: VelocityPass&, t: TemporalView&, p: const f32[:], lay: const PacketLayout&,
                 retained: const RetainedScene&, draws: const MeshDraw[:], meshes: const MeshBuffers[:],
                 uniforms: const f32[:], palettes: SkinSlot[:], assets: const AssetStore&, inferred: const InstanceMotion[:], thin: bool) {
    if t.motion_map == 0 {
        t.motion_map = g_texture(g,g.scene_w,g.scene_h,G_RG16F,G_TEX_DRAW|G_TEX_SAMPLE);
        v.dirty = true;
    }
    let count = p[HDR_MOTION_COUNT] as! i64;
    let generated = min(retained.motions.len,MAX_MOTIONS-count);
    var moving = count+generated+inferred.len > 0;
    for draw in draws {
        if draw.skin_group == 0 || draw.translucent { continue; }
        let index = packet_draw(draw.source,lay,retained);
        if t.valid && earlier_skin(palettes[index]) { moving = true; break; }
    }
    if !thin && (!moving || draws.len == 0) {
        if v.dirty {
            g_words(g,[G_BEGIN,1,t.motion_map,0,2,0x44800000,0x44800000,0,0,0,G_END]);
            v.dirty = false;
        }
        return;
    }
    if v.plain == 0 { velocity_init(g,v); }
    if thin && v.plain_rt == 0 {
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/thin_gbuffer.wgsl"));
        v.plain_rt = velocity_pipeline(g,shader,v.camera_layout,v.draw_layout,0,true,false);
        v.skinned_rt = velocity_pipeline(g,shader,v.camera_layout,v.draw_layout,v.skin_layout,true,false);
        v.instanced_rt = velocity_pipeline(g,shader,v.camera_layout,v.draw_layout,0,true,true);
        v.normal = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE);
        v.albedo = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE);
    }
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    let clip = mat4_mul(projection,view);
    var camera: f32[48] = [0.0;48];
    write_matrix(camera,0,clip);
    write_matrix(camera,16,t.current);
    if t.valid { write_matrix(camera,32,t.previous); }
    else { write_matrix(camera,32,t.current); }
    g_upload(g,v.camera,0,bytes_of(camera[..]));
    // Index by packet order so that material sorting and skipped draws
    // cannot redirect motion to another object.
    var n = lay.draws_count+retained.order.len;
    for draw in draws { n = max(n,draw.source+1); }
    if n > v.capacity {
        v.capacity = max(n,2*v.capacity);
        g_words(g,[G_BUFFER,v.draw_buffer,(v.capacity*256) as u32,G_BUF_UNIFORM,
                   G_GROUP,v.draw_group,v.draw_layout,1,0,v.draw_buffer,0,224]);
    }
    var models: f32[>..] = [];
    models.resize(n*64,0.0);
    for draw in draws {
        let at = (draw.offset as i64)/4;
        let model = uniforms[at..at+16];
        copy_lanes(models,draw.source*64,model);
        copy_lanes(models,draw.source*64+16,model);
        if thin {
            let base = draw.source*64;
            copy_lanes(models,base+32,uniforms[at+16..at+32]);
            ray_surface(models[base+48..base+56],assets,assets.materials[draw.material],uniforms[at+40..at+44]);
        }
        if draw.skin_group == 0 || draw.translucent { continue; }
        let index = packet_draw(draw.source,lay,retained);
        var slot = palettes[index];
        if slot.motion == 0 {
            let sized = g.sized;
            g.sized = false;
            slot.motion = g_id(g);
            g.sized = sized;
            palettes[index] = slot;
        }
        let a = slot.now;
        let b = if t.valid && earlier_skin(slot) { slot.before } else { a };
        g_words(g,[G_GROUP,slot.motion,v.skin_layout,2,0,a.buffer,a.offset,a.size,1,b.buffer,b.offset,b.size]);
    }
    for motion in inferred {
        let index = if motion.draw < lay.retained_after { motion.draw } else { motion.draw+retained.order.len };
        if index < n { write_matrix(models,index*64+16,motion.previous); }
    }
    for i in count {
        let at = lay.ribbons_start-(count-i)*MOTION_FLOATS;
        var index = p[at+LANE_MOTION_DRAW] as! i64;
        if index >= lay.retained_after { index += retained.order.len; }
        let prev = p[at+LANE_MOTION_PREVIOUS..at+MOTION_FLOATS];
        copy_lanes(models,index*64+16,prev);
    }
    for i in generated {
        let motion = retained.motions[i];
        write_matrix(models,motion.draw*64+16,motion.previous);
    }
    g_upload(g,v.draw_buffer,0,bytes_of(models[..]));
    if thin {
        g_words(g,[G_BEGIN,3,v.normal,0,2,0,0,0,0,v.albedo,0,2,0,0,0,0]);
    } else { g_words(g,[G_BEGIN,1]); }
    g_words(g,[t.motion_map,0,2,0x44800000,0x44800000,0,0,v.depth,2,g_depth_clear(g),0]);
    var last: u32 = 0;
    for draw in draws {
        let mesh = meshes[draw.mesh];
        if draw.translucent || (!thin && mesh.instances != 0) { continue; }
        var pipe = if draw.skin_group == 0 { v.plain } else { v.skinned };
        if thin {
            pipe = if draw.skin_group == 0 { v.plain_rt } else { v.skinned_rt };
            if mesh.instances != 0 { pipe = v.instanced_rt; }
        }
        if last != pipe {
            last = pipe;
            g_words(g,[G_SET_PIPELINE,pipe,G_SET_GROUP,0,v.camera_group,0]);
        }
        g_words(g,[G_SET_GROUP,1,v.draw_group,1,(draw.source*256) as u32,
                   G_VERTEX,0,draw.vertex,draw.vertex_offset,mesh.vertices*((MESH_STRIDE*4) as u32),
                   G_INDEX,2,mesh.index,0,mesh.indices*4]);
        if draw.skin_group != 0 {
            let slot = palettes[packet_draw(draw.source,lay,retained)];
            g_words(g,[G_SET_GROUP,2,slot.motion,0,G_VERTEX,1,mesh.skin,0,mesh.vertices*24]);
        }
        if mesh.instances != 0 {
            g_words(g,[G_VERTEX,1,mesh.instances,0,mesh.instance_count*80]);
        }
        let instances: u32 = if mesh.instances != 0 { mesh.instance_count } else { 1 };
        g_words(g,[G_DRAW_INDEXED,draw.count,instances,draw.first,0,0]);
    }
    g_words(g,[G_END]);
    v.dirty = true;
}
