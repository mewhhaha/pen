// The render, shadow and velocity passes share the result of each morph
// job. Per-instance skin and color attributes stay in the original buffers.
import std;
import packets;
import asset_data;
import protocol;
import scene_data;
import gpu;
import gpu_draw;
import gpu_skin;
import gpu_wire;

struct MorphPass {
    layout: u32 = 0,
    pipeline: u32 = 0,
    params: u32 = 0,
    weights: u32 = 0,
    output: u32 = 0,
    param_bytes: i64 = 0,
    weight_bytes: i64 = 0,
    output_bytes: i64 = 0,
    groups: u32[>..] = [],
}

fn morph_init(g: GpuFrame&, m: MorphPass&) {
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/morph.wgsl"));
    m.layout = g_id(g);
    g_words(g,[G_LAYOUT,m.layout,5,0,G_CS,G_BIND_UNIFORM,0,0,
               1,G_CS,G_BIND_STORAGE,0,0,2,G_CS,G_BIND_STORAGE,0,0,
               3,G_CS,G_BIND_STORAGE,0,0,4,G_CS,G_BIND_MUTABLE,0,0]);
    m.pipeline = g_compute(g,shader,"main",[m.layout]);
    m.params = g_id(g);
    m.weights = g_id(g);
    m.output = g_id(g);
}

fn morph_buffer(g: GpuFrame&, id: u32, capacity: i64&, needed: i64, usage: u32) {
    if needed <= capacity { return; }
    capacity = max(needed,min(capacity*2,134217728));
    g_words(g,[G_BUFFER,id,capacity as u32,usage]);
}

fn morph_pass(g: GpuFrame&, m: MorphPass&, assets: const AssetStore&, p: const f32[:], lay: const PacketLayout&,
              draws: MeshDraw[:], meshes: const MeshBuffers[:], retained: i64) -> bool {
    let count = p[HDR_MORPH_WEIGHT_COUNT] as! i64;
    if count == 0 { return true; }
    let base = lay.bones_start+lay.bones_count*BONE_MATRIX_FLOATS;
    var offsets: i64[MAX_INSETS+2] = [0;MAX_INSETS+2];
    draw_offsets(p,lay,offsets);
    var head: i64[>..] = [];
    var next: i64[>..] = [];
    head.resize(lay.draws_count+lay.inset_draws_count,-1);
    target_lists(p,offsets,base,count,MORPH_WEIGHT_FLOATS,LANE_MORPH_WEIGHT_INSET,LANE_MORPH_WEIGHT_DRAW,head,next);

    var params: u32[>..] = [];
    var weights: f32[>..] = [];
    var jobs: i64[>..] = [];
    var vertices: i64 = 0;
    for &draw in draws {
        if draw.mesh >= assets.solid_base { continue; }
        var index = draw.source;
        if index >= lay.retained_after {
            if index < lay.retained_after+retained { continue; }
            index -= retained;
        }
        let mesh = assets.meshes[draw.mesh];
        if head[index] < 0 || mesh.targets == 0 { continue; }
        let start = weights.len;
        weights.resize(start+mesh.targets,0.0);
        var at = head[index];
        var active = false;
        while at >= 0 {
            let item = base+at*MORPH_WEIGHT_FLOATS;
            let target = p[item+LANE_MORPH_WEIGHT_TARGET] as! i64;
            if target < mesh.targets {
                weights[start+target] += p[item+LANE_MORPH_WEIGHT_WEIGHT];
                if weights[start+target] != 0.0 { active = true; }
            }
            at = next[at];
        }
        if !active { weights.resize(start,0.0); continue; }
        if m.pipeline == 0 { morph_init(g,m); }
        if (vertices+mesh.vert_count)*MESH_STRIDE*4 > 134217728 { return false; }
        draw.vertex = m.output;
        draw.vertex_offset = (vertices*MESH_STRIDE*4) as u32;
        params.append([mesh.vert_count as u32,mesh.targets as u32,start as u32,vertices as u32]);
        jobs.push(draw.mesh);
        params.resize(jobs.len*64,0);
        vertices += mesh.vert_count;
    }
    if jobs.len == 0 { return true; }
    morph_buffer(g,m.params,m.param_bytes,params.len*4,G_BUF_UNIFORM);
    morph_buffer(g,m.weights,m.weight_bytes,weights.len*4,G_BUF_STORAGE);
    morph_buffer(g,m.output,m.output_bytes,vertices*MESH_STRIDE*4,G_BUF_STORAGE|G_BUF_VERTEX);
    g_upload(g,m.params,0,bytes_of(params[..]));
    g_upload(g,m.weights,0,bytes_of(weights[..]));
    for id,i in jobs {
        if i >= m.groups.len { m.groups.push(g_id(g)); }
        let group = m.groups[i];
        let mesh = meshes[id];
        g_words(g,[G_GROUP,group,m.layout,5,0,m.params,(i*256) as u32,16,
                   1,mesh.vertex,0,mesh.vertices*((MESH_STRIDE*4) as u32),2,mesh.deltas,0,0,
                   3,m.weights,0,0,4,m.output,0,0,
                   G_DISPATCH,m.pipeline,1,group,(mesh.vertices+63)/64,1,1]);
    }
    return true;
}
