// Project decal boxes onto the opaque depth samples. The receiver bit is
// independent of other stencil users and the HDR alpha channel holds coverage.
import std;
import math_ext;
import packets;
import protocol;
import asset_data;
import scene_data;
import gpu;
import gpu_wire;
import gpu_opaque;

const DECAL_RECEIVER: u32 = 2;

struct DecalBatch {
    group: u32,
    pipeline: u32,
    first: u32 = 0,
    count: u32 = 0,
}

struct DecalLayer {
    layout: u32 = 0,
    sampler_id: u32 = 0,
    view: u32 = 0,
    data: u32 = 0,
    paint: u32 = 0,
    multiply: u32 = 0,
}

fn decal_pipeline(g: GpuFrame&, layout: u32, samples: u32, pbr: bool, paint: bool) -> u32 {
    var code: u8[>..] = [];
    if pbr {
        sampled_shader(g,embed_file("../../crates/pen-render/src/shaders/decal_pbr.wgsl"),samples,code);
    } else {
        sampled_variant(g,embed_file("../../crates/pen-render/src/shaders/decals.wgsl"),samples,code,if g.reversed_z { "d <= 0.0" } else { "d >= 1.0" },paint);
    }
    let shader = g_shader(g,code);
    let id = g_id(g);
    g_words(g,[G_PIPELINE,id,shader]);
    g_blob(g,"vertex");
    g_words(g,[shader]);
    g_blob(g,if pbr { "pbr_fragment" } else { "fragment" });
    let mode = if paint { G_PREMULTIPLIED } else { G_MULTIPLY };
    g_words(g,[1,layout,0,4,G_CULL_FRONT,1,samples,G_DEPTH_STENCIL,
               G_ALWAYS|(DECAL_RECEIVER<<G_STENCIL_SHIFT),0,0,0,0,1,G_RGBA16F,mode,7]);
    return id;
}

fn decal_init(g: GpuFrame&, d: DecalLayer&, samples: u32, pbr: bool) {
    d.layout = g_id(g);
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    let n: u32 = if pbr { 7 } else { 5 };
    g_words(g,[G_LAYOUT,d.layout,n,0,G_VS|G_FS,G_BIND_UNIFORM,0,0,
               1,G_VS|G_FS,G_BIND_STORAGE,0,0,2,G_FS,G_BIND_DEPTH,G_D2,ms,
               3,G_FS,G_BIND_IMAGE,G_D2,0]);
    if pbr { g_words(g,[4,G_FS,G_BIND_IMAGE,G_D2,0,5,G_FS,G_BIND_IMAGE,G_D2,0]); }
    g_words(g,[n-1,G_FS,G_BIND_SAMPLER,0,0]);
    d.sampler_id = g_sampler(g,1,2,1,0);
    d.view = g_buffer(g,if pbr { 224 } else { 144 },G_BUF_UNIFORM);
    let capacity = if pbr { 44*MAX_PBR_DECALS } else { 36*MAX_DECALS };
    d.data = g_buffer(g,capacity*4,G_BUF_STORAGE);
}

fn decal_view(g: GpuFrame&, d: const DecalLayer&, p: const f32[:], pbr: bool) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let vp = gpu_view_projection(projection,view);
    let inverse = mat4_inverse(vp);
    var values: f32[56] = [0.0;56];
    write_matrix(values,0,vp);
    write_matrix(values,16,inverse);
    if pbr {
        let eye = mat4_inverse(view);
        for i in 3 {
            values[32+i] = eye.m[12+i] as! f32;
            values[36+i] = -p[HDR_LIGHT_DIRECTION+i];
            values[40+i] = p[HDR_LIGHT_COLOR+i];
            values[44+i] = p[HDR_SKY_ZENITH+i];
            values[48+i] = p[HDR_SKY_GROUND+i];
        }
        values[35] = 1.0;
        values[43] = 1.0;
        values[52] = g.scene_w as f32;
        values[53] = g.scene_h as f32;
        g_upload(g,d.view,0,bytes_of(values[..]));
    } else {
        values[32] = g.scene_w as f32;
        values[33] = g.scene_h as f32;
        g_upload(g,d.view,0,bytes_of(values[..36]));
    }
}

