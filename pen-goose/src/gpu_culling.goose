// Large transform batches share one compute dispatch for the camera,
// directional cascades and local shadow faces. Pack cull.wgsl's input
// tables here, alongside the small-batch fallback in gpu_instances.
import std;
import dictionary;
import binary;
import packets;
import asset_data;
import gpu;
import gpu_pyramid;
import gpu_wire;
import gpu_draw;
import gpu_clusters;
import gpu_depth;
import math_ext;
import protocol;
import scene_data;
import scene_lights;

const INSTANCE_THRESHOLD: i64 = 32;

struct CullPass {
    layout: u32 = 0, pipeline: u32 = 0, group: u32 = 0,
    params: u32 = 0, batches: u32 = 0, input: u32 = 0, output: u32 = 0, commands: u32 = 0,
    batch_capacity: i64 = 0, input_capacity: i64 = 0,
    output_capacity: i64 = 0, command_capacity: i64 = 0,
    depth_view: u32 = 0,
    cascades: i64 = 0, capture: i64 = 0,
    entries: i64 = 0,
    bytes: i64 = 0, uploaded: i64 = 0, transforms: i64 = 0,
}

fn cull_init(g: GpuFrame&, pass: CullPass&) {
    pass.layout = g_id(g);
    g_words(g,[G_LAYOUT,pass.layout,6,0,G_CS,G_BIND_UNIFORM,0,0,
               1,G_CS,G_BIND_STORAGE,0,0,2,G_CS,G_BIND_STORAGE,0,0,
               3,G_CS,G_BIND_MUTABLE,0,0,4,G_CS,G_BIND_MUTABLE,0,0,5,G_CS,G_BIND_FLOAT,G_D2,0]);
    let shader = g_shader(g,embed_file("../../crates/pen-render/src/shaders/cull.wgsl"));
    pass.pipeline = g_compute(g,shader,"main",[pass.layout]);
    pass.params = g_buffer(g,608*4,G_BUF_UNIFORM);
    pass.batches = g_id(g);
    pass.input = g_id(g);
    pass.output = g_id(g);
    pass.commands = g_id(g);
    pass.group = g_id(g);
}

fn cull_view(params: f32[:], index: i64, vp: const Mat4&) {
    let planes = clipping_planes(vp);
    cluster_planes(params,32+index*24,planes);
}

// Preserve the inactive tail when a table shrinks. Compare bytes so
// changes to integer fields, NaN payloads and signed zero survive.
fn resident_upload(g: GpuFrame&, id: u32, previous: u8[>..]&, data: const u8[:], replaced: bool) -> i64 {
    if replaced { previous.clear(); }
    let common = min(previous.len,data.len);
    var first: i64 = 0;
    var end = data.len;
    if previous[..common] == data[..common] { first = common; }
    else {
        while first < common && previous[first] == data[first] { first += 1; }
        first -= first%4;
    }
    if end == common {
        while end > first && previous[end-1] == data[end-1] { end -= 1; }
        end = ((end+3)/4)*4;
    } else { previous.resize(end,0); }
    if first < end {
        g_upload(g,id,first as u32,data[first..end]);
        for i in first..end { previous[i] = data[i]; }
    }
    return end-first;
}

fn instance_key(mesh: i64, mat: i64) -> u64 {
    return ((mesh as u64)<<32) | (mat as u64);
}

// A retained batch with fixed GPU slots cannot grow. A smaller batch
// accepts immediate draws of the same (mesh, catalog material), without
// folding in a different material by parameter equivalence alone.
fn instance_partitions(draws: MeshDraw[:], start: i64, count: i64, materials: i64) {
    if count == 0 { return; }
    var sizes = dictionary<u64,i64> {};
    var members = dictionary<u64,bool> {};
    for d in draws {
        if d.batch == 0 || d.source < start || d.source >= start+count { continue; }
        members.insert(instance_key(d.mesh,d.material),true);
        if d.radius >= 0.0 {
            sizes.update(instance_key(d.mesh,d.batch_material),0) { n =>
                n += 1;
            };
        }
    }
    for &d in draws {
        if d.batch == 0 { continue; }
        let size = sizes.get(instance_key(d.mesh,d.batch_material));
        let fixed = size && size >= INSTANCE_THRESHOLD;
        if d.source >= start && d.source < start+count {
            d.gpu_resident = fixed;
        } else if fixed || !members.contains(instance_key(d.mesh,d.material)) {
            d.batch_material += materials;
        }
    }
}

// Reflection probes cull against a single box enclosing all six faces.
fn capture_box(p: const f32[:], capture: i64) -> Mat4 {
    let at = capture+LANE_REFLECTION_PROBE_POSITION;
    let scale: f32 = 1.0/p[capture+LANE_REFLECTION_PROBE_FAR];
    var box = mat4_identity();
    box.m[0] = scale;
    box.m[5] = scale;
    box.m[10] = 0.5*scale;
    box.m[12] = -p[at]*scale;
    box.m[13] = -p[at+1]*scale;
    box.m[14] = 0.5-0.5*p[at+2]*scale;
    return box;
}

