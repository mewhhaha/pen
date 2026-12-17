// Bake the meshlet section of PMSH. Seed in Morton order, then grow a
// connected patch with a preference for triangles sharing its vertices.
import std;
import math;
import binary;
import math_ext;

const PATCH_VERTICES: i64 = 64;
const PATCH_TRIANGLES: i64 = 124;

struct TriangleKey {
    center: f32[3] = [0.0;3],
    morton: u32 = 0,
}

fn spread_coordinate(n: u32) -> u32 {
    var x = n&1023;
    x = (x|(x<<16))&0x030000ff;
    x = (x|(x<<8))&0x0300f00f;
    x = (x|(x<<4))&0x030c30c3;
    return (x|(x<<2))&0x09249249;
}

fn triangle_keys(points: const f32[:], indices: const u32[:], keys: TriangleKey[:], order: u32[:]) {
    var low: f32[3] = [0.0;3];
    var high: f32[3] = [0.0;3];
    for &key,i in keys {
        let a = 3*(indices[3*i] as i64);
        let b = 3*(indices[3*i+1] as i64);
        let c = 3*(indices[3*i+2] as i64);
        for j in 3 {
            let v: f32 = (points[a+j]+points[b+j]+points[c+j])/3.0;
            key.center[j] = v;
            if i == 0 || v < low[j] { low[j] = v; }
            if i == 0 || v > high[j] { high[j] = v; }
        }
        order[i] = i as u32;
    }
    for j in 3 {
        let scale: f32 = if high[j] > low[j] { 1.0/(high[j]-low[j]) } else { 0.0 };
        for &key in keys {
            let v = clamp_f32((key.center[j]-low[j])*scale,0.0,1.0);
            let q: f32 = v*1023.0;
            key.morton |= spread_coordinate(((q as f64)+0.5) as! u32)<<(j as u32);
        }
    }
    sort(order) { a,b => keys[a].morton < keys[b].morton || (keys[a].morton == keys[b].morton && a < b) };
}

fn patch_edge(points: const f32[:], a: u32, b: u32) -> Vec3 {
    let i = (a as i64)*3;
    let j = (b as i64)*3;
    return v3(points[i]-points[j],points[i+1]-points[j+1],points[i+2]-points[j+2]);
}

fn patch_normal(n: Vec3) -> Vec3 {
    let length = v3_len(n);
    if length <= 1.0e-12 || !is_finite_f64(length) { return v3(0,0,0); }
    return v3(n.x/length,n.y/length,n.z/length);
}

fn patch_descriptor(points: const f32[:], vertices: const u32[:], indices: const u32[:], start: i64,
                    descriptors: u8[>..]&) {
    var center: f32[3] = [0.0;3];
    for j in 3 {
        var low = points[3*(vertices[0] as i64)+j];
        var high = low;
        for v in vertices {
            let p = points[3*(v as i64)+j];
            low = min(low,p);
            high = max(high,p);
        }
        center[j] = (0.5*((low as f64)+(high as f64))) as! f32;
    }
    var r2: f64 = 0.0;
    for v in vertices {
        var d: f64 = 0.0;
        for j in 3 {
            let diff = (points[3*(v as i64)+j] as f64)-(center[j] as f64);
            d += diff*diff;
        }
        r2 = max(d,r2);
    }
    let radius: f32 = ((sqrt(r2)*1.000001) as! f32)+1.1920928955078125e-7;
    descriptors.append(bytes_of(center[..]));
    binary::write_f32le(descriptors,radius);

    var normals: Vec3[PATCH_TRIANGLES] = [v3(0,0,0);PATCH_TRIANGLES];
    var sum = v3(0,0,0);
    var n: i64 = 0;
    for i in indices.len/3 {
        let x = patch_edge(points,indices[3*i+1],indices[3*i]);
        let y = patch_edge(points,indices[3*i+2],indices[3*i]);
        let normal = patch_normal(v3_cross(x,y));
        if v3_dot(normal,normal) == 0.0 { continue; }
        sum = v3_add(sum,normal);
        normals[n] = normal;
        n += 1;
    }
    let axis = patch_normal(sum);
    var cosine: f64 = 1.0;
    for normal in normals[..n] { cosine = min(cosine,v3_dot(normal,axis)); }
    var cone: f32[4] = [0.0,1.0,0.0,1.0];
    if n > 0 && cosine > 0.1 {
        cone = [axis.x as! f32,axis.y as! f32,axis.z as! f32,sqrt(max(0.0,1.0-cosine*cosine)) as! f32];
    }
    let counts: u32[8] = [start as u32,indices.len as u32,0,(indices.len/3) as u32,vertices.len as u32,0,0,0];
    descriptors.append(bytes_of(cone[..]));
    descriptors.append(bytes_of(counts[..]));
}

