// Jump-flood silhouettes from Pen extension 65007. The mask stores the
// selected style and the occlusion bit. Two seed buffers alternate until
// the last refinement, then the outline is blended into resolved HDR.
import std;
import binary;
import math;
import math_ext;
import protocol;
import packets;
import retained_scene;
import gpu;
import gpu_wire;
import gpu_draw;
import gpu_velocity;
import scene_data;

struct OutlinePass {
    mask: u32 = 0, depth: u32 = 0,
    models: u32 = 0, styles: u32 = 0, radius: u32 = 0,
    plain: u32 = 0, skinned: u32 = 0, skin_layout: u32 = 0,
    group: u32 = 0, skins: u32[2048] = [0;2048],
    seed: u32 = 0, seed_group: u32 = 0,
    jump: u32 = 0, jumps: u32[14] = [0;14],
    composite: u32 = 0, colors: u32[2] = [0;2],
}

fn outline_targets(p: const f32[:], lay: const PacketLayout&, targets: u32[>..]&) -> i64 {
    if lay.draws_count == 0 { return 0; }
    var cursor = lay.extras_end+2;
    while cursor < p.len {
        let size = p[cursor+1] as! i64;
        let start = cursor+2;
        cursor = start+size;
        if p[start-2] != 65007.0 || size < 3 { continue; }
        let v = p[start..cursor];
        if v[0] < 1.0 || v[0] > 256.0 { return 0; }
        let count = ((v[0] as f64)+0.5) as! i64;
        let first = 3+11*count;
        if size < first+2 { return 0; }
        targets.resize(lay.draws_count,0);
        var used: i64 = 0;
        for i in (size-first)/2 {
            let at = first+2*i;
            if v[at] < 0.0 || v[at] >= (lay.draws_count as f32) || v[at+1] < 0.0 { continue; }
            let index = ((v[at] as f64)+0.5) as! i64;
            if index >= targets.len { continue; }
            if targets[index] == 0 {
                if used == 2048 { continue; }
                used += 1;
            }
            targets[index] = (min((v[at+1] as f64)+0.5,(count-1) as f64) as! u32)+1;
        }
        return if used == 0 { 0 } else { start };
    }
    return 0;
}

fn outline_mask_pipeline(g: GpuFrame&, shader: u32, layout: u32, skin: bool) -> u32 {
    let pipeline = g_id(g);
    g_words(g,[G_PIPELINE,pipeline,shader]);
    g_blob(g,if skin { "mask_skinned_vs" } else { "mask_vs" });
    g_words(g,[shader]); g_blob(g,"depth_r32_mask_fs");
    g_words(g,[1,layout,if skin { 2 } else { 1 },1,(MESH_STRIDE*4) as u32,1,G_FLOAT3,0,0]);
    if skin { g_words(g,[1,24,2,G_UINT16X4,0,9,G_FLOAT4,8,10]); }
    g_words(g,[4,G_CULL_NONE,1,1,G_DEPTH,g_nearer_equal(g),1,0,0,0,1,G_R32UINT,G_REPLACE,15]);
    return pipeline;
}

