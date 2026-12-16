// One geometry per mesh, one placement per visible instance. Hardware
// builds acceleration structures from positions and affine transforms.
// Portable traversal uses two levels of adjacent-child trees.
import std;
import dictionary;
import gpu_culling;
import math;
import binary;
import packets;
import asset_data;
import gpu_draw;
import gpu;
import gpu_wire;
import math_ext;
import scene_data;

struct RayBox {
    lo: f32[3] = [3.4028234e38;3],
    hi: f32[3] = [-3.4028234e38;3],
}
struct RayItem {
    bounds: RayBox = RayBox {},
    center: f32[3] = [0.0;3],
    index: i64,
}
struct RayMesh {
    bounds: RayBox = RayBox {},
    attempted: bool = false,
    blas: u32 = 0,
    vertices: i64 = 0,
    nodes: i64 = 0, count: i64 = 0, triangles: i64 = 0,
}
struct RayObject {
    serial: u64 = 0,
    mesh: i64,
    bounds: RayBox,
    transform: f32[16],
    row: f32[40],
}
struct RayPool {
    geometry: u32 = 0, triangles: u32 = 0, instances: u32 = 0, tree: u32 = 0,
    tree_bytes: i64 = 0, instance_bytes: i64 = 0,
    geometry_bytes: i64 = 0, triangle_bytes: i64 = 0,
    // Float lanes before the replaceable solid meshes in each buffer.
    static_geometry: i64 = 0, static_triangles: i64 = 0,
    solid_revision: i64 = -1,
    world: RayBox = RayBox {},
    count: i64 = 0, node_count: i64 = 0, tri_count: i64 = 0,
    meshes: RayMesh[>..] = [],
}

// All three lighting shaders use the same traversal and binding contract.
fn traversal_source(hardware: bool) -> const u8[:] {
    if hardware { return embed_file("../../crates/pen-render/src/shaders/tlas_traversal_hw.wgsl"); }
    return embed_file("../../crates/pen-render/src/shaders/tlas_traversal.wgsl");
}

fn traversal_binding(hardware: bool) -> u32 {
    return if hardware { G_BIND_TLAS } else { G_BIND_STORAGE };
}

fn traversal_shader(code: u8[>..]&, source: const u8[:], hardware: bool) {
    let token = "// __TLAS_BINDING_1__";
    let at = find(source,token);
    code.append(source[..at]);
    if hardware { code.append("@group(0) @binding(1) var hw_tlas: acceleration_structure;"); }
    else { code.append("@group(0) @binding(1) var<storage, read> tlas_nodes: array<BvhNode>;"); }
    code.append(source[at+token.len..]);
}

fn ray_extend(bounds: RayBox&, other: const RayBox&) {
    for k in 3 {
        bounds.lo[k] = min(bounds.lo[k],other.lo[k]);
        bounds.hi[k] = max(bounds.hi[k],other.hi[k]);
    }
}

fn ray_area(b: const RayBox&) -> f32 {
    let x = b.hi[0]-b.lo[0];
    let y = b.hi[1]-b.lo[1];
    let z = b.hi[2]-b.lo[2];
    return 2.0*(x*y+y*z+z*x);
}

// Eight bins approximate the surface area cost of splitting a mesh.
// The smaller, dynamic instance tree uses the spatial midpoint.
fn ray_split(items: const RayItem[:], axis: i64, left: f32, extent: f32) -> f32 {
    var boxes: RayBox[8] = [RayBox {};8];
    var counts: i64[8] = [0;8];
    let scale = 8.0/extent;
    for item in items {
        let bin = min(7,((item.center[axis]-left)*scale) as! i64);
        counts[bin] += 1;
        ray_extend(boxes[bin],item.bounds);
    }
    var suffix: f32[8] = [0.0;8];
    var right_box = RayBox {};
    var n: i64 = 0;
    for i in 7 {
        let j = 7-i;
        n += counts[j];
        ray_extend(right_box,boxes[j]);
        if n > 0 { suffix[j] = ray_area(right_box)*(n as f32); }
    }
    var left_box = RayBox {};
    var best: f32 = 3.4028234e38;
    var fraction: f32 = 0.5;
    n = 0;
    for i in 7 {
        n += counts[i];
        ray_extend(left_box,boxes[i]);
        if n == 0 || n == items.len { continue; }
        let cost = ray_area(left_box)*(n as f32)+suffix[i+1];
        if cost < best {
            best = cost;
            fraction = ((i+1) as f32)*0.125;
        }
    }
    return left+fraction*extent;
}

