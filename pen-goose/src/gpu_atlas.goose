// Pack auxiliary surface maps into the 4 by 3 texture used by the
// standard material shaders. Each tile has a one-texel gutter.
import asset_data;
import std;
import assets;
import scene_data;
import gpu_wire;
import gpu;

struct AtlasPacker {
    layout: u32 = 0,
    pipeline: u32 = 0,
    sampler: u32 = 0,
    params: u32[12] = [0;12],
}

struct SurfaceAtlas {
    sources: u32[24],
    texture: u32,
}

fn atlas_init(g: GpuFrame&, a: AtlasPacker&) {
    let program = g_shader(g,embed_file("../out/pack-tile.wgsl"));
    a.layout = g_id(g);
    g_words(g,[G_LAYOUT,a.layout,5,
        0,G_CS,G_BIND_UNIFORM,0,0,
        1,G_CS,G_BIND_IMAGE,G_D2,0,
        2,G_CS,G_BIND_IMAGE,G_D2,0,
        3,G_CS,G_BIND_SAMPLER,0,0,
        4,G_CS,G_BIND_WRITE,G_D2,G_RGBA8]);
    a.pipeline = g_compute(g,program,"pack_tile",[a.layout]);
    a.sampler = g_sampler(g,2,2,1,0);
    for i in 12 {
        let tile = i as u32;
        let mode: u32 = if i == 3 || i == 7 { 1 } else if i == 5 || i == 8 { 2 } else { 0 };
        let clamp_edges: u32 = if i >= 10 { 1 } else { 0 };
        a.params[i] = g_buffer(g,32,G_BUF_UNIFORM);
        g_words(g,[G_UPLOAD,a.params[i],0,32,(tile%4)*130,(tile/4)*130,128,mode,clamp_edges,0,0,0]);
    }
}

fn atlas_texture(g: GpuFrame&, a: AtlasPacker&, list: SurfaceAtlas[>..]&, sources: const u32[24]&, mask: u32) -> u32 {
    for entry in list {
        var same = true;
        for i in 24 { if sources[i] != entry.sources[i] { same = false; break; } }
        if same { return entry.texture; }
    }
    if a.pipeline == 0 { atlas_init(g,a); }
    let tex = g_texture(g,520,390,G_RGBA8,G_TEX_SAMPLE|G_TEX_STORAGE);
    for tile in 12 {
        if (mask & (1 << (tile as u32))) == 0 { continue; }
        let first = if sources[2*tile] != 0 { sources[2*tile] } else { g.white };
        let second = if sources[2*tile+1] != 0 { sources[2*tile+1] } else { g.white };
        let group = g_bind_group(g,a.layout,[a.params[tile],first,second,a.sampler,tex]);
        g_words(g,[G_DISPATCH,a.pipeline,1,group,17,17,1,G_DROP,group]);
    }
    list.push(SurfaceAtlas { sources: sources, texture: tex });
    return tex;
}

fn mesh_layers<Flush>(g: GpuFrame&, a: AtlasPacker&, list: SurfaceAtlas[>..]&, dir: const u8[:],
               assets: AssetStore&, m: const MaterialRec&, maps: DrawTextures&, clear: u32) {
    var sources: u32[24] = [0;24];
    var mask: u32 = 0;
    for id,i in m.tile_sources {
        if id < 0 || i == 0 { continue; }
        // Albedo-like layers use the texture's transfer function.
        // Read factors and directions as linear data.
        let linear = i != 2 && i != 4 && i != 10 && i != 16;
        sources[i] = g_image<Flush>(g,dir,assets,id,linear,0);
        if sources[i] != 0 { mask |= 1 << ((i/2) as u32); }
    }
    // A standalone occlusion/roughness/metallic image uses its original
    // view at binding 4. An atlas reads raw factors from a linear view.
    if m.tile_sources[0] >= 0 {
        let packed = !m.indexed && mask != 0;
        sources[0] = g_image<Flush>(g,dir,assets,m.tile_sources[0],packed,0);
        if sources[0] != 0 { maps.orm = 1.0; mask |= 1; }
    }
    if sources[2] != 0 { maps.emissive = 1.0; }
    maps.layer = clear;
    if !m.indexed && (mask >= 8 || (mask != 0 && (mask & (mask-1)) != 0)) {
        maps.layer = atlas_texture(g,a,list,sources,mask);
        maps.layer_mode = 5.0;
        maps.tiles = mask as f32;
    } else if sources[4] != 0 {
        maps.layer = sources[4];
        maps.layer_mode = if m.indexed { 2.0 } else { 1.0 };
    } else if sources[2] != 0 {
        maps.layer = sources[2];
        maps.layer_mode = 3.0;
    } else if sources[0] != 0 {
        maps.layer = sources[0];
        maps.layer_mode = 4.0;
    }
}
