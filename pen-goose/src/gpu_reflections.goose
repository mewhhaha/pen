// Local reflection probes share one scratch cube. A slot keeps its previous
// filtered cube visible until all six faces of the replacement are ready.
import std;
import gpu_light_grid;
import math;
import packets;
import gpu;
import gpu_wire;
import scene_data;
import math_ext;

struct ProbeSlot {
    id: i64 = -1, packet: i64 = -1, revision: i64 = -1,
    dirty: bool = false, capture: bool = false,
}
struct ProbeMemory {
    slots: ProbeSlot[8] = [ProbeSlot {};8],
    current: i64 = -1, revision: i64 = -1, done: i64 = 0,
}
struct ProbeChoice { id: i64, priority: i64, distance: f32, index: i64 }
struct ReflectionMaps {
    lights: CaptureLights = CaptureLights {},
    memory: ProbeMemory = ProbeMemory {}, planned: i64 = 0,
    table: u32 = 0, cubes: u32 = 0, scratch: u32 = 0,
    passes: u32 = 0, sky: u32 = 0, finish: u32 = 0, down: u32 = 0, filter: u32 = 0,
    resolved: u32 = 0, multi: u32 = 0, depth: u32 = 0, samples: u32 = 0,
    finish_group: u32 = 0, filter_group: u32 = 0,
    faces: u32[48] = [0;48], levels: u32[288] = [0;288],
    views: u32[6] = [0;6], cameras: u32[6] = [0;6], down_groups: u32[42] = [0;42],
}

fn probe_rank(a: ProbeChoice, b: ProbeChoice) -> bool {
    if a.priority != b.priority { return a.priority > b.priority; }
    if a.distance != b.distance { return a.distance < b.distance; }
    return a.id < b.id;
}

fn probe_plan(m: ProbeMemory&, p: const f32[:], start: i64, eye: const f32[:]) -> i64 {
    var candidates: ProbeChoice[>..] = [];
    for i in p[HDR_REFLECTION_PROBE_COUNT] as i64 {
        let at = start+i*REFLECTION_PROBE_FLOATS;
        let id = p[at+LANE_REFLECTION_PROBE_ID] as i64;
        var seen = false;
        for c in candidates { if c.id == id { seen = true; break; } }
        if seen { continue; }
        var distance: f32 = 0.0;
        for j in 3 {
            let d = abs(eye[j]-p[at+LANE_REFLECTION_PROBE_CENTER+j])-p[at+LANE_REFLECTION_PROBE_EXTENT+j];
            if d > 0.0 { distance += d*d; }
        }
        let length = sqrt(distance);
        distance = length*length;
        for slot in m.slots { if slot.id == id { distance *= 0.64; break; } }
        candidates.push(ProbeChoice {id,p[at+LANE_REFLECTION_PROBE_PRIORITY] as i64,distance,at});
    }
    sort(candidates) { a,b => probe_rank(a,b) };
    let count = min(8,candidates.len);
    for &slot,i in m.slots {
        slot.packet = -1;
        for c in candidates[..count] { if slot.id == c.id { slot.packet = c.index; break; } }
        if slot.packet < 0 {
            slot = ProbeSlot {};
            if m.current == i { m.current = -1; }
        }
    }
    var wanted: i64 = -1;
    for c in candidates[..count] {
        var index: i64 = -1;
        for slot,i in m.slots {
            if slot.id == c.id { index = i; break; }
            if slot.id < 0 && index < 0 { index = i; }
        }
        var slot = m.slots[index];
        slot.id = c.id;
        slot.packet = c.index;
        let flag = p[c.index+LANE_REFLECTION_PROBE_CAPTURE] > 0.0;
        if flag && !slot.capture {
            slot.dirty = true;
            if index == m.current { m.done = 0; }
        }
        slot.capture = flag;
        m.slots[index] = slot;
        let revision = p[c.index+LANE_REFLECTION_PROBE_REVISION] as i64;
        if !slot.dirty && revision == slot.revision {
            if index == m.current { m.current = -1; }
            continue;
        }
        if index == m.current && m.revision != revision { m.done = 0; m.revision = revision; }
        if wanted < 0 || (slot.revision < 0 && m.slots[wanted].revision >= 0) { wanted = index; }
    }
    if m.current < 0 && wanted >= 0 {
        m.current = wanted;
        m.revision = p[m.slots[wanted].packet+LANE_REFLECTION_PROBE_REVISION] as i64;
        m.done = 0;
    }
    if m.current < 0 || p[HDR_LOADING] != 0.0 { return 0; }
    return min(6-m.done,p[HDR_REFLECTION_BUDGET] as i64);
}

