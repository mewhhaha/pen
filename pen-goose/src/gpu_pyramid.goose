// Keep the farthest depth at each mip, including all samples and odd edges.
// This is the maximum for forward projections and minimum for reversed ones.
import std;
import binary;
import packets;
import gpu;
import gpu_opaque;
import gpu_wire;
import math_ext;
import scene_data;

struct DepthPyramid {
    image: u32 = 0,
    base: u32 = 0, reduce: u32 = 0,
    groups: u32[32] = [0;32],
    levels: i64 = 0,
    ready: bool = false,
    matrix: f32[16] = [0.0;16],
}

fn pyramid_stage(g: GpuFrame&,source: const u8[:],samples: u32,depth: bool) -> u32,u32 {
    var code: u8[>..] = [];
    sampled_shader(g,source,samples,code);
    let layout = g_id(g);
    let input = if depth { G_BIND_DEPTH } else { G_BIND_FLOAT };
    let ms: u32 = if samples > 1 { 1 } else { 0 };
    g_words(g,[G_LAYOUT,layout,2,0,G_CS,input,G_D2,ms,1,G_CS,G_BIND_WRITE,G_D2,G_R32F]);
    let shader = g_shader(g,code);
    return layout,g_compute(g,shader,"main",[layout]);
}

fn pyramid_init(g: GpuFrame&,z: DepthPyramid&,depth: u32,samples: u32) {
    let base,first = pyramid_stage(g,embed_file("../../crates/pen-render/src/shaders/hiz_base.wgsl"),samples,true);
    let reduce,rest = pyramid_stage(g,embed_file("../../crates/pen-render/src/shaders/hiz.wgsl"),1,false);
    z.base = first;
    z.reduce = rest;
    var size = max(g.scene_w,g.scene_h);
    while size > 0 { z.levels += 1; size >>= 1; }
    z.image = g_id(g);
    g_words(g,[G_TEXTURE,z.image,g.scene_w,g.scene_h,1,z.levels as u32,1,G_R32F,G_TEX_STORAGE|G_TEX_SAMPLE,G_D2]);
    var previous = g_id(g);
    g_words(g,[G_VIEW,previous,depth,G_DEPTH24,G_D2,3,0,1,0,1]);
    for i in z.levels {
        let view = g_id(g);
        g_words(g,[G_VIEW,view,z.image,G_R32F,G_D2,1,i as u32,1,0,1]);
        z.groups[i] = g_bind_group(g,if i == 0 { base } else { reduce },[previous,view]);
        previous = view;
    }
}

fn pyramid_build(g: GpuFrame&,z: DepthPyramid&,depth: u32,samples: u32,p: const f32[:]) {
    if z.image == 0 { pyramid_init(g,z,depth,samples); }
    var w = g.scene_w;
    var h = g.scene_h;
    for i in z.levels {
        let stage = if i == 0 { z.base } else { z.reduce };
        g_words(g,[G_DISPATCH,stage,1,z.groups[i],(w+7)/8,(h+7)/8,1]);
        w = max(w/2,1);
        h = max(h/2,1);
    }
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let view = mat4_from_f32(p,HDR_VIEW);
    let vp = mat4_mul(projection,view);
    write_matrix(z.matrix,0,vp);
    z.ready = true;
}