fn outline_init(g: GpuFrame&, o: OutlinePass&, nearest: u32) {
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/jfa_outline.wgsl"));
    let w = g.scene_w;
    let h = g.scene_h;
    o.mask = g_texture(g,w,h,G_R32UINT,G_TEX_DRAW|G_TEX_SAMPLE);
    o.depth = g_texture(g,w,h,G_DEPTH,G_TEX_DRAW);
    o.models = g_buffer(g,256*2048,G_BUF_UNIFORM);
    o.styles = g_buffer(g,48*256,G_BUF_UNIFORM);
    o.radius = g_buffer(g,16,G_BUF_UNIFORM);
    let plain = g_id(g);
    o.skin_layout = g_id(g);
    g_words(g,[G_LAYOUT,plain,2,0,G_VS|G_FS,G_BIND_UNIFORM,0,1,7,G_FS,G_BIND_FLOAT,G_D2,0,
               G_LAYOUT,o.skin_layout,3,0,G_VS|G_FS,G_BIND_UNIFORM,0,1,7,G_FS,G_BIND_FLOAT,G_D2,0,
               8,G_VS,G_BIND_STORAGE,0,0]);
    o.plain = outline_mask_pipeline(g,shader,plain,false);
    o.skinned = outline_mask_pipeline(g,shader,o.skin_layout,true);
    o.group = g_id(g);
    g_words(g,[G_GROUP,o.group,plain,2,0,o.models,0,144,7,nearest,0,0]);

    let seed = g_id(g);
    let jump = g_id(g);
    let color = g_id(g);
    g_words(g,[G_LAYOUT,seed,2,2,G_CS,G_BIND_UINT,G_D2,0,4,G_CS,G_BIND_MUTABLE,0,0,
               G_LAYOUT,jump,3,3,G_CS,G_BIND_STORAGE,0,0,4,G_CS,G_BIND_MUTABLE,0,0,5,G_CS,G_BIND_UNIFORM,0,0,
               G_LAYOUT,color,4,2,G_FS,G_BIND_UINT,G_D2,0,3,G_FS,G_BIND_STORAGE,0,0,
               6,G_FS,G_BIND_UNIFORM,0,0,9,G_FS,G_BIND_UNIFORM,0,0]);
    o.seed = g_compute(g,shader,"init_seeds",[seed]);
    o.jump = g_compute(g,shader,"jfa_step",[jump]);
    o.composite = g_id(g);
    g_words(g,[G_PIPELINE,o.composite,shader]); g_blob(g,"fullscreen_vs");
    g_words(g,[shader]); g_blob(g,"composite");
    g_words(g,[1,color,0,4,G_CULL_NONE,1,1,0,1,G_RGBA16F,G_ALPHA,15]);
    let bytes = (w as i64)*(h as i64)*8;
    let buffers = [g_buffer(g,bytes,G_BUF_STORAGE),g_buffer(g,bytes,G_BUF_STORAGE)];
    o.seed_group = g_id(g);
    g_words(g,[G_GROUP,o.seed_group,seed,2,2,o.mask,0,0,4,buffers[0],0,0]);
    for i in 2 {
        o.colors[i] = g_id(g);
        g_words(g,[G_GROUP,o.colors[i],color,4,2,o.mask,0,0,3,buffers[i],0,0,6,o.styles,0,0,9,o.radius,0,0]);
    }
    for k in 7 {
        let step = g_buffer(g,16,G_BUF_UNIFORM);
        g_words(g,[G_UPLOAD,step,0,16,w,h,1<<(k as u32),0]);
        for i in 2 {
            let group = g_id(g);
            o.jumps[k*2+i] = group;
            g_words(g,[G_GROUP,group,jump,3,3,buffers[i],0,0,4,buffers[1-i],0,0,5,step,0,0]);
        }
    }
}

fn outline_styles(g: GpuFrame&, o: const OutlinePass&, v: const f32[:]) -> u32 {
    let count = ((v[0] as f64)+0.5) as! i64;
    var styles: f32[3072] = [0.0;3072];
    var radius: u32 = 1;
    for i in count {
        let at = 3+i*11;
        for j in 8 { styles[i*12+j] = v[at+j]; }
        let width = clamp_f32(v[at+8],0.0,64.0);
        let feather = clamp_f32(v[at+9],0.0,64.0);
        styles[i*12+8] = width;
        styles[i*12+9] = feather;
        styles[i*12+10] = clamp_f32(v[at+10],0.0,1.0);
        radius = max(radius,ceil(width+feather) as! u32);
    }
    if v[1] >= 0.5 { radius = min((v[1] as f64)+0.5,64.0) as! u32; }
    radius = min(radius,64);
    g_upload(g,o.styles,0,bytes_of(styles[..count*12]));
    g_words(g,[G_UPLOAD,o.radius,0,4,radius]);
    return radius;
}

