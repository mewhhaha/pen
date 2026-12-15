// Camera-space tiles and atlas sprites (Pen extension 65009). Parse the
// complete payload before allocating GPU resources. Malformed world
// records are ignored as a unit by the reference renderer.
import std;
import binary;
import math_ext;
import protocol;
import gpu;
import gpu_radiance2d;
import gpu_wire;
import asset_data;
import scene_data;

struct WorldRecords {
    flags: u32 = 0, tiles: i64 = 0, sprites: i64 = 0, emitters: i64 = 0,
    offsets: i64[64] = [0;64],
    start: i64 = 0, actors: i64 = 0,
}

struct TileMap {
    params: u32 = 0, cells: u32 = 0, capacity: i64 = 0, group: u32 = 0,
}

struct WorldPass {
    layout: u32 = 0, sampler: u32 = 0,
    camera: u32 = 0, sprites: u32 = 0, capacity: i64 = 0,
    maps: TileMap[64] = [TileMap {};64],
    tile_pipeline: u32[2] = [0;2], sprite_pipeline: u32[2] = [0;2],
    radiance: Radiance2d = Radiance2d {},
}

fn world_dimension(x: f32, limit: i64) -> i64 {
    return clamp_f64((x as f64)+0.5,1.0,limit as f64) as! i64;
}

fn read_world(p: const f32[:], lay: const PacketLayout&, r: WorldRecords&) -> bool {
    var at = lay.extras_end+2;
    var end: i64 = 0;
    while at < p.len {
        let start = at+2;
        at = start+(p[at+1] as! i64);
        if p[start-2] == 65009.0 { r.start = start; end = at; }
    }
    if end-r.start < 8 { return false; }
    let h = p[r.start..end];
    let tiles,ok1 = check_count(h,4,64);
    let sprites,ok2 = check_count(h,5,65536);
    let emitters,ok3 = check_count(h,6,4096);
    if !ok1 || !ok2 || !ok3 { return false; }
    r.flags = clamp_f64((h[7] as f64)+0.5,0.0,255.0) as! u32;
    r.tiles = tiles;
    r.sprites = sprites;
    r.emitters = emitters;
    r.actors = end-sprites*25-emitters*9;
    at = r.start+(if (r.flags&3) == 0 { 8 } else { 14 });
    for i in tiles {
        if at+15 > r.actors { return false; }
        r.offsets[i] = at;
        at += 15+world_dimension(p[at+5],1024)*world_dimension(p[at+6],1024);
    }
    return at == r.actors;
}

fn world_camera(g: const GpuFrame&, h: const f32[:], camera: f32[:]) {
    let zoom: f32 = if h[2] > 0.0 { h[2] } else { 1.0 };
    let sx = 2.0*zoom/(g.width as f32);
    let sy = 2.0*zoom/(g.height as f32);
    let c = cos_pure(h[3] as f64) as! f32;
    let s = sin_pure(h[3] as f64) as! f32;
    let a = c*sx;
    let b = -s*sx;
    let d = s*sy;
    let e = c*sy;
    copy_lanes(camera,0,[a,d,0.0,0.0,b,e,0.0,0.0,0.0,0.0,1.0,0.0,-a*h[0]-b*h[1],-d*h[0]-e*h[1],0.0,1.0]);
}

fn world_pipeline(g: GpuFrame&, layout: u32, shader: u32, format: u32) -> u32 {
    let id = g_id(g);
    g_words(g,[G_PIPELINE,id,shader]); g_blob(g,"vs_main");
    g_words(g,[shader]); g_blob(g,"fs_main");
    g_words(g,[1,layout,0,4,G_CULL_NONE,1,1,0,1,format,G_ALPHA,15,G_DROP,shader]);
    g.unused_ids.push(shader);
    return id;
}

fn world_material(assets: const AssetStore&, value: f32) -> i64 {
    if !is_finite_f32(value) || value < 0.0 || value >= (assets.materials.len as f32) { return -1; }
    let id = ((value as f64)+0.5) as! i64;
    return if id < assets.materials.len { id } else { -1 };
}

fn world_atlas<Flush>(g: GpuFrame&, dir: const u8[:], assets: const AssetStore&, id: i64) -> u32 {
    if id < 0 { return g.white; }
    return g_image<Flush>(g,dir,assets,assets.materials[id].texture_id,false,g.white);
}

fn world_tile<Flush>(g: GpuFrame&, map: TileMap&, layout: u32, sampler: u32, dir: const u8[:],
                     assets: const AssetStore&, camera: const f32[:], tile: const f32[:]) {
    let atlas = world_atlas<Flush>(g,dir,assets,world_material(assets,tile[0]));
    let width = world_dimension(tile[5],1024);
    let height = world_dimension(tile[6],1024);
    var params: f32[32] = [0.0;32];
    copy_lanes(params,0,camera);
    copy_lanes(params,16,[tile[1],tile[2],max(tile[3],0.001),max(tile[4],0.001)]);
    for j in 4 {
        let dim = world_dimension(tile[5+j],if j < 2 { 1024 } else { 256 });
        params[20+j] = binary::f32_of_bits(dim as u32);
    }
    params[24] = tile[9];
    params[25] = tile[10];
    copy_lanes(params,28,tile[11..15]);
    var cells: u32[>..] = [];
    for x in tile[15..15+width*height] {
        cells.push(clamp_f64((x as f64)+0.5,0.0,16777215.0) as! u32);
    }
    if map.params == 0 {
        map.params = g_buffer(g,128,G_BUF_UNIFORM);
        map.cells = g_id(g);
        map.group = g_id(g);
    }
    g_grow_buffer(g,map.cells,map.capacity,cells.len*4,G_BUF_STORAGE);
    g_upload(g,map.params,0,bytes_of(params[..]));
    g_upload(g,map.cells,0,bytes_of(cells[..]));
    g_bind(g,map.group,layout,[map.params,map.cells,atlas,sampler]);
}