recursive fn ray_node(nodes: f32[>..]&, base: i64, at: i64, items: RayItem[:], first: i64, depth: i64, top: bool) -> RayBox {
    var bounds = RayBox {};
    var centers = RayBox {};
    for item in items {
        ray_extend(bounds,item.bounds);
        for k in 3 {
            centers.lo[k] = min(centers.lo[k],item.center[k]);
            centers.hi[k] = max(centers.hi[k],item.center[k]);
        }
    }
    copy_lanes(nodes,at,bounds.lo);
    copy_lanes(nodes,at+4,bounds.hi);
    if items.len <= (if top { 2 } else { 4 }) || depth >= (if top { 20 } else { 24 }) {
        nodes[at+3] = binary::f32_of_bits(first as u32);
        nodes[at+7] = binary::f32_of_bits(items.len as u32);
        return bounds;
    }
    var axis: i64 = 0;
    for i in 1..3 {
        if centers.hi[i]-centers.lo[i] > centers.hi[axis]-centers.lo[axis] { axis = i; }
    }
    let extent = centers.hi[axis]-centers.lo[axis];
    var mid: i64 = 0;
    if extent > 0.000001 && extent < 3.4028234e38 {
        let pos = if top { centers.lo[axis]+0.5*extent } else { ray_split(items,axis,centers.lo[axis],extent) };
        for i in items.len {
            if items[i].center[axis] < pos {
                let tmp = items[i];
                items[i] = items[mid];
                items[mid] = tmp;
                mid += 1;
            }
        }
    }
    if mid == 0 || mid == items.len { mid = items.len/2; }
    let child = nodes.len;
    nodes[at+3] = binary::f32_of_bits(((child-base)/8) as u32);
    nodes.resize(child+16,0.0);
    let _ = ray_node(nodes,base,child,items[..mid],first,depth+1,top);
    let _ = ray_node(nodes,base,child+8,items[mid..],first+mid,depth+1,top);
    return bounds;
}

fn ray_mesh(store: const AssetStore&, mesh: const MeshRec&, hardware: bool,
            geometry: f32[>..]&, triangles: f32[>..]&) -> RayMesh {
    var items: RayItem[>..] = [];
    let n = if mesh.lod_counts[0] > 0 { mesh.lod_counts[0] } else { mesh.idx_count };
    for i in n/3 {
        let start = mesh.idx_start+3*i;
        var item = RayItem {index: start};
        var a = v3(0.0,0.0,0.0);
        var b = v3(0.0,0.0,0.0);
        for j in 3 {
            let at = mesh.pos_start+3*(store.indices[start+j] as i64);
            for k in 3 {
                let x = store.positions[at+k];
                item.bounds.lo[k] = min(item.bounds.lo[k],x);
                item.bounds.hi[k] = max(item.bounds.hi[k],x);
                item.center[k] += x;
            }
            if j > 0 {
                let from = mesh.pos_start+3*(store.indices[start] as i64);
                let d = v3(store.positions[at]-store.positions[from],store.positions[at+1]-store.positions[from+1],
                           store.positions[at+2]-store.positions[from+2]);
                if j == 1 { a = d; } else { b = d; }
            }
        }
        let normal = v3_cross(a,b);
        if v3_dot(normal,normal) <= 1e-24 { continue; }
        for k in 3 { item.center[k] /= 3.0; }
        items.push(item);
    }
    var result = RayMesh {attempted: true};
    if items.len == 0 { return result; }
    if hardware {
        for item in items { ray_extend(result.bounds,item.bounds); }
    } else {
        let base = geometry.len;
        geometry.resize(base+8,0.0);
        result.bounds = ray_node(geometry,base,base,items,0,0,false);
        result.nodes = base/8;
        result.count = (geometry.len-base)/8;
    }
    result.triangles = triangles.len/24;
    result.vertices = 3*items.len;
    for item in items {
        for j in 3 {
            let at = mesh.pos_start+3*(store.indices[item.index+j] as i64);
            // The hardware primitive index also addresses the shading buffer.
            if hardware { geometry.append(store.positions[at..at+3]); }
            triangles.append(store.positions[at..at+3]);
            triangles.push(0.0);
        }
        for j in 3 {
            let at = mesh.norm_start+3*(store.indices[item.index+j] as i64);
            triangles.append(store.normals[at..at+3]);
            triangles.push(0.0);
        }
    }
    return result;
}

