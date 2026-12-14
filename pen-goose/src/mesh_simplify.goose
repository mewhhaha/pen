// Discrete LOD selection during packing, adapted from the meshopt-rs
// 0.1.2 simplifier used by Pen. See ../LICENSE-meshopt-rs.
// Keep the original vertex stream, including attribute seams. All
// geometric costs are evaluated in normalized, single-precision space.
import std;
import math;
import binary;
import asset_data;
import math_ext;

const LOD_INTERIOR: u32 = 0;
const LOD_BORDER: u32 = 1;
const LOD_SEAM: u32 = 2;
const LOD_FIXED: u32 = 3;
const LOD_NONE: u32 = 0xffffffff;

struct LodVertex {
    position: f32[3] = [0.0;3],
    root: u32 = 0, twin: u32 = 0, kind: u32 = 0,
    incoming: u32 = LOD_NONE, outgoing: u32 = LOD_NONE,
}

struct LodCost { q: f32[11] = [0.0;11] }
struct LodEdge { from: u32, to: u32, error: f32 }

fn lod_positions(points: const f32[:], extent: f32, verts: LodVertex[:]) {
    var size: i64 = 1;
    while size < 2*verts.len { size *= 2; }
    var table: u32[>..] = [];
    table.resize(size,LOD_NONE);
    var low = [points[0],points[1],points[2]];
    for &v,i in verts {
        let p = points[3*i..3*i+3];
        for j in 3 { low[j] = min(low[j],p[j]); }
        let hash = (binary::bits_of_f32(p[0])*73856093)^(binary::bits_of_f32(p[1])*19349663)^
                   (binary::bits_of_f32(p[2])*83492791);
        var key = ((hash^(hash>>16)) as i64)&(size-1);
        while table[key] != LOD_NONE {
            let at = 3*(table[key] as i64);
            if bytes_of(points[at..at+3]) == bytes_of(p) { break; }
            key = (key+1)&(size-1);
        }
        if table[key] == LOD_NONE { table[key] = i as u32; }
        v.root = table[key];
        v.twin = i as u32;
    }
    let scale: f32 = 1.0/extent;
    for i in verts.len {
        let root = verts[i].root;
        if root != i as u32 {
            verts[i].twin = verts[root].twin;
            verts[root].twin = i as u32;
        }
        for j in 3 { verts[i].position[j] = (points[i*3+j]-low[j])*scale; }
    }
}

fn lod_classify(indices: const u32[:], verts: LodVertex[:]) {
    var offsets: u32[>..] = [];
    var targets: u32[>..] = [];
    offsets.resize(verts.len+1,0);
    targets.resize(indices.len,0);
    for v in indices { offsets[v] += 1; }
    for i in verts.len { offsets[i+1] += offsets[i]; }
    for j in indices.len {
        let i = indices.len-1-j;
        let v = indices[i];
        offsets[v] -= 1;
        targets[offsets[v]] = indices[if i%3 == 2 { i-2 } else { i+1 }];
    }
    for i in verts.len {
        for target in targets[offsets[i]..offsets[i+1]] {
            var paired = false;
            for v in targets[offsets[target]..offsets[target+1]] {
                if v == i as u32 { paired = true; break; }
            }
            if paired { continue; }
            verts[target].incoming = if verts[target].incoming == LOD_NONE { i as u32 } else { target };
            verts[i].outgoing = if verts[i].outgoing == LOD_NONE { target } else { i as u32 };
        }
    }
    for i in verts.len {
        let v = verts[i];
        var kind = LOD_FIXED;
        if v.root != i as u32 { kind = verts[v.root].kind; }
        else if v.twin == v.root {
            if v.incoming == LOD_NONE && v.outgoing == LOD_NONE { kind = LOD_INTERIOR; }
            else if v.incoming != v.root && v.outgoing != v.root { kind = LOD_BORDER; }
        } else {
            let other = verts[v.twin];
            if other.twin == v.root && v.incoming != LOD_NONE && v.outgoing != LOD_NONE &&
               other.incoming != LOD_NONE && other.outgoing != LOD_NONE &&
               v.incoming != v.root && v.outgoing != v.root && other.incoming != v.twin && other.outgoing != v.twin &&
               verts[v.incoming].root == verts[other.outgoing].root && verts[v.outgoing].root == verts[other.incoming].root {
                kind = LOD_SEAM;
            }
        }
        verts[i].kind = kind;
    }
}