fn cull_before(a: const MeshDraw&, b: const MeshDraw&) -> bool {
    if a.gpu_resident != b.gpu_resident { return a.gpu_resident; }
    if a.batch_material != b.batch_material { return a.batch_material < b.batch_material; }
    if a.mesh != b.mesh { return a.mesh < b.mesh; }
    return a.offset < b.offset;
}

// The cached permutation has unique indices. Equal cardinality and
// current membership prove coverage. Check the sort keys in one pass
// so animated transforms can reuse the order without caching visibility.
fn cull_order_valid(draws: const MeshDraw[:], order: const i64[:], count: i64) -> bool {
    if order.len != count { return false; }
    for i,k in order {
        if i >= draws.len || draws[i].batch == 0 || !(draws[i].radius >= 0.0) { return false; }
        if k > 0 && cull_before(draws[i],draws[order[k-1]]) { return false; }
    }
    return true;
}

fn cull_dispatch<Flush>(g: GpuFrame&, pass: CullPass&, z: const DepthPyramid&, assets: const AssetStore&, p: const f32[:],
                 lay: const PacketLayout&, local: const LightFace[:], capture: i64, draws: MeshDraw[:],
                 meshes: const MeshBuffers[:], uniforms: const f32[:],
                 view_cache: u8[>..]&, batch_cache: u8[>..]&, command_cache: u8[>..]&,
                 fixed_cache: f32[>..]&, input_cache: f32[>..]&, order: i64[>..]&) {
    pass.cascades = if p[HDR_SHADOW_TEXELS] > 0.0 { p[HDR_CASCADE_COUNT] as! i64 } else { 0 };
    pass.capture = 1+pass.cascades+local.len;
    if draws.len < INSTANCE_THRESHOLD { return; }
    var eligible: i64 = 0;
    for draw in draws {
        if draw.batch != 0 && draw.radius >= 0.0 { eligible += 1; }
    }
    if eligible < INSTANCE_THRESHOLD { return; }
    if !cull_order_valid(draws,order,eligible) {
        order.clear();
        for draw,i in draws {
            if draw.batch != 0 && draw.radius >= 0.0 { order.push(i); }
        }
        sort(order) { i,j => cull_before(draws[i],draws[j]) };
    }
    // A single enclosing box selects instances for all six faces.
    let views = pass.capture+(if capture >= 0 { 1 } else { 0 });
    let all = ((1 as u32) << (views as u32))-1;
    let noncaster: u32 = if capture >= 0 { 1 | ((1 as u32) << (pass.capture as u32)) } else { 1 };
    var batches: f32[>..] = [];
    var instances: f32[>..] = [];
    var commands: u32[>..] = [];
    var capacity: i64 = 0;
    var cursor: i64 = 0;
    while cursor < order.len {
        let start = cursor;
        let leader = order[start];
        let d .= draws[leader];
        cursor += 1;
        while cursor < order.len {
            let other .= draws[order[cursor]];
            if other.mesh != d.mesh || other.batch_material != d.batch_material { break; }
            cursor += 1;
        }
        let count = cursor-start;
        if count < INSTANCE_THRESHOLD { continue; }
        let margin = g.programs[assets.materials[d.material].shader_id].stages.margin;
        let mesh .= assets.meshes[d.mesh];
        let levels: i64 = if margin > 0.0 { 1 } else { mesh.levels };
        let visible = if d.casts { all } else { noncaster };
        let active = popcount(visible) as i64;
        let needed = capacity+count*active*levels;
        // A WebGPU storage binding is guaranteed up to 128 MiB. Keep
        // batches that do not fit on the ordinary CPU visibility path.
        if needed*80 > 134217728 { continue; }
        if d.gpu_resident { g.stats.resident += count; }
        for i in order[start..cursor] {
            draws[i].gpu_batch = true;
            let at = (draws[i].offset as i64)/4;
            instances.append(uniforms[at..at+16]);
            instances.append(uniforms[at+40..at+44]);
        }
        draws[leader].gpu_count = count;
        draws[leader].gpu_levels = levels;
        draws[leader].gpu_output = capacity;
        draws[leader].gpu_command = commands.len/5;
        let b = meshes[d.mesh].sphere;
        batches.append([b[0],b[1],b[2],b[3]+margin]);
        batches.append(mesh.lod_errors);
        let begin = binary::f32_of_bits(pass.entries as u32);
        batches.append([begin,binary::f32_of_bits(count as u32),binary::f32_of_bits(visible),
                        binary::f32_of_bits(levels as u32),binary::f32_of_bits(capacity as u32),
                        binary::f32_of_bits((commands.len/5) as u32),begin,0.0]);
        for _ in active {
            var first: u32 = 0;
            for level in levels {
                let indices = if level == 0 { mesh.idx_count } else { mesh.lod_counts[level] };
                commands.append([indices as u32,0,first,0,0]);
                first += indices as u32;
            }
        }
        capacity = needed;
        pass.entries += count;
    }
    if pass.entries == 0 { return; }
    let fresh = pass.layout == 0;
    if fresh { cull_init(g,pass); }
    let grow_batches = batches.len*4 > pass.batch_capacity;
    let grow_input = instances.len*4 > pass.input_capacity;
    let grow_commands = commands.len*4 > pass.command_capacity;
    let depth = if z.ready { z.image } else { g.white };
    let rebind = pass.depth_view != depth || batches.len*4 > pass.batch_capacity ||
                 instances.len*4 > pass.input_capacity || capacity*80 > pass.output_capacity ||
                 commands.len*4 > pass.command_capacity;
    g_grow_buffer(g,pass.batches,pass.batch_capacity,batches.len*4,G_BUF_STORAGE);
    g_grow_buffer(g,pass.input,pass.input_capacity,instances.len*4,G_BUF_STORAGE);
    g_grow_buffer(g,pass.output,pass.output_capacity,capacity*80,G_BUF_STORAGE|G_BUF_VERTEX);
    g_grow_buffer(g,pass.commands,pass.command_capacity,commands.len*4,G_BUF_STORAGE|G_BUF_INDIRECT);
    if rebind {
        pass.depth_view = depth;
        g_bind(g,pass.group,pass.layout,[pass.params,pass.batches,pass.input,pass.output,pass.commands,depth]);
    }
    var values: f32[608] = [0.0;608];
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(proj,view);
    values[0] = binary::f32_of_bits(views as u32);
    values[1] = (abs_f64(proj.m[5])*(g.scene_h as f64)*0.5) as! f32;
    if z.ready {
        values[2] = binary::f32_of_bits(1);
        values[3] = binary::f32_of_bits(z.levels as u32);
        if g.reversed_z { values[7] = binary::f32_of_bits(1); }
        let width = g.scene_w as f32;
        let height = g.scene_h as f32;
        copy_lanes(values,12,[width,height,1.0/width,1.0/height]);
        copy_lanes(values,16,z.matrix);
    }
    values[4] = binary::f32_of_bits((batches.len/16) as u32);
    values[5] = binary::f32_of_bits(pass.entries as u32);
    values[6] = binary::f32_of_bits((((pass.entries+63)/64)*64) as u32);
    for i in 4 { values[8+i] = vp.m[4*i+3] as! f32; }
    cull_view(values,0,vp);
    let base = lay.lights_start+lay.lights_count*LIGHT_FLOATS;
    let sun = mat4_from_f32(p,HDR_SHADOW_VIEW);
    for i in pass.cascades {
        let projection = mat4_from_f32(p,base+i*CASCADE_FLOATS);
        let matrix = mat4_mul(projection,sun);
        cull_view(values,1+i,matrix);
    }
    for face,i in local { cull_view(values,1+pass.cascades+i,face.vp); }
    if capture >= 0 {
        let box = capture_box(p,capture);
        cull_view(values,pass.capture,box);
    }
    pass.bytes = 4*(values.len+batches.len+commands.len);
    pass.uploaded = resident_upload(g,pass.params,view_cache,bytes_of(values[..32+24*views]),fresh);
    pass.uploaded += resident_upload(g,pass.batches,batch_cache,bytes_of(batches[..]),grow_batches);
    pass.uploaded += resident_upload(g,pass.commands,command_cache,bytes_of(commands[..]),grow_commands);
    // Keep retained rows in a stable prefix. An edit to one transform
    // should not rewrite unrelated batches or the immediate stream.
    let split = g.stats.resident*20;
    let relocated = grow_input || fixed_cache.len != split;
    let fixed_bytes,fixed_writes = g_records<Flush>(g,pass.input,fixed_cache,instances[..split],20,relocated);
    let bytes,writes = g_records<Flush>(g,pass.input,input_cache,instances[split..],20,relocated,split);
    pass.transforms = fixed_bytes+bytes;
    g.stats.instance_bytes += pass.transforms;
    g.stats.instance_writes += fixed_writes+writes;
    // The compute shader changes only the instance counts in the
    // indirect table. Clear these on the device before every dispatch.
    for i in commands.len/5 { g_words(g,[G_CLEAR_BUFFER,pass.commands,(20*i+4) as u32,4]); }
    g_words(g,[G_DISPATCH,pass.pipeline,1,pass.group,((pass.entries+63)/64) as u32,1,1]);
}

fn cull_draw(g: GpuFrame&, pass: const CullPass&, mesh: const MeshBuffers&, draw: const MeshDraw&, view: i64) {
    let size = mesh.vertices*((MESH_STRIDE*4) as u32);
    g_words(g,[G_VERTEX,0,mesh.vertex,0,size,G_VERTEX,1,mesh.vertex,size,size,G_INDEX,2,mesh.index,0,mesh.indices*4]);
    for level in draw.gpu_levels {
        let slot = view*draw.gpu_levels+level;
        let at = draw.gpu_output+slot*draw.gpu_count;
        g_words(g,[G_VERTEX,2,pass.output,(at*80) as u32,(draw.gpu_count*80) as u32,
                   G_DRAW_INDEXED_INDIRECT,pass.commands,((draw.gpu_command+slot)*20) as u32]);
    }
}