fn ray_upload<Flush>(g: GpuFrame&, id: u32, values: const f32[:], offset: i64 = 0) {
    var start: i64 = 0;
    while start < values.len {
        let end = min(start+G_CHUNK/4,values.len);
        if g.bytes.len+4*(end-start) > G_CHUNK { Flush(g); }
        g_upload(g,id,(4*(offset+start)) as u32,bytes_of(values[start..end]));
        start = end;
    }
}

fn ray_truncate(g: GpuFrame&, pool: RayPool&, length: i64) {
    while pool.meshes.len > length {
        let mesh = pool.meshes.pop();
        if mesh.blas != 0 {
            g_words(g,[G_DROP,mesh.blas]);
            g.unused_ids.push(mesh.blas);
        }
    }
}

// Keep the prefix on the GPU even if the buffer outgrows its allocation.
// Queue writes target only the new suffix, so the encoder can copy the
// old range before the first traversal or acceleration structure build.
fn ray_buffer<Flush>(g: GpuFrame&, id: u32&, capacity: i64&, usage: u32, keep: i64, data: const f32[:]) {
    let size = (keep+data.len)*4;
    if size > capacity {
        capacity = max(size,min(2*capacity,134217728));
        let next = g_buffer(g,capacity,usage|G_BUF_COPY_SRC);
        if keep > 0 { g_words(g,[G_COPY_BUFFER,id,next,(keep*4) as u32]); }
        if id != 0 {
            g_words(g,[G_DROP,id]);
            g.unused_ids.push(id);
        }
        id = next;
    }
    ray_upload<Flush>(g,id,data,keep);
}

fn ray_geometry<Flush>(g: GpuFrame&, pool: RayPool&, assets: const AssetStore&, draws: const MeshDraw[:]) -> bool {
    if pool.instances == 0 {
        pool.instances = g_id(g);
        pool.tree = g_id(g);
    }
    if pool.solid_revision != assets.solid_revision {
        ray_truncate(g,pool,assets.solid_base);
        pool.solid_revision = assets.solid_revision;
        pool.tri_count = pool.static_triangles/24;
    }
    pool.meshes.resize(assets.meshes.len,RayMesh {});
    var changed = false;
    var update: i64[>..] = [];
    for draw in draws {
        if draw.translucent || !assets.materials[draw.material].raytrace { continue; }
        if !pool.meshes[draw.mesh].attempted {
            pool.meshes[draw.mesh].attempted = true;
            if draw.mesh < assets.solid_base { update.push(draw.mesh); }
            changed = true;
        }
    }
    if !changed { return pool.tri_count > 0; }

    // Catalog entries live until asset replacement. Newly visible meshes
    // append in catalog order. Regenerated brushes always occupy the tail.
    sort(update);
    for i in assets.solid_base..pool.meshes.len {
        if pool.meshes[i].attempted { update.push(i); }
    }
    let keep_geo = pool.static_geometry;
    let keep_tris = pool.static_triangles;
    var geometry: f32[>..] = [];
    var tris: f32[>..] = [];
    for i in update {
        let mesh .= assets.meshes[i];
        if keep_tris+tris.len+mesh.idx_count*8 > 33554432 {
            ray_truncate(g,pool,0);
            pool.static_geometry = 0;
            pool.static_triangles = 0;
            pool.tri_count = 0;
            return false;
        }
        var entry = ray_mesh(assets,mesh,g.ray_query,geometry,tris);
        entry.blas = pool.meshes[i].blas;
        if !g.ray_query { entry.nodes += keep_geo/8; }
        entry.triangles += keep_tris/24;
        pool.meshes[i] = entry;
        if i < assets.solid_base {
            pool.static_geometry = keep_geo+geometry.len;
            pool.static_triangles = keep_tris+tris.len;
        }
    }
    pool.tri_count = (keep_tris+tris.len)/24;
    if pool.tri_count == 0 { return false; }
    let usage = if g.ray_query { G_BUF_STORAGE|G_BUF_BLAS } else { G_BUF_STORAGE };
    ray_buffer<Flush>(g,pool.geometry,pool.geometry_bytes,usage,keep_geo,geometry);
    ray_buffer<Flush>(g,pool.triangles,pool.triangle_bytes,G_BUF_STORAGE,keep_tris,tris);
    if g.ray_query {
        for i in update {
            let mesh .= pool.meshes[i];
            if mesh.vertices == 0 { continue; }
            if mesh.blas == 0 { mesh.blas = g_id(g); }
            g_words(g,[G_BLAS,mesh.blas,pool.geometry,(mesh.triangles*3) as u32,mesh.vertices as u32]);
        }
        pool.count = 0;
    }
    return true;
}