fn lod_unit(v: f32[:]) -> f32 {
    let n = sqrt(v[0]*v[0]+v[1]*v[1]+v[2]*v[2]);
    if n > 0.0 { for i in 3 { v[i] /= n; } }
    return n;
}

fn lod_plane(a: const f32[:], b: const f32[:], c: const f32[:], edge: f32) -> LodCost {
    var x = [b[0]-a[0],b[1]-a[1],b[2]-a[2]];
    let y = [c[0]-a[0],c[1]-a[1],c[2]-a[2]];
    var normal: f32[3] = [0.0;3];
    var weight: f32 = 0.0;
    if edge > 0.0 {
        weight = lod_unit(x)*edge;
        let projection = y[0]*x[0]+y[1]*x[1]+y[2]*x[2];
        for j in 3 { normal[j] = y[j]-x[j]*projection; }
        lod_unit(normal);
    } else {
        normal = [x[1]*y[2]-x[2]*y[1],x[2]*y[0]-x[0]*y[2],x[0]*y[1]-x[1]*y[0]];
        weight = sqrt(lod_unit(normal));
    }
    let d = -(normal[0]*a[0]+normal[1]*a[1]+normal[2]*a[2]);
    let u = normal[0]*weight;
    let v = normal[1]*weight;
    let w = normal[2]*weight;
    let k = d*weight;
    return LodCost { q: [normal[0]*u,normal[1]*v,normal[2]*w,normal[0]*v,normal[0]*w,normal[1]*w,
                         normal[0]*k,normal[1]*k,normal[2]*k,d*k,weight] };
}

fn lod_add(cost: LodCost&, value: LodCost) {
    for i in 11 { cost.q[i] += value.q[i]; }
}

fn lod_error(cost: const LodCost&, v: const f32[:]) -> f32 {
    let q = cost.q;
    if q[10] == 0.0 { return 0.0; }
    let x: f32 = (q[6]+q[3]*v[1])*2.0+q[0]*v[0];
    let y: f32 = (q[7]+q[5]*v[2])*2.0+q[1]*v[1];
    let z: f32 = (q[8]+q[4]*v[0])*2.0+q[2]*v[2];
    let r = q[9]+x*v[0]+y*v[1]+z*v[2];
    let scale: f32 = 1.0/q[10];
    return abs(r)*scale;
}

fn lod_boundary(kind: u32) -> bool { return kind == LOD_BORDER || kind == LOD_SEAM; }

fn lod_skip(a: LodVertex, b: LodVertex) -> bool {
    return b.root > a.root && (a.kind == LOD_INTERIOR || b.kind == LOD_INTERIOR ||
                                a.kind == LOD_SEAM || b.kind == LOD_SEAM);
}

fn lod_metrics(indices: const u32[:], verts: const LodVertex[:], costs: LodCost[:]) {
    for i in indices.len/3 {
        let t = indices[i*3..i*3+3];
        let q = lod_plane(verts[t[0]].position,verts[t[1]].position,verts[t[2]].position,0.0);
        for id in t { lod_add(costs[verts[id].root],q); }
    }
    for i in indices.len/3 {
        let t = indices[i*3..i*3+3];
        for j in 3 {
            let from = t[j];
            let to = t[(j+1)%3];
            let a = verts[from];
            let b = verts[to];
            let left = lod_boundary(a.kind);
            let right = lod_boundary(b.kind);
            if (!left && !right) || (left && a.outgoing != to) || (right && b.incoming != from) || lod_skip(a,b) { continue; }
            let weight: f32 = if a.kind == LOD_BORDER || b.kind == LOD_BORDER { 10.0 } else { 1.0 };
            let q = lod_plane(a.position,b.position,verts[t[(j+2)%3]].position,weight);
            lod_add(costs[a.root],q);
            lod_add(costs[b.root],q);
        }
    }
}