fn world_before(p: const f32[:], a: i64, b: i64, y_sort: bool) -> bool {
    if p[a+8] != p[b+8] { return p[a+8] < p[b+8]; }
    if y_sort && p[a+2] != p[b+2] { return p[a+2] > p[b+2]; }
    return a < b;
}

fn world_draw<Flush>(g: GpuFrame&, world: WorldPass&, bindings: u32[>..]&, dir: const u8[:], assets: const AssetStore&,
                     p: const f32[:], lay: const PacketLayout&) -> bool {
    var r = WorldRecords {};
    if !read_world(p,lay,r) { return true; }
    let mode = r.flags&3;
    let lit = mode != 0;
    let opaque = mode == 1;
    let empty = r.tiles == 0 && r.sprites == 0;
    if !lit && empty { return true; }
    let surface: i64 = if lit { 1 } else { 0 };
    let format = if lit { G_RGBA16F } else { g.drawing };
    if world.layout == 0 {
        world.layout = g_id(g);
        world.sampler = g_sampler(g,1,2,1,0);
        world.camera = g_buffer(g,64,G_BUF_UNIFORM);
        world.sprites = g_id(g);
        let all = G_VS|G_FS;
        g_words(g,[G_LAYOUT,world.layout,4,0,all,G_BIND_UNIFORM,0,0,1,all,G_BIND_STORAGE,0,0,
                   2,G_FS,G_BIND_IMAGE,G_D2,0,3,G_FS,G_BIND_SAMPLER,0,0]);
    }
    var camera: f32[16] = [0.0;16];
    world_camera(g,p[r.start..],camera);
    if r.tiles > 0 && world.tile_pipeline[surface] == 0 {
        let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/render2d_tilemap.wgsl"));
        world.tile_pipeline[surface] = world_pipeline(g,world.layout,shader,format);
    }
    for i in r.tiles {
        world_tile<Flush>(g,world.maps[i],world.layout,world.sampler,dir,assets,camera,p[r.offsets[i]..]);
        if g.bytes.len >= G_CHUNK { Flush(g); }
    }

    var groups: u32[>..] = [];
    if r.sprites > 0 {
        if world.sprite_pipeline[surface] == 0 {
            let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/render2d_sprites.wgsl"));
            world.sprite_pipeline[surface] = world_pipeline(g,world.layout,shader,format);
        }
        var order: i64[>..] = [];
        for i in r.sprites { order.push(r.actors+i*25); }
        let y_sort = (r.flags&4) != 0;
        sort(order) { i,j => world_before(p,i,j,y_sort) };
        let size = r.sprites*96;
        if size > world.capacity {
            g_grow_buffer(g,world.sprites,world.capacity,size,G_BUF_STORAGE);
            for group in bindings {
                if group != 0 { g_words(g,[G_DROP,group]); g.unused_ids.push(group); }
            }
            bindings.clear();
        }
        bindings.resize(assets.materials.len+1,0);
        var data: f32[>..] = [];
        for at in order {
            let id = world_material(assets,p[at]);
            if bindings[id+1] == 0 {
                let atlas = world_atlas<Flush>(g,dir,assets,id);
                bindings[id+1] = g_bind_group(g,world.layout,[world.camera,world.sprites,atlas,world.sampler]);
            }
            groups.push(bindings[id+1]);
            data.append(p[at+1..at+25]);
        }
        if g.bytes.len+size > G_CHUNK { Flush(g); }
        g_upload(g,world.camera,0,bytes_of(camera[..]));
        g_upload(g,world.sprites,0,bytes_of(data[..]));
    }
    if lit {
        if world.radiance.scene == 0 { radiance_init(g,world.radiance); }
        if !radiance_grid(g,world.radiance,p[r.start+8..r.start+14]) { return false; }
        let at = r.actors+r.sprites*25;
        radiance_emit(g,world.radiance,p[at..at+r.emitters*9]);
        let clear: u32 = if opaque && empty { 0x3f800000 } else { 0 };
        g_words(g,[G_BEGIN,1,world.radiance.albedo,0,2,clear,clear,clear,clear,0]);
    } else {
        g_words(g,[G_BEGIN,1,g.target,0,1,0,0,0,0,0]);
    }
    if r.tiles > 0 {
        g_words(g,[G_SET_PIPELINE,world.tile_pipeline[surface]]);
        for i in r.tiles { g_words(g,[G_SET_GROUP,0,world.maps[i].group,0,G_DRAW,6,1,0,0]); }
    }
    if r.sprites > 0 {
        g_words(g,[G_SET_PIPELINE,world.sprite_pipeline[surface]]);
        // Batch adjacent atlas runs only after sorting across materials.
        var start: i64 = 0;
        while start < groups.len {
            var end = start+1;
            while end < groups.len && groups[end] == groups[start] { end += 1; }
            g_words(g,[G_SET_GROUP,0,groups[start],0,G_DRAW,6,(end-start) as u32,0,start as u32]);
            start = end;
        }
    }
    g_words(g,[G_END]);
    if lit { radiance_finish(g,world.radiance,p[r.start+8..r.start+14],opaque); }
    return true;
}
