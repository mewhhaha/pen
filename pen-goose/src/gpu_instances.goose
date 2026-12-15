// Frame transforms use vertex_instanced. These buffers belong to the
// view, so a light can still draw casters outside the main camera.
import std;
import gpu;
import gpu_wire;
import gpu_draw;
import scene_lights;
import gpu_depth;
import packets;
import scene_data;

struct InstanceBuffer {
    id: u32 = 0,
    capacity: i64 = 0,
}

struct InstanceViews {
    used: i64 = 0,
    buffers: InstanceBuffer[MAX_LOCAL_FACES+MAX_CASCADES+2] = [InstanceBuffer {};MAX_LOCAL_FACES+MAX_CASCADES+2],
}

struct InstanceRange {
    skip: bool = false,
    offset: u32 = 0,
    count: u32 = 0,
}

fn instance_before(a: const MeshDraw&, b: const MeshDraw&) -> bool {
    if a.batch_material != b.batch_material { return a.batch_material < b.batch_material; }
    if a.mesh != b.mesh { return a.mesh < b.mesh; }
    if a.first != b.first { return a.first < b.first; }
    return a.offset < b.offset;
}

fn instance_ranges(g: GpuFrame&, views: InstanceViews&, draws: const MeshDraw[:], uniforms: const f32[:],
                   depth: bool, camera: bool, frustum: Frustum, ranges: InstanceRange[>..]&) -> u32 {
    var order: i64[>..] = [];
    ranges.resize(draws.len,InstanceRange {});
    for draw,i in draws {
        if depth && (draw.depth_pipeline == 0 || (!camera && !draw.casts)) { ranges[i].skip = true; continue; }
        if draw.gpu_batch {
            ranges[i].skip = draw.gpu_count == 0;
            // Console reports use the same bounds as the shader. Timing-only
            // runs skip the per-instance counts, as in the native renderer.
            if g.report_visibility {
                if !depth && !draw.hidden {
                    g.stats.instances += 1;
                    g.stats.triangles += (draw.count as i64)/3;
                }
                if !camera && !intersects(frustum,draw.center,draw.radius) { g.stats.shadow_culled += 1; }
            }
            continue;
        }
        if camera {
            if draw.hidden { ranges[i].skip = true; continue; }
        } else if draw.radius >= 0.0 && !intersects(frustum,draw.center,draw.radius) {
            g.stats.shadow_culled += 1;
            ranges[i].skip = true;
            continue;
        }
        if draw.batch != 0 { order.push(i); }
    }
    if order.len == 0 { return 0; }
    sort(order) { i,j => instance_before(draws[i],draws[j]) };
    var data: f32[>..] = [];
    var head = order[0];
    for i in order {
        let d = draws[i];
        let first = draws[head];
        if d.mesh != first.mesh || d.batch_material != first.batch_material || d.first != first.first {
            head = i;
            ranges[i].offset = (4*data.len) as u32;
        }
        ranges[i].skip = head != i;
        ranges[head].count += 1;
        let at = (d.offset as i64)/4;
        data.append(uniforms[at..at+16]);
        data.append(uniforms[at+40..at+44]);
    }
    // Every pass recorded here executes on submission. Give each a
    // different buffer so queued writes cannot replace a previous view.
    let index = views.used;
    views.used += 1;
    var buffer = views.buffers[index];
    if buffer.id == 0 {
        let sized = g.sized;
        g.sized = false;
        buffer.id = g_id(g);
        g.sized = sized;
    }
    g_grow_buffer(g,buffer.id,buffer.capacity,4*data.len,G_BUF_VERTEX);
    views.buffers[index] = buffer;
    g_upload(g,buffer.id,0,bytes_of(data[..]));
    g.stats.instance_bytes += data.len*4;
    g.stats.instance_writes += 1;
    return buffer.id;
}

fn instance_draw(g: GpuFrame&, mesh: const MeshBuffers&, draw: const MeshDraw&, buffer: u32, r: InstanceRange) {
    let size = mesh.vertices*((MESH_STRIDE*4) as u32);
    g_words(g,[G_VERTEX,0,mesh.vertex,0,size,G_VERTEX,1,mesh.vertex,size,size,
               G_VERTEX,2,buffer,r.offset,r.count*80,G_INDEX,2,mesh.index,0,mesh.indices*4,
               G_DRAW_INDEXED,draw.count,r.count,draw.first,0,0]);
}