fn lod_candidates(indices: const u32[:], verts: const LodVertex[:], costs: const LodCost[:],
                  edges: LodEdge[>..]&, order: u32[:]) -> i64 {
    var length: i64 = 0;
    var offsets: u32[2048] = [0;2048];
    for i in indices.len/3 {
        let t = indices[i*3..i*3+3];
        for j in 3 {
            let from = t[j];
            let to = t[(j+1)%3];
            let a = verts[from];
            let b = verts[to];
            if a.root == b.root || lod_skip(a,b) { continue; }
            let boundary = a.kind == b.kind && lod_boundary(a.kind);
            if boundary && a.outgoing != to { continue; }
            let forward = a.kind == LOD_INTERIOR || boundary;
            let reverse = b.kind == LOD_INTERIOR || boundary;
            if !forward && !reverse { continue; }
            var choice = LodEdge { from: from, to: to, error: lod_error(costs[a.root],b.position) };
            if reverse {
                let other = lod_error(costs[b.root],a.position);
                if !forward || other < choice.error { choice = LodEdge { from: to, to: from, error: other }; }
            }
            offsets[(binary::bits_of_f32(choice.error)>>20)&2047] += 1;
            if length == edges.len { edges.push(choice); } else { edges[length] = choice; }
            length += 1;
        }
    }
    // Stable ordering by exponent and three mantissa bits.
    var cursor: u32 = 0;
    for &offset in offsets {
        let count = offset;
        offset = cursor;
        cursor += count;
    }
    for edge,i in edges[..length] {
        let bin = (binary::bits_of_f32(edge.error)>>20)&2047;
        order[offsets[bin]] = i as u32;
        offsets[bin] += 1;
    }
    return length;
}

fn lod_reduce(indices: u32[>..]&, verts: LodVertex[:], costs: LodCost[:], tolerance: f32) {
    var edges: LodEdge[>..] = [];
    var order: u32[>..] = [];
    order.resize(indices.len,0);
    var remap: u32[>..] = [];
    var taken: bool[>..] = [];
    remap.resize(verts.len,0);
    taken.resize(verts.len,false);
    let limit = tolerance*tolerance;
    while indices.len > 0 {
        let length = lod_candidates(indices,verts,costs,edges,order);
        if length == 0 { break; }
        let count = indices.len/3;
        let goal: f32 = if count/2 < length { edges[order[count/2]].error*1.5 } else { 3.40282346e38 };
        for i in verts.len { remap[i] = i as u32; taken[i] = false; }
        var removed: i64 = 0;
        // meshopt-rs 0.1.2 refreshes only the ranked prefix but scans
        // the whole order array. The retained tail changes later passes
        // on meshes with seams, including Gdev's rock meshes.
        for index in order {
            let edge = edges[index];
            if edge.error > limit || (edge.error > goal && removed > count/10) || removed >= count { break; }
            let a = verts[edge.from];
            let b = verts[edge.to];
            if taken[a.root] || taken[b.root] { continue; }
            let q = costs[a.root];
            lod_add(costs[b.root],q);
            remap[edge.from] = edge.to;
            if a.kind == LOD_SEAM { remap[a.twin] = b.twin; }
            taken[a.root] = true;
            taken[b.root] = true;
            removed += if a.kind == LOD_BORDER { 1 } else { 2 };
        }
        if removed == 0 { break; }
        for i in verts.len {
            let next = verts[i].outgoing;
            if next != LOD_NONE {
                let id = remap[next];
                verts[i].outgoing = if id == i as u32 { verts[next].outgoing } else { id };
            }
        }
        var write: i64 = 0;
        for i in count {
            let a = remap[indices[3*i]];
            let b = remap[indices[3*i+1]];
            let c = remap[indices[3*i+2]];
            if a != b && b != c && c != a {
                indices[write] = a;
                indices[write+1] = b;
                indices[write+2] = c;
                write += 3;
            }
        }
        if write == indices.len { break; }
        indices.resize(write,0);
    }
}

fn generate_lods(points: const f32[:], extent: f32, indices: u32[>..]&, rec: MeshRec&) {
    var base: LodVertex[>..] = [];
    var metrics: LodCost[>..] = [];
    base.resize(rec.vert_count,LodVertex {});
    metrics.resize(base.len,LodCost {});
    lod_positions(points,extent,base);
    lod_classify(indices,base);
    lod_metrics(indices,base,metrics);
    var verts: LodVertex[>..] = [];
    var costs: LodCost[>..] = [];
    var reduced: u32[>..] = [];
    var last = rec.idx_count;
    let errors: f32[3] = [0.0025,0.01,0.04];
    for tolerance in errors {
        verts.clear();
        verts.append(base);
        costs.clear();
        costs.append(metrics);
        reduced.clear();
        reduced.append(indices[..rec.idx_count]);
        lod_reduce(reduced,verts,costs,tolerance);
        if reduced.len < 3 || reduced.len*4 > last*3 { continue; }
        rec.lod_counts[rec.levels] = reduced.len;
        rec.lod_errors[rec.levels] = tolerance*extent;
        rec.levels += 1;
        indices.append(reduced);
        last = reduced.len;
    }
}