fn ray_material_shader(assets: const AssetStore&, mat: const MaterialRec&) -> const u8[:] {
    if mat.shader_id < 0 { return ""; }
    let sp = assets.dependencies[mat.shader_id];
    let path = assets.dependency_names[sp.start..sp.start+sp.len];
    var start: i64 = 0;
    for c,i in path { if c == 47 { start = i+1; } }
    return path[start..];
}

fn ray_pbr(name: const u8[:]) -> bool {
    return name == "pbr.wgsl" || name == "lit.wgsl" || name == "standard.wgsl";
}

fn ray_surface(out: f32[:], assets: const AssetStore&, mat: const MaterialRec&, params: const f32[:]) {
    let pbr = mat.lit && ray_pbr(ray_material_shader(assets,mat));
    let rgb = [mat.r as! f32,mat.g as! f32,mat.b as! f32];
    for k in 3 {
        let channel = if mat.bounce[0] >= 0.0 { mat.bounce[k] } else { rgb[k] };
        out[k] = min(10.0,max(0.0,channel));
    }
    out[3] = if mat.lit { 0.0 } else { -1.0 };
    out[4] = if mat.lit { 0.85 } else { 0.99 };
    if pbr {
        out[3] = min(1.0,max(0.0,params[0]));
        let base = if params[1] > 0.0 { params[1] } else { mat.parameters[1] };
        out[4] = if base > 0.0 { min(1.0,max(0.04,base)) } else { 0.5 };
        out[6] = 1.0;
    }
    out[5] = if mat.lit && mat.surface[0] > 0.0 { min(0.35,max(0.04,mat.surface[1])) } else { 1.0 };
    out[4] = min(out[4],out[5]);
}

fn ray_shade(out: f32[:], assets: const AssetStore&, mat: const MaterialRec&, params: const f32[:]) -> bool {
    let name = ray_material_shader(assets,mat);
    let pbr = ray_pbr(name);
    let builtin = pbr || name == "scene.wgsl" || name == "flat.wgsl";
    let emissive = mat.surface[19] > 1.0 || (!mat.lit && builtin);
    if !mat.raytrace || ((!mat.shadow || !mat.lit) && !emissive) { return false; }
    let rgb = [mat.r as! f32,mat.g as! f32,mat.b as! f32];
    for k in 3 {
        let channel = if mat.bounce[0] >= 0.0 { mat.bounce[k] } else { rgb[k] };
        out[k] = min(10.0,max(0.0,channel));
        if emissive {
            let gain: f32 = if mat.lit { mat.surface[19]-1.0 } else { max(1.0,mat.surface[19]) };
            out[k+4] = out[k]*gain;
        }
    }
    var rough: f32 = 0.85;
    if pbr {
        out[7] = min(1.0,max(0.0,params[0]));
        let base = if params[1] > 0.0 { params[1] } else { mat.parameters[1] };
        rough = if base > 0.0 { min(1.0,max(0.04,base)) } else { 0.5 };
    }
    if mat.surface[0] > 0.0 { rough = min(rough,min(0.35,max(0.04,mat.surface[1]))); }
    out[3] = rough;
    return true;
}

struct RayGroup {
    visible: bool,
    first: i64,
    material: i64,
}

struct RayDraw {
    index: i64, bucket: i64, group: i64, offset: u32,
}

