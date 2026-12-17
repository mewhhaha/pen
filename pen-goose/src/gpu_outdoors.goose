// Optional scene sections in the numeric render packet. Each draw owns
// its uniform and storage, including multiple sections with the same tag.
import std;
import math;
import packets;
import protocol;
import math_ext;
import scene_data;
import gpu;
import gpu_wire;
import sha256;

const TERRAIN: i64 = 65001;
const WATER: i64 = 65002;
const FOLIAGE: i64 = 65003;

struct OutdoorDraw {
    tag: i64 = 0,
    group: u32 = 0,
    uniform: u32 = 0,
    storage: u32 = 0,
    capacity: i64 = 0,
    image: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    height_hash: u64 = 0,
    vertices: u32 = 0,
    instances: u32 = 0,
}

struct OutdoorScene {
    layouts: u32[3] = [0;3],
    pipelines: u32[3] = [0;3],
    draws: OutdoorDraw[MAX_EXTENSIONS] = [OutdoorDraw {};MAX_EXTENSIONS],
    count: i64 = 0,
}

fn outdoor_pipeline(g: GpuFrame&, tag: i64, layout: u32, samples: u32) -> u32 {
    var shader: u32 = 0;
    if tag == TERRAIN { shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/terrain.wgsl")); }
    else if tag == WATER { shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/water.wgsl")); }
    else { shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/foliage.wgsl")); }
    let id = g_id(g);
    let stages = G_VS|G_FS;
    let count: u32 = if tag == WATER { 1 } else if tag == FOLIAGE { 2 } else { 3 };
    g_words(g,[G_LAYOUT,layout,count,0,stages,G_BIND_UNIFORM,0,0]);
    if tag != WATER { g_words(g,[1,G_VS,G_BIND_STORAGE,0,0]); }
    if tag == TERRAIN { g_words(g,[2,stages,G_BIND_FLOAT,G_D2,0]); }
    g_words(g,[G_PIPELINE,id,shader]);
    g_blob(g,"vs_main");
    g_words(g,[shader]);
    g_blob(g,"fs_main");
    g_words(g,[1,layout,0,4,G_CULL_NONE,1,samples,G_DEPTH_STENCIL,g_nearer_equal(g),1,0,0,0,1,G_RGBA16F,G_REPLACE,15]);
    return id;
}

fn outdoor_uniform(u: f32[:], p: const f32[:]) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(projection,view);
    write_matrix(u,0,vp);
    let camera = mat4_inverse(view);
    var square: f32 = 0.0;
    for i in 3 {
        u[16+i] = camera.m[12+i] as! f32;
        u[20+i] = -p[HDR_LIGHT_DIRECTION+i];
        square += u[20+i]*u[20+i];
        u[24+i] = max(p[HDR_LIGHT_COLOR+i],0.0);
    }
    let distance = sqrt(square);
    if distance > 0.000001 { for i in 3 { u[20+i] /= distance; } }
    else { copy_lanes(u,20,[0.0,1.0,0.0]); }
}

fn water_grid(draw: OutdoorDraw&, u: f32[:], p: const f32[:], v: const f32[:]) {
    let amplitude = clamp_f32(v[15],0.0,2.0);
    let half_extent: f32 = if v.len >= 17 && v[16] > 0.1 { v[16] } else { 12.0 };
    u[19] = v[4];
    u[23] = v[0];
    u[27] = v[1];
    for i in 3 {
        u[28+i] = max(0.0,v[5+i]);
        u[32+i] = max(0.0,v[8+i]);
        u[36+i] = p[HDR_SKY_HORIZON+i];
        u[40+i] = p[HDR_SKY_ZENITH+i];
        u[44+i] = max(0.0,v[12+i]);
    }
    u[31] = clamp_f32(v[3],2.0,128.0);
    u[35] = clamp_f32(v[11],0.0,1.0);
    u[39] = half_extent;
    u[43] = 0.65;
    u[47] = v[2];
    copy_lanes(u,48,[1.0,0.2,0.12*amplitude,5.0,0.4,0.9,0.08*amplitude,3.1,
                     -0.6,0.8,0.05*amplitude,1.8,0.8,-0.5,0.03*amplitude,1.1]);
    let cells = (u[31]+0.5) as! u32;
    draw.vertices = cells*cells*6;
    draw.instances = 1;
}

// Grow a slot only when a later frame needs more instances.
fn outdoor_storage(g: GpuFrame&, draw: OutdoorDraw&, values: const f32[:]) -> bool {
    let grow = values.len > draw.capacity;
    if grow {
        draw.capacity = max(values.len,draw.capacity*2);
        if draw.storage == 0 { draw.storage = g_id(g); }
        g_words(g,[G_BUFFER,draw.storage,(draw.capacity*4) as u32,G_BUF_STORAGE]);
    }
    g_upload(g,draw.storage,0,bytes_of(values));
    return grow;
}

fn terrain_patch(g: GpuFrame&, draw: OutdoorDraw&, u: f32[:], p: const f32[:], v: const f32[:]) -> bool,bool {
    let width = (clamp_f32(v[0],2.0,512.0)+0.5) as! u32;
    let height = (clamp_f32(v[1],2.0,512.0)+0.5) as! u32;
    let end = 8+(width*height) as i64;
    if v.len < end { return false,false; }
    let resized = width != draw.width || height != draw.height;
    if resized {
        draw.width = width;
        draw.height = height;
        if draw.image == 0 { draw.image = g_id(g); }
        g_words(g,[G_TEXTURE,draw.image,width,height,1,1,1,G_R32F,G_TEX_SAMPLE|G_TEX_UPLOAD,G_D2]);
    }
    let heights = v[8..end];
    var hash = fnv1a_init();
    for h in heights { hash = fnv1a_lane(hash,h); }
    if resized || hash != draw.height_hash {
        draw.height_hash = hash;
        g_texels(g,draw.image,0,width,height,width*4,bytes_of(heights));
    }
    let x = max(1.0,v[2]);
    let z = max(1.0,v[3]);
    let scale = max(0.01,v[6]);
    let n = (clamp_f32(v[7],2.0,128.0)+0.5) as! u32;
    let cells = n+(n&1);
    u[19] = clamp_f32(p[HDR_FOG_DENSITY],0.0,0.05);
    u[23] = scale;
    u[27] = 0.35;
    copy_lanes(u,28,[x,z,x*0.6,x*1.6,scale*0.12,scale*0.55,scale*0.85,0.2,
                     p[HDR_SKY_HORIZON],p[HDR_SKY_HORIZON+1],p[HDR_SKY_HORIZON+2],0.45]);
    let patch: f32[8] = [v[4],v[5],max(x,z),0.0,0.0,0.0,1.0,cells as f32];
    let grown = outdoor_storage(g,draw,patch);
    draw.vertices = cells*cells*6;
    draw.instances = 1;
    return true,resized || grown;
}

fn foliage_instances(g: GpuFrame&, draw: OutdoorDraw&, u: f32[:], v: const f32[:]) -> bool {
    u[19] = v[0];
    u[23] = v[3];
    u[27] = v[5];
    copy_lanes(u,28,[v[1],0.05,v[2],v[4],v[8],v[9],v[10],v[6],v[11],v[12],v[13],v[7],v[14],v[15],v[16],v[17]]);
    let count = (v.len-18)/8;
    draw.vertices = 21;
    draw.instances = count as u32;
    return outdoor_storage(g,draw,v[18..18+count*8]);
}

fn outdoor_tag(tag: i64, size: i64) -> bool {
    return (tag == TERRAIN && size >= 12) || (tag == WATER && size >= 16) || (tag == FOLIAGE && size >= 26);
}

fn outdoors_present(p: const f32[:], lay: const PacketLayout&) -> bool {
    var at = lay.extras_end+2;
    while at < p.len {
        let size = p[at+1] as! i64;
        if outdoor_tag(p[at] as! i64,size) { return true; }
        at += 2+size;
    }
    return false;
}

fn outdoor_prepare(g: GpuFrame&, o: OutdoorScene&, samples: u32, p: const f32[:], lay: const PacketLayout&) {
    o.count = 0;
    var at = lay.extras_end+2;
    while at < p.len {
        let tag = p[at] as! i64;
        let size = p[at+1] as! i64;
        let v = p[at+2..at+2+size];
        at += size+2;
        if !outdoor_tag(tag,size) { continue; }
        let index = tag-TERRAIN;
        if o.layouts[index] == 0 {
            o.layouts[index] = g_id(g);
            o.pipelines[index] = outdoor_pipeline(g,tag,o.layouts[index],samples);
        }
        let layout = o.layouts[index];
        var draw = o.draws[o.count];
        if draw.group == 0 {
            draw.group = g_id(g);
            draw.uniform = g_buffer(g,256,G_BUF_UNIFORM);
        }
        let bind = draw.tag != tag;
        var u: f32[64] = [0.0;64];
        outdoor_uniform(u,p);
        if tag == TERRAIN {
            let valid,changed = terrain_patch(g,draw,u,p,v);
            if !valid { o.draws[o.count] = draw; continue; }
            if bind || changed { g_bind(g,draw.group,layout,[draw.uniform,draw.storage,draw.image]); }
        } else if tag == WATER {
            water_grid(draw,u,p,v);
            if bind { g_bind(g,draw.group,layout,[draw.uniform]); }
        } else {
            let changed = foliage_instances(g,draw,u,v);
            if bind || changed { g_bind(g,draw.group,layout,[draw.uniform,draw.storage]); }
        }
        g_upload(g,draw.uniform,0,bytes_of(u[..]));
        draw.tag = tag;
        o.draws[o.count] = draw;
        o.count += 1;
    }
}

fn outdoor_pass(g: GpuFrame&, o: const OutdoorScene&) {
    for i in o.count {
        let draw = o.draws[i];
        g_words(g,[G_SET_PIPELINE,o.pipelines[draw.tag-TERRAIN],G_SET_GROUP,0,draw.group,0,
                   G_DRAW,draw.vertices,draw.instances,0,0]);
    }
}