fn patch_score(center: const f32[:], mean: Vec3) -> f64 {
    let v = v3_sub(v3(center[0],center[1],center[2]),mean);
    return v3_dot(v,v);
}

fn build_meshlets(points: const f32[:], indices: const u32[:], descriptors: u8[>..]&, output: u32[>..]&) {
    let count = indices.len/3;
    let n = points.len/3;
    if count == 0 { return; }
    var order: u32[>..] = [];
    var keys: TriangleKey[>..] = [];
    order.resize(count,0);
    keys.resize(count,TriangleKey {});
    triangle_keys(points,indices,keys,order);

    // Pack the adjacency lists into a single array in source order.
    var offsets: u32[>..] = [];
    var neighbors: u32[>..] = [];
    offsets.resize(n+1,0);
    neighbors.resize(indices.len,0);
    for v in indices { offsets[v] += 1; }
    for i in n { offsets[i+1] += offsets[i]; }
    for k in indices.len {
        let i = indices.len-1-k;
        let v = indices[i];
        offsets[v] -= 1;
        neighbors[offsets[v]] = (i/3) as u32;
    }

    var visited: u8[>..] = []; // 0 unused, 1 in frontier, 2 emitted
    var stamps: u32[>..] = [];
    var frontier: u32[>..] = [];
    var vertices: u32[>..] = [];
    visited.resize(count,0);
    stamps.resize(n,0);
    var seed: i64 = 0;
    var stamp: u32 = 0;
    while seed < count {
        if visited[order[seed]] == 2 { seed += 1; continue; }
        let start = output.len;
        stamp += 1;
        var sum = v3(0,0,0);
        var chosen = order[seed] as i64;
        for i in PATCH_TRIANGLES {
            visited[chosen] = 2;
            let c = keys[chosen].center;
            sum = v3_add(sum,v3(c[0],c[1],c[2]));
            for j in 3 {
                let v = indices[3*chosen+j];
                output.push(v);
                if stamps[v] == stamp { continue; }
                stamps[v] = stamp;
                vertices.push(v);
                for t in neighbors[offsets[v]..offsets[v+1]] {
                    if visited[t] == 0 { frontier.push(t); visited[t] = 1; }
                }
            }
            if i+1 == PATCH_TRIANGLES { break; }
            let mean = v3_scale(sum,1.0/((i+1) as f64));
            var best: f64 = 0.0;
            chosen = -1;
            var live: i64 = 0;
            for k in frontier.len {
                let t = frontier[k];
                if visited[t] == 2 { continue; }
                frontier[live] = t;
                live += 1;
                let at = 3*(t as i64);
                let a = indices[at];
                let b = indices[at+1];
                let d = indices[at+2];
                var added: i64 = if stamps[a] == stamp { 0 } else { 1 };
                if b != a && stamps[b] != stamp { added += 1; }
                if d != a && d != b && stamps[d] != stamp { added += 1; }
                if vertices.len+added > PATCH_VERTICES { continue; }
                let score = (added as f64)*100.0+patch_score(keys[t].center,mean);
                if chosen < 0 || score < best { chosen = t as i64; best = score; }
            }
            frontier.resize(live,0);
            if chosen < 0 && vertices.len+3 <= PATCH_VERTICES {
                // Disconnected triangles can still be spatial neighbors.
                while seed < count && visited[order[seed]] == 2 { seed += 1; }
                var scanned: i64 = 0;
                for k in seed..count {
                    let t = order[k];
                    if visited[t] == 2 { continue; }
                    let score = patch_score(keys[t].center,mean);
                    if chosen < 0 || score < best { chosen = t as i64; best = score; }
                    scanned += 1;
                    if scanned == 64 { break; }
                }
            }
            if chosen < 0 { break; }
        }
        for t in frontier { if visited[t] == 1 { visited[t] = 0; } }
        frontier.clear();
        patch_descriptor(points,vertices,output[start..],start,descriptors);
        vertices.clear();
    }
}