// Mirror the opaque pass. Non-instanced draws need camera visibility.
// A visible batch contributes every placement, including the ones the
// GPU may later cull. Retained batches are assigned before immediate
// ones, while members of each batch stay in packet order.
fn ray_order(draws: const MeshDraw[:], retained: i64, count: i64, materials: i64, order: RayDraw[>..]&) {
    var groups = dictionary<u64,RayGroup> {};
    for d in draws {
        if d.batch == 0 { continue; }
        let first = if d.source >= retained && d.source < retained+count { d.source } else { d.source+count };
        let key = instance_key(d.mesh,d.batch_material);
        groups.update(key,RayGroup {false,first,d.material}) { group =>
            if d.gpu_batch || !d.hidden { group.visible = true; }
            if first < group.first { group.first = first; group.material = d.material; }
        };
    }
    for d,i in draws {
        if d.translucent || d.visible != 0 { continue; }
        var batch: i64 = -1;
        var material = d.material;
        if d.batch != 0 {
            let group = groups.get(instance_key(d.mesh,d.batch_material));
            guard group else { continue; }
            if !group.visible { continue; }
            batch = group.first;
            material = group.material;
        } else if d.hidden { continue; }
        order.push(RayDraw {i,(d.marks as i64)*materials+material,batch,d.offset});
    }
    sort(order) { a,b =>
        if a.bucket != b.bucket { a.bucket < b.bucket }
        else if a.group != b.group { a.group < b.group }
        else { a.offset < b.offset }
    };
}

fn ray_prepare<Flush>(g: GpuFrame&, pool: RayPool&, objects: RayObject[>..]&, edits: RayBox[>..]&,
                      assets: const AssetStore&, draws: const MeshDraw[:],
                      uniforms: const f32[:], keys: const UniformKey[:], retained: i64, retained_count: i64,
                      tree_rows: f32[>..]&, instance_rows: f32[>..]&) -> bool {
    let revision = pool.solid_revision;
    if !ray_geometry<Flush>(g,pool,assets,draws) { pool.count = 0; return false; }
    var items: RayItem[>..] = [];
    var moved = false;
    var count: i64 = 0;
    var order: RayDraw[>..] = [];
    ray_order(draws,retained,retained_count,assets.materials.len,order);
    for pick in order {
        let draw .= draws[pick.index];
        let mesh .= pool.meshes[draw.mesh];
        if mesh.vertices == 0 { continue; }
        let at = (draw.offset as i64)/4;
        let serial = keys[at/DRAW_STRIDE].serial;
        let slot = count;
        let same_mesh = slot < objects.len && objects[slot].mesh == draw.mesh &&
                        (draw.mesh < assets.solid_base || revision == pool.solid_revision) &&
                        binary::bits_of_f32(objects[slot].row[36]) == (mesh.nodes as u32) &&
                        binary::bits_of_f32(objects[slot].row[37]) == (mesh.count as u32) &&
                        binary::bits_of_f32(objects[slot].row[38]) == (mesh.triangles as u32);
        // A draw row keeps its serial until its material, parameters or
        // transform change. Geometry can be rebuilt independently.
        if same_mesh && objects[slot].serial == serial {
            if !g.ray_query { items.push(RayItem {bounds: objects[slot].bounds, index: slot}); }
            count += 1;
            continue;
        }
        var row: f32[40] = [0.0;40];
        if !ray_shade(row[28..36],assets,assets.materials[draw.material],uniforms[at+40..at+44]) { continue; }
        count += 1;
        let model = uniforms[at..at+16];
        if slot < objects.len {
            let old .= objects[slot];
            if same_mesh && same_lanes(old.transform,model) {
                objects[slot].serial = serial;
                // A material edit changes the shader record and nearby
                // lighting, but not the inverse transform or bounds.
                if !same_lanes(old.row[28..36],row[28..36]) {
                    copy_lanes(objects[slot].row,28,row[28..36]);
                    edits.push(old.bounds);
                }
                if !g.ray_query { items.push(RayItem {index: slot, bounds: old.bounds}); }
                continue;
            }
            moved = true;
            edits.push(old.bounds);
        }
        g.stats.transformed += 1;
        let item = ray_instance(mesh,model,row,slot);
        var record = RayObject {serial:serial, mesh: draw.mesh, bounds: item.bounds, transform: [0.0;16], row: row};
        copy_lanes(record.transform,0,model);
        if slot < objects.len { objects[slot] = record; }
        else { objects.push(record); }
        edits.push(item.bounds);
        if !g.ray_query { items.push(item); }
    }
    while objects.len > count {
        let removed = objects.pop();
        edits.push(removed.bounds);
    }
    if count == 0 { pool.count = 0; return false; }
    if edits.len == 0 && pool.count == count { return true; }
    if g.ray_query {
        // The hardware shader indexes instances by custom_data. Keep
        // draw order and skip the CPU top-level tree and its upload.
        let rebuild = moved || pool.count != objects.len;
        pool.count = objects.len;
        pool.node_count = 0;
        pool.world = RayBox {};
        var rows: f32[>..] = [];
        for obj in objects {
            ray_extend(pool.world,obj.bounds);
            rows.append(obj.row[..]);
        }
        let size = rows.len*4;
        let grow = size > pool.instance_bytes;
        g_grow_buffer(g,pool.instances,pool.instance_bytes,size,G_BUF_STORAGE);
        g.stats.tlas_input = size;
        let written,_ = g_records<Flush>(g,pool.instances,instance_rows,rows,40,grow);
        g.stats.tlas_upload = written;
        if rebuild {
            g_words(g,[G_TLAS,pool.tree,pool.count as u32]);
            for obj in objects {
                let m = obj.transform;
                g_words(g,[pool.meshes[obj.mesh].blas]);
                g_floats(g,[m[0],m[4],m[8],m[12],m[1],m[5],m[9],m[13],m[2],m[6],m[10],m[14]]);
            }
        }
        return true;
    }
    return ray_tree<Flush>(g,pool,objects,items,tree_rows,instance_rows);
}