fn decal_record(row: f32[:], packet: const f32[:], m: const MaterialRec&, pbr: bool) {
    var model = mat4_from_f32(packet,LANE_DECAL_TRANSFORM);
    if pbr {
        // Keep the cube winding without changing XZ texture coordinates.
        let a = model.m;
        let det = a[0]*(a[5]*a[10]-a[6]*a[9])-a[4]*(a[1]*a[10]-a[2]*a[9])+a[8]*(a[1]*a[6]-a[2]*a[5]);
        if det < 0.0 { for i in 4..7 { model.m[i] = -model.m[i]; } }
        for i in 4 { row[32+i] = packet[LANE_PBR_DECAL_ALBEDO+i]; }
        for i in 3 { row[36+i] = max(packet[LANE_PBR_DECAL_EMISSIVE_STRENGTH],0.0); }
        row[39] = clamp_f32(packet[LANE_PBR_DECAL_NORMAL_STRENGTH],0.0,4.0);
        row[40] = clamp_f32(packet[LANE_PBR_DECAL_ROUGHNESS],0.04,1.0);
        row[41] = clamp_f32(packet[LANE_PBR_DECAL_METALLIC],0.0,1.0);
        row[42] = 0.25;
        row[43] = clamp_f32(packet[LANE_PBR_DECAL_FADE],0.0,1.0);
    } else {
        row[32] = m.r as! f32;
        row[33] = m.g as! f32;
        row[34] = m.b as! f32;
        row[35] = (m.a*packet[LANE_DECAL_OPACITY]) as! f32;
    }
    write_matrix(row,0,model);
    let inverse = mat4_inverse(model);
    write_matrix(row,16,inverse);
}

fn decal_prepare<Flush>(g: GpuFrame&, d: DecalLayer&, dir: const u8[:], assets: const AssetStore&,
                        p: const f32[:], lay: const PacketLayout&, samples: u32, depth: u32,
                        flat: u32, pbr: bool, bindings: u32[>..]&, batches: DecalBatch[>..]&) {
    let start = batches.len;
    let count = if pbr { lay.pbr_decals_count } else { lay.decals_count };
    if count == 0 || g.loading_assets { return; }
    let first = g.camera*assets.materials.len;
    let end = first+assets.materials.len;
    if d.layout == 0 {
        decal_init(g,d,samples,pbr);
        if bindings.len < end { bindings.resize(end,0); }
        for i in first..end { bindings[i] = 0; }
    }
    let groups = bindings[first..end];
    let base = if pbr { lay.pbr_decals_start } else { lay.decals_start };
    let stride = if pbr { PBR_DECAL_FLOATS } else { DECAL_FLOATS };
    var by_material: i64[>..] = [];
    by_material.resize(assets.materials.len,-1);
    // Keep the first occurrence of each material and the submission order
    // inside it. All batches share a single storage upload for this layer.
    for i in count {
        let id = p[base+i*stride] as! i64;
        let m = assets.materials[id];
        if !m.loaded || (!pbr && m.texture_id < 0) { continue; }
        if by_material[id] < 0 {
            if groups[id] == 0 {
                let albedo = g_image<Flush>(g,dir,assets,m.texture_id,false,g.white);
                if pbr {
                    let normal = g_image<Flush>(g,dir,assets,m.normal_id,true,flat);
                    let orm = g_image<Flush>(g,dir,assets,m.tile_sources[0],true,g.white);
                    groups[id] = g_bind_group(g,d.layout,[d.view,d.data,depth,albedo,normal,orm,d.sampler_id]);
                } else {
                    if albedo == g.white { continue; }
                    groups[id] = g_bind_group(g,d.layout,[d.view,d.data,depth,albedo,d.sampler_id]);
                }
            }
            let paint = pbr || !m.lit;
            if paint && d.paint == 0 { d.paint = decal_pipeline(g,d.layout,samples,pbr,true); }
            if !paint && d.multiply == 0 { d.multiply = decal_pipeline(g,d.layout,samples,false,false); }
            by_material[id] = batches.len;
            batches.push(DecalBatch { group: groups[id],
                                       pipeline: if paint { d.paint } else { d.multiply } });
        }
        batches[by_material[id]].count += 1;
    }
    if batches.len == start { return; }
    var total: u32 = 0;
    for i in start..batches.len {
        batches[i].first = total;
        total += batches[i].count;
        batches[i].count = 0;
    }
    let width: i64 = if pbr { 44 } else { 36 };
    var data: f32[>..] = [];
    data.resize((total as i64)*width,0.0);
    for i in count {
        let at = base+i*stride;
        let id = p[at] as! i64;
        let b = by_material[id];
        if b < 0 { continue; }
        let offset = ((batches[b].first+batches[b].count) as i64)*width;
        decal_record(data[offset..offset+width],p[at..at+stride],assets.materials[id],pbr);
        batches[b].count += 1;
    }
    decal_view(g,d,p,pbr);
    g_upload(g,d.data,0,bytes_of(data[..]));
}

fn decal_pass(g: GpuFrame&, batches: const DecalBatch[:], color: u32, resolve: u32, depth: u32) {
    if batches.len == 0 { return; }
    g_words(g,[G_BEGIN,1,color,resolve,1,0,0,0,0,depth,G_READ_ONLY,0,G_READ_ONLY,
               G_STENCIL_REFERENCE,DECAL_RECEIVER]);
    for batch in batches {
        g_words(g,[G_SET_PIPELINE,batch.pipeline,G_SET_GROUP,0,batch.group,0,G_DRAW,36,batch.count,0,batch.first]);
    }
    g_words(g,[G_END]);
}