fn probe_table(g: GpuFrame&, maps: const ReflectionMaps&, p: const f32[:]) {
    var rows: ProbeChoice[>..] = [];
    for slot,i in maps.memory.slots {
        if slot.revision >= 0 {
            rows.push(ProbeChoice {slot.id,p[slot.packet+LANE_REFLECTION_PROBE_PRIORITY] as i64,0.0,i});
        }
    }
    sort(rows) { a,b => probe_rank(a,b) };
    var data: f32[164] = [0.0;164];
    data[0] = rows.len as f32;
    for item,i in rows {
        let at = maps.memory.slots[item.index].packet;
        let dst = 4+20*i;
        let fields: i64[5] = [LANE_REFLECTION_PROBE_POSITION,LANE_REFLECTION_PROBE_CENTER,
            LANE_REFLECTION_PROBE_EXTENT,LANE_REFLECTION_PROBE_PARALLAX_CENTER,LANE_REFLECTION_PROBE_PARALLAX_EXTENT];
        for field,j in fields { copy_lanes(data,dst+j*4,p[at+field..at+field+3]); }
        data[dst+3] = item.index as f32;
        data[dst+7] = p[at+LANE_REFLECTION_PROBE_BLEND];
        data[dst+11] = item.priority as f32;
        if data[dst+16] > 0.0 && data[dst+17] > 0.0 && data[dst+18] > 0.0 { data[dst+15] = 1.0; }
    }
    g_upload(g,maps.table,0,bytes_of(data[..]));
}

fn probe_camera(scene: f32[:], face: i64, position: const f32[:], far: f32) {
    var forward: f32[3] = [0.0;3];
    forward[face/2] = if face%2 == 0 { 1.0 } else { -1.0 };
    var up: f32[3] = [0.0,1.0,0.0];
    if face/2 == 1 { up[1] = 0.0; up[2] = -forward[1]; }
    for &x in scene[..32] { x = 0.0; }
    for i in 3 {
        let j = (i+1)%3;
        let k = (i+2)%3;
        scene[4*i] = forward[j]*up[k]-forward[k]*up[j];
        scene[4*i+1] = up[i];
        scene[4*i+2] = -forward[i];
        for c in 3 { scene[12+c] -= position[i]*scene[4*i+c]; }
        scene[76+i] = position[i];
    }
    scene[15] = 1.0;
    scene[16] = 1.0;
    scene[21] = 1.0;
    scene[26] = far/(0.05-far);
    scene[27] = -1.0;
    scene[30] = 0.05*far/(0.05-far);
    scene[83] = 0.0;
}

fn probe_pipeline(g: GpuFrame&, shader: u32, entry: const u8[:], layouts: const u32[:]) -> u32 {
    let id = g_id(g);
    g_words(g,[G_PIPELINE,id,shader]); g_blob(g,"vertex");
    g_words(g,[shader]); g_blob(g,entry);
    g_words(g,[layouts.len as u32]); g_words(g,layouts);
    g_words(g,[0,4,G_CULL_NONE,1,1,0,1,G_RGBA16F,G_REPLACE,15]);
    return id;
}

fn probe_view(g: GpuFrame&, cube: u32, face: i64, level: i64) -> u32 {
    let id = g_id(g);
    g_words(g,[G_VIEW,id,cube,G_RGBA16F,G_D2,1,level as u32,1,face as u32,1]);
    return id;
}

