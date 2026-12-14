// Endpoint quadric simplification within one replacement group of at
// most four meshlets. Keep all triangle indices in the original winding.
import std;
import math;
import math_ext;

struct Metric {
    point: Vec3 = Vec3 { x: 0.0, y: 0.0, z: 0.0 },
    q: f64[10] = [0.0;10],
    locked: bool = false,
    revision: u32 = 0,
}

struct Collapse {
    error: f64, keep: u32, remove: u32, a: u32, b: u32,
}

fn mesh_point(p: const f32[:], id: u32) -> Vec3 {
    let i = (id as i64)*3;
    return v3(p[i],p[i+1],p[i+2]);
}

fn face_normal(p: const f32[:], a: u32, b: u32, c: u32) -> Vec3 {
    let origin = mesh_point(p,a);
    return v3_cross(v3_sub(mesh_point(p,b),origin),v3_sub(mesh_point(p,c),origin));
}

fn metric_plane(m: Metric&, plane: const f64[:]) {
    var k: i64 = 0;
    for i in 4 {
        for j in i..4 { m.q[k] += plane[i]*plane[j]; k += 1; }
    }
}

fn metric_error(a: const Metric&, b: const Metric&) -> f64 {
    let x = a.point.x;
    let y = a.point.y;
    let z = a.point.z;
    var q: f64[10] = [0.0;10];
    for i in 10 { q[i] = a.q[i]+b.q[i]; }
    return max(0.0,q[0]*x*x+q[4]*y*y+q[7]*z*z+q[9]+
               2.0*(q[1]*x*y+q[2]*x*z+q[5]*y*z+q[3]*x+q[6]*y+q[8]*z));
}

fn cheaper(a: Collapse, b: Collapse) -> bool {
    if a.error != b.error { return a.error < b.error; }
    if a.keep != b.keep { return a.keep < b.keep; }
    return a.remove < b.remove;
}

fn collapse_push(heap: Collapse[>..]&, item: Collapse) {
    var i = heap.len;
    heap.push(item);
    while i > 0 {
        let parent = (i-1)/2;
        if !cheaper(item,heap[parent]) { break; }
        heap[i] = heap[parent];
        i = parent;
    }
    heap[i] = item;
}

fn collapse_pop(heap: Collapse[>..]&) -> Collapse {
    let item = heap[0];
    let last = heap.pop();
    if heap.len == 0 { return item; }
    var i: i64 = 0;
    while i*2+1 < heap.len {
        var child = i*2+1;
        if child+1 < heap.len && cheaper(heap[child+1],heap[child]) { child += 1; }
        if !cheaper(heap[child],last) { break; }
        heap[i] = heap[child];
        i = child;
    }
    heap[i] = last;
    return item;
}

fn queue_edge(heap: Collapse[>..]&, m: const Metric[:], a: u32, b: u32) {
    if !m[b].locked {
        collapse_push(heap,Collapse { error: metric_error(m[a],m[b]), keep: a, remove: b,
                      a: m[a].revision, b: m[b].revision });
    }
    if !m[a].locked {
        collapse_push(heap,Collapse { error: metric_error(m[b],m[a]), keep: b, remove: a,
                      a: m[b].revision, b: m[a].revision });
    }
}

// Rotating a face to put the changed vertex first preserves its normal.
fn collapse_safe(points: const f32[:], triangles: const u32[:], metrics: const Metric[:],
                 adjacency: const u32[:], incident: const u64[:], a: u32, b: u32) -> bool {
    let n = metrics.len;
    let aa = n*(a as i64);
    let bb = n*(b as i64);
    var shared: i64 = 0;
    for i in n {
        if adjacency[bb+i] == 0 || i == a as i64 { continue; }
        if adjacency[aa+i] > 0 { shared += 1; }
        else if metrics[a].locked && metrics[i].locked { return false; }
    }
    // The endpoints must have precisely the two opposite vertices in
    // common. Check duplicate faces and folds produced by the collapse.
    if shared != 2 { return false; }
    var faces: u32[496] = [0;496];
    var count: i64 = 0;
    var opposite: i64 = -1;
    let stride = incident.len/n;
    for word in stride {
        var mask = incident[(a as i64)*stride+word] | incident[(b as i64)*stride+word];
        while mask != 0 {
            let i = word*64+(ctz(mask) as i64);
            mask &= mask-1;
            let t = triangles[i*3..i*3+3];
            for j in 3 {
                let v = t[j];
                if v != a && v != b { continue; }
                let x = t[(j+1)%3];
                let y = t[(j+2)%3];
                if x == a || x == b || y == a || y == b {
                    let other = if x == a || x == b { y } else { x };
                    if opposite == other as i64 { return false; }
                    opposite = other as i64;
                } else {
                    if v == b && v3_dot(face_normal(points,b,x,y),face_normal(points,a,x,y)) <= 0.0 { return false; }
                    let key = (min(x,y)<<8)|max(x,y);
                    for old in faces[..count] {
                        if (old&65535) == key && (v == b || old > 65535) { return false; }
                    }
                    faces[count] = key|(if v == b { 65536 } else { 0 });
                    count += 1;
                }
                break;
            }
        }
    }
    return true;
}

