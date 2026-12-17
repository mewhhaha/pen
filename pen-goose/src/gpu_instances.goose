// Build one transform stream for the camera, shadow layers and reflection
// capture. Color and depth passes use the same camera placement.
import std;
import dictionary;
import math_ext;
import gpu;
import gpu_wire;
import gpu_draw;
import gpu_culling;
import scene_lights;
import gpu_depth;
import packets;
import protocol;
import scene_data;

struct InstanceBuffer {
    id: u32 = 0,
    capacity: i64 = 0,
}

struct InstanceRange {
    visible: bool = false,
    skip: bool = false,
    offset: u32 = 0,
    count: u32 = 0,
}

// The visible list of an individual draw may change independently of its
// batch. Keep single-placement batches together so a visibility change
// in a larger batch does not shift all the singletons in later views.
struct CpuPlacement {
    index: i64,
    batch: i64,
    level: u32,
    offset: u32,
}

fn cpu_order(draws: const MeshDraw[:], retained: i64, count: i64, order: CpuPlacement[>..]&) -> i64 {
    var packet: i64[>..] = [];
    packet.resize(draws.len,-1);
    for draw,i in draws {
        if draw.source >= packet.len { packet.resize(draw.source+1,-1); }
        packet[draw.source] = i;
    }
    var shared = dictionary<u64,i64> {};
    var sizes: i64[>..] = [];
    // The retained table assigns batch IDs first. The members of each
    // batch still appear in packet order, including immediate prefixes.
    for pass in (if count > 0 { 2 } else { 1 }) {
        for i in packet {
            if i < 0 { continue; }
            let d .= draws[i];
            if d.batch == 0 || d.gpu_batch { continue; }
            if count > 0 && (d.source >= retained && d.source < retained+count) != (pass == 0) { continue; }
            let batch = shared.get_or_insert(instance_key(d.mesh,d.batch_material),sizes.len);
            if batch == sizes.len { sizes.push(0); }
            sizes[batch] += 1;
            order.push(CpuPlacement {i,batch,d.first,d.offset});
        }
    }
    var single: i64 = 0;
    for &entry in order {
        if sizes[entry.batch] == 1 { single += 1; }
        else { entry.batch += sizes.len; }
    }
    sort(order) { a,b =>
        if a.batch != b.batch { a.batch < b.batch }
        else if a.level != b.level { a.level < b.level }
        else { a.offset < b.offset }
    };
    return single;
}

fn instance_plan<Flush>(g: GpuFrame&, buffer: InstanceBuffer&, ranges: InstanceRange[>..]&, previous: f32[>..]&,
                        draws: const MeshDraw[:], uniforms: const f32[:], p: const f32[:], lay: const PacketLayout&,
                        local: const LightFace[:], cascades: i64, capture: i64, retained_count: i64) {
    var planes: Frustum[>..] = [];
    // Camera visibility was computed with the chosen detail level.
    planes.push(Frustum {});
    let base = lay.lights_start+lay.lights_count*LIGHT_FLOATS;
    let sun = mat4_from_f32(p,HDR_SHADOW_VIEW);
    for i in cascades {
        let proj = mat4_from_f32(p,base+i*CASCADE_FLOATS);
        let vp = mat4_mul(proj,sun);
        planes.push(clipping_planes(vp));
    }
    for face in local { planes.push(clipping_planes(face.vp)); }
    let shadow_end = planes.len;
    if capture >= 0 { let box = capture_box(p,capture); planes.push(clipping_planes(box)); }
    let n = draws.len;
    ranges.clear();
    ranges.resize(n*planes.len,InstanceRange {});
    for d,i in draws {
        if d.gpu_batch && g.report_visibility && !d.hidden {
            g.stats.instances += 1;
            g.stats.triangles += (d.count as i64)/3;
        }
        ranges[i].skip = if d.gpu_batch { d.gpu_count == 0 } else { d.hidden };
        for view in 1..planes.len {
            let shadow = view < shadow_end;
            var skip = if shadow { !d.casts || d.depth_pipeline == 0 } else { d.translucent || d.visible != 0 };
            if !skip && (!d.gpu_batch || g.report_visibility) && d.radius >= 0.0 &&
               !intersects(planes[view],d.center,d.radius) {
                if shadow { g.stats.shadow_culled += 1; }
                if !d.gpu_batch { skip = true; }
            }
            ranges[view*n+i].visible = !skip;
            ranges[view*n+i].skip = skip || (d.gpu_batch && d.gpu_count == 0);
        }
    }

    var order: CpuPlacement[>..] = [];
    let singles = cpu_order(draws,lay.retained_after,retained_count,order);
    var data: f32[>..] = [];
    // A singleton has the same transform in every view. Share its slot,
    // even when a different subset of the views can see it this frame.
    for entry in order[..singles] {
        let start = (entry.offset as i64)/4;
        let offset = (4*data.len) as u32;
        data.append(uniforms[start..start+16]);
        data.append(uniforms[start+40..start+44]);
        for view in planes.len {
            let at = view*n+entry.index;
            ranges[at].offset = offset;
            ranges[at].count = 1;
        }
    }

    // Compact the visible members within each batch. Reserve its maximum
    // extent so culling one member cannot invalidate unrelated shadow
    // bundles. Keep densely packed ranges for scenes with large fan-out.
    let groups = order[singles..];
    let stable = groups.len*planes.len <= 65536;
    for view in planes.len {
        var head: i64 = -1;
        var batch: i64 = -1;
        var level: u32 = 0;
        var first: i64 = 0;
        for entry,i in groups {
            if entry.batch != batch || entry.level != level {
                batch = entry.batch;
                level = entry.level;
                first = i;
                head = -1;
            }
            let at = view*n+entry.index;
            if ranges[at].skip { continue; }
            if head < 0 {
                head = at;
                if stable { data.resize((singles+view*groups.len+first)*20,0.0); }
                ranges[head].offset = (4*data.len) as u32;
            } else { ranges[at].skip = true; }
            ranges[head].count += 1;
            let start = (entry.offset as i64)/4;
            data.append(uniforms[start..start+16]);
            data.append(uniforms[start+40..start+44]);
        }
    }
    if data.len == 0 { previous.clear(); return; }
    if buffer.id == 0 {
        let sized = g.sized;
        g.sized = false;
        buffer.id = g_id(g);
        g.sized = sized;
    }
    let grow = 4*data.len > buffer.capacity;
    g_grow_buffer(g,buffer.id,buffer.capacity,4*data.len,G_BUF_VERTEX);
    let bytes,writes = g_records<Flush>(g,buffer.id,previous,data,20,grow);
    g.stats.instance_bytes += bytes;
    g.stats.instance_writes += writes;
}

fn instance_draw(g: GpuFrame&, mesh: const MeshBuffers&, draw: const MeshDraw&, buffer: u32, r: InstanceRange) {
    let size = mesh.vertices*((MESH_STRIDE*4) as u32);
    g_words(g,[G_VERTEX,0,mesh.vertex,0,size,G_VERTEX,1,mesh.vertex,size,size,
               G_VERTEX,2,buffer,r.offset,r.count*80,G_INDEX,2,mesh.index,0,mesh.indices*4,
               G_DRAW_INDEXED,draw.count,r.count,draw.first,0,0]);
}