fn probe_init(g: GpuFrame&, r: ReflectionMaps&, scene_layout: u32) {
    r.table = g_buffer(g,656,G_BUF_UNIFORM);
    r.passes = g_buffer(g,84*256,G_BUF_UNIFORM);
    r.sky = g_buffer(g,112*4,G_BUF_UNIFORM);
    r.resolved = g_texture(g,128,128,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW);
    r.scratch = g_id(g);
    r.cubes = g_id(g);
    g_words(g,[G_TEXTURE,r.scratch,128,128,6,8,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW,G_CUBE,
               G_TEXTURE,r.cubes,128,128,48,6,1,G_RGBA16F,G_TEX_SAMPLE|G_TEX_DRAW,G_CUBES]);
    var source: u8[>..] = [];
    source.append(embed_file("../../crates/pen-render/src/shaders/environment.wgsl"));
    source.append(embed_file("../../crates/pen-render/src/shaders/probe_finalise.wgsl"));
    let finish = g_shader(g,source);
    let face = g_id(g);
    let down = g_id(g);
    let filter = g_id(g);
    g_words(g,[G_LAYOUT,face,2,0,G_FS,G_BIND_UNIFORM,0,1,1,G_FS,G_BIND_IMAGE,G_D2,0,
               G_LAYOUT,down,3,0,G_FS,G_BIND_UNIFORM,0,1,2,G_FS,G_BIND_IMAGE,G_D2,0,3,G_FS,G_BIND_SAMPLER,0,0,
               G_LAYOUT,filter,3,0,G_FS,G_BIND_UNIFORM,0,1,1,G_FS,G_BIND_IMAGE,G_CUBE,0,3,G_FS,G_BIND_SAMPLER,0,0]);
    r.finish = probe_pipeline(g,finish,"fragment",[scene_layout,face]);
    let program = g_shader(g,embed_file("../../crates/pen-render/src/shaders/probe_filter.wgsl"));
    r.down = probe_pipeline(g,program,"downsample",[down]);
    r.filter = probe_pipeline(g,program,"prefilter",[filter]);
    r.finish_group = g_id(g);
    r.filter_group = g_id(g);
    g_words(g,[G_GROUP,r.finish_group,face,2,0,r.passes,0,32,1,r.resolved,0,0,
               G_GROUP,r.filter_group,filter,3,0,r.passes,0,32,1,r.scratch,0,0,3,g.linear,0,0]);
    var values: f32[5376] = [0.0;5376];
    for i in 48 {
        r.faces[i] = probe_view(g,r.scratch,i%6,i/6);
        if i >= 42 { continue; }
        let group = g_id(g);
        r.down_groups[i] = group;
        g_words(g,[G_GROUP,group,down,3,0,r.passes,0,32,2,r.faces[i],0,0,3,g.linear,0,0]);
        values[(6+i)*64+3] = (64>>(i/6)) as f32;
    }
    // A one-to-one sample of level zero copies it into an array layer
    // using the same pass on both WebGPU implementations.
    for i in 36 {
        let at = (48+i)*64;
        values[at] = (i%6) as f32;
        values[at+1] = ((i/6) as f32)/5.0;
        values[at+2] = 96.0;
        values[at+3] = (128>>(i/6)) as f32;
        values[at+4] = 128.0;
    }
    g_upload(g,r.passes,0,bytes_of(values[..]));
}

fn probe_targets(g: GpuFrame&, r: ReflectionMaps&, samples: u32) {
    if r.samples == samples { return; }
    if r.depth == 0 { r.depth = g_id(g); }
    g_words(g,[G_TEXTURE,r.depth,128,128,1,1,samples,G_DEPTH_STENCIL,G_TEX_DRAW,G_D2]);
    if samples > 1 {
        if r.multi == 0 { r.multi = g_id(g); }
        g_words(g,[G_TEXTURE,r.multi,128,128,1,1,samples,G_RGBA16F,G_TEX_DRAW,G_D2]);
    }
    r.samples = samples;
}

fn probe_finish(g: GpuFrame&, r: const ReflectionMaps&, face: i64, position: const f32[:]) {
    let values: f32[8] = [face as f32,128.0,0.0,0.0,position[0],position[1],position[2],0.0];
    let offset = (face*256) as u32;
    g_upload(g,r.passes,offset,bytes_of(values[..]));
    g_words(g,[G_BEGIN,1,r.faces[face],0,2,0,0,0,0,0,G_SET_PIPELINE,r.finish,
               G_SET_GROUP,0,r.cameras[face],0,G_SET_GROUP,1,r.finish_group,1,offset,G_DRAW,3,1,0,0,G_END]);
}

fn probe_filter(g: GpuFrame&, r: ReflectionMaps&, slot: i64) {
    for group,i in r.down_groups {
        g_words(g,[G_BEGIN,1,r.faces[6+i],0,2,0,0,0,0,0,G_SET_PIPELINE,r.down,
                   G_SET_GROUP,0,group,1,((6+i)*256) as u32,G_DRAW,3,1,0,0,G_END]);
    }
    for i in 36 {
        let dst = slot*36+i;
        if r.levels[dst] == 0 { r.levels[dst] = probe_view(g,r.cubes,slot*6+i%6,i/6); }
        let pipeline = if i < 6 { r.down } else { r.filter };
        let group = if i < 6 { r.down_groups[i] } else { r.filter_group };
        g_words(g,[G_BEGIN,1,r.levels[dst],0,2,0,0,0,0,0,G_SET_PIPELINE,pipeline,
                   G_SET_GROUP,0,group,1,((48+i)*256) as u32,G_DRAW,3,1,0,0,G_END]);
    }
}