fn outline_draw(g: GpuFrame&, o: OutlinePass&, p: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                v: const f32[:], targets: const u32[:], draws: const MeshDraw[:], meshes: const MeshBuffers[:],
                uniforms: const f32[:], palettes: const SkinSlot[:], nearest: u32, color: u32) {
    var selected: i64[>..] = [];
    var models: f32[>..] = [];
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    let clip = mat4_mul(projection,view);
    for draw,i in draws {
        if draw.source >= lay.retained_after && draw.source < lay.retained_after+retained.order.len { continue; }
        let index = packet_draw(draw.source,lay,retained);
        if index < 0 || index >= targets.len || targets[index] == 0 { continue; }
        let mesh = meshes[draw.mesh];
        if mesh.instances != 0 || mesh.indices == 0 { continue; }
        if o.mask == 0 { outline_init(g,o,nearest); }
        let slot = selected.len;
        let start = models.len;
        models.resize(start+64,0.0);
        let at = (draw.offset as i64)/4;
        copy_lanes(models,start,uniforms[at..at+16]);
        write_matrix(models,start+16,clip);
        models[start+32] = binary::f32_of_bits(targets[index]);
        if g.reversed_z { models[start+33] = binary::f32_of_bits(1); }
        models[start+34] = if v[2] > 0.0 { v[2] } else { 0.0001 };
        if draw.skin_group != 0 {
            let skin = palettes[index].now;
            if o.skins[slot] == 0 { o.skins[slot] = g_id(g); }
            g_words(g,[G_GROUP,o.skins[slot],o.skin_layout,3,0,o.models,0,144,7,nearest,0,0,
                       8,skin.buffer,skin.offset,skin.size]);
        }
        selected.push(i);
    }
    if selected.len == 0 { return; }
    g_upload(g,o.models,0,bytes_of(models[..]));
    let radius = outline_styles(g,o,v);
    g_words(g,[G_BEGIN,1,o.mask,0,2,0,0,0,0,o.depth,2,g_depth_clear(g),0]);
    for index,i in selected {
        let draw = draws[index];
        let mesh = meshes[draw.mesh];
        let skin = draw.skin_group != 0;
        let group = if skin { o.skins[i] } else { o.group };
        g_words(g,[G_SET_PIPELINE,if skin { o.skinned } else { o.plain },
                   G_SET_GROUP,0,group,1,(i*256) as u32,
                   G_VERTEX,0,draw.vertex,draw.vertex_offset,mesh.vertices*((MESH_STRIDE*4) as u32)]);
        if skin { g_words(g,[G_VERTEX,1,mesh.skin,0,mesh.vertices*24]); }
        g_words(g,[G_INDEX,2,mesh.index,0,mesh.indices*4,G_DRAW_INDEXED,draw.count,1,draw.first,0,0]);
    }
    let x = (g.scene_w+7)/8;
    let y = (g.scene_h+7)/8;
    g_words(g,[G_END,G_DISPATCH,o.seed,1,o.seed_group,x,y,1]);
    // Start at the next power of two, halve the distance each time,
    // and repeat the one-pixel step to refine the final boundary.
    var step: i64 = 0;
    while (1<<(step as u32)) < radius { step += 1; }
    var side: i64 = 0;
    while step >= -1 {
        g_words(g,[G_DISPATCH,o.jump,1,o.jumps[2*max(step,0)+side],x,y,1]);
        step -= 1;
        side = 1-side;
    }
    g_words(g,[G_BEGIN,1,color,0,1,0,0,0,0,0,G_SET_PIPELINE,o.composite,
               G_SET_GROUP,0,o.colors[side],0,G_DRAW,3,1,0,0,G_END]);
}
