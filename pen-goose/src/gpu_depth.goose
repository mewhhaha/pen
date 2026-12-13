// One-layer views allow the same array texture to be written in individual
// depth passes and then sampled in the scene. The pass is single-sampled
// even when the main image uses MSAA.
import std;
import packets;
import scene_data;
import gpu;
import gpu_wire;

const MAX_LOCAL_FACES: i64 = 18;

struct DepthLayer {
    view: u32 = 0,
    camera: u32 = 0,
    uniform: u32 = 0,
}

struct DepthMaps {
    array: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    count: i64 = 0,
    layers: DepthLayer[MAX_LOCAL_FACES] = [DepthLayer {};MAX_LOCAL_FACES],
}

fn depth_maps(g: GpuFrame&, maps: DepthMaps&, w: u32, h: u32, count: i64) -> bool {
    if w == maps.width && h == maps.height && count == maps.count { return false; }
    if maps.array == 0 { maps.array = g_id(g); }
    g_words(g,[G_TEXTURE,maps.array,w,h,count as u32,1,1,G_DEPTH,G_TEX_SAMPLE|G_TEX_DRAW,G_ARRAY]);
    for i in count {
        var layer = maps.layers[i];
        if layer.view == 0 {
            layer.view = g_id(g);
            layer.uniform = g_buffer(g,SCENE_LANES*4,G_BUF_UNIFORM);
            maps.layers[i] = layer;
        }
        g_words(g,[G_VIEW,layer.view,maps.array,G_DEPTH,G_D2,1,0,1,i as u32,1]);
    }
    for i in count..maps.count {
        g_words(g,[G_DROP,maps.layers[i].view]);
    }
    maps.count = count;
    maps.width = w;
    maps.height = h;
    return true;
}

fn depth_uniform(g: GpuFrame&, layer: const DepthLayer&, p: const f32[:], view: const f32[:], proj: const f32[:]) {
    g_words(g,[G_UPLOAD,layer.uniform,0,176]);
    g_floats(g,view);
    g_floats(g,proj);
    for i in 3 {
        let start = HDR_AMBIENT+3*i;
        g_floats(g,p[start..start+3]);
        g_floats(g,[0.0]);
    }
}