fn ray_instance(mesh: const RayMesh&, model: const f32[:], row: f32[:], slot: i64) -> RayItem {
    let transform = mat4_from_f32(model,0);
    let inv = mat4_inverse(transform);
    write_matrix(row,0,inv);
    for col in 3 { for i in 3 { row[16+col*4+i] = row[i*4+col]; } }
    row[36] = binary::f32_of_bits(mesh.nodes as u32);
    row[37] = binary::f32_of_bits(mesh.count as u32);
    row[38] = binary::f32_of_bits(mesh.triangles as u32);
    row[39] = binary::f32_of_bits(0xffffffff);
    var item = RayItem {index: slot};
    for i in 3 {
        // Match the corner transform's f32 operation order. A translation
        // rounded before the dot product can cross a probe boundary.
        var low: f32 = 0.0;
        var high = low;
        for k in 3 {
            let v = model[4*k+i];
            low += min(v*mesh.bounds.lo[k],v*mesh.bounds.hi[k]);
            high += max(v*mesh.bounds.lo[k],v*mesh.bounds.hi[k]);
        }
        item.bounds.lo[i] = low+model[12+i];
        item.bounds.hi[i] = high+model[12+i];
    }
    return item;
}

fn ray_tree<Flush>(g: GpuFrame&, pool: RayPool&, objects: const RayObject[:], items: RayItem[:],
                   tree_rows: f32[>..]&, instance_rows: f32[>..]&) -> bool {
    for &item in items {
        for k in 3 { item.center[k] = (item.bounds.lo[k]+item.bounds.hi[k])*0.5; }
    }
    var nodes: f32[>..] = [];
    nodes.resize(8,0.0);
    pool.world = ray_node(nodes,0,0,items,0,0,true);
    pool.count = items.len;
    pool.node_count = nodes.len/8;
    var ordered: f32[>..] = [];
    for item in items { ordered.append(objects[item.index].row[..]); }
    let more_instances = ordered.len*4 > pool.instance_bytes;
    let more_nodes = nodes.len*4 > pool.tree_bytes;
    g_grow_buffer(g,pool.instances,pool.instance_bytes,ordered.len*4,G_BUF_STORAGE);
    g_grow_buffer(g,pool.tree,pool.tree_bytes,nodes.len*4,G_BUF_STORAGE);
    g.stats.tlas_input = (nodes.len+ordered.len)*4;
    let placed,_ = g_records<Flush>(g,pool.instances,instance_rows,ordered,40,more_instances);
    let tree,_ = g_records<Flush>(g,pool.tree,tree_rows,nodes,8,more_nodes);
    g.stats.tlas_upload = placed+tree;
    return true;
}