// Keep face numbers stable until the end of a group. With at most
// 496 faces a vertex needs at most eight words of incidence bits.
fn count_face(adj: u32[:], n: i64, incident: u64[:], index: i64, t: const u32[:], add: bool) {
    let stride = incident.len/n;
    let bit = (1 as u64) << ((index%64) as u64);
    for k in 3 {
        let i = t[k] as i64;
        let j = t[(k+1)%3] as i64;
        if add {
            adj[i*n+j] += 1; adj[j*n+i] += 1;
            incident[i*stride+index/64] |= bit;
        } else {
            adj[i*n+j] -= 1; adj[j*n+i] -= 1;
            incident[i*stride+index/64] &= ~bit;
        }
    }
}

fn collapse_faces(adj: u32[:], n: i64, incident: u64[:], triangles: u32[:], a: u32, b: u32) -> i64 {
    let stride = incident.len/n;
    var removed: i64 = 0;
    for word in stride {
        var mask = incident[(b as i64)*stride+word];
        while mask != 0 {
            let i = word*64+(ctz(mask) as i64);
            mask &= mask-1;
            let face = triangles[i*3..i*3+3];
            count_face(adj,n,incident,i,face,false);
            if face[0] == a || face[1] == a || face[2] == a {
                triangles[i*3] = 0xffffffff;
                removed += 1;
            } else {
                for j in 3 { if triangles[i*3+j] == b { triangles[i*3+j] = a; } }
                count_face(adj,n,incident,i,triangles[i*3..i*3+3],true);
            }
        }
    }
    return removed;
}

fn simplify_group(points: const f32[:], locked: const bool[:], origin: Vec3, triangles: u32[>..]&) -> f64 {
    let n = points.len/3;
    if n > 256 || triangles.len > 496*3 { return -1.0; }
    var metrics: Metric[>..] = [];
    metrics.resize(n,Metric {});
    var adj: u32[>..] = [];
    adj.resize(n*n,0);
    for &m,i in metrics {
        m.point = v3_sub(mesh_point(points,i as u32),origin);
        m.locked = locked[i];
    }
    let initial = triangles.len/3;
    var remaining = initial;
    var incident: u64[>..] = [];
    incident.resize(n*((initial+63)/64),0);
    for i in initial {
        let t = triangles[i*3..i*3+3];
        let normal = face_normal(points,t[0],t[1],t[2]);
        let length = v3_len(normal);
        if length == 0.0 { return -1.0; }
        let axis = v3(normal.x/length,normal.y/length,normal.z/length);
        let plane = [axis.x,axis.y,axis.z,-v3_dot(axis,metrics[t[0]].point)];
        for v in t { metric_plane(metrics[v],plane); }
        count_face(adj,n,incident,i,t,true);
    }
    var heap: Collapse[>..] = [];
    var deferred: Collapse[>..] = [];
    for i in n {
        for j in i+1..n {
            if adj[i*n+j] != 0 && adj[i*n+j] != 2 {
                metrics[i].locked = true;
                metrics[j].locked = true;
            }
        }
    }
    for i in n {
        for j in i+1..n {
            if adj[i*n+j] == 2 { queue_edge(heap,metrics,i as u32,j as u32); }
        }
    }
    var error: f64 = -1.0;
    let target = (initial+1)/2;
    while remaining > target && heap.len > 0 {
        let choice = collapse_pop(heap);
        let a = choice.keep;
        let b = choice.remove;
        if choice.a != metrics[a].revision || choice.b != metrics[b].revision { continue; }
        if adj[(a as i64)*n+(b as i64)] != 2 { continue; }
        if !collapse_safe(points,triangles,metrics,adj,incident,a,b) {
            deferred.push(choice);
            continue;
        }
        for i in 10 { metrics[a].q[i] += metrics[b].q[i]; }
        metrics[a].revision += 1;
        metrics[b].revision += 1;
        error = max(error,sqrt(choice.error));
        // Only faces touching b change. Other rejected edges cannot
        // become legal until a later collapse changes one of their
        // endpoints' neighborhoods. Edges on a get fresh costs below.
        var kept: i64 = 0;
        let row = (b as i64)*n;
        for item in deferred {
            let u = item.keep;
            let v = item.remove;
            if u == a || u == b || v == a || v == b { continue; }
            if adj[row+u] != 0 || adj[row+v] != 0 { collapse_push(heap,item); }
            else { deferred[kept] = item; kept += 1; }
        }
        deferred.resize(kept,choice);
        remaining -= collapse_faces(adj,n,incident,triangles,a,b);
        for i in n {
            if adj[(a as i64)*n+i] == 2 { queue_edge(heap,metrics,a,i as u32); }
        }
    }
    // Meshlet tie breaking depends on the original triangle order.
    var write: i64 = 0;
    for i in initial {
        if triangles[3*i] == 0xffffffff { continue; }
        if write != 3*i { for j in 3 { triangles[write+j] = triangles[3*i+j]; } }
        write += 3;
    }
    triangles.resize(write,0);
    return error;
}
