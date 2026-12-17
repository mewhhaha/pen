// Tangent space for normal and anisotropy maps. Corner groups depend
// on shared edges and UV orientation, not just the vertex index.
import std;
import math;
import math_ext;
import protocol;

fn gl_vertex(data: const f32[:], at: i64) -> Vec3 { return v3(data[at],data[at+1],data[at+2]); }

fn gl_vector(data: f32[:], at: i64, v: Vec3) -> bool {
    data[at] = v.x as! f32;
    data[at+1] = v.y as! f32;
    data[at+2] = v.z as! f32;
    return is_finite_f32(data[at]) && is_finite_f32(data[at+1]) && is_finite_f32(data[at+2]);
}


fn gl_duplicate(data: f32[>..]&, width: i64, copies: const i64[:]) {
    if data.len == 0 { return; }
    for v in copies {
        for j in width {
            let item = data[v*width+j];
            data.push(item);
        }
    }
}

struct GlFace {
    s: Vec3, t: Vec3, preserving: bool, flat: bool, used: bool = false,
}
struct GlEdge { a: i64, b: i64, corner: i64 }
struct GlBasis { s: Vec3, t: Vec3, weight: f64 }

fn gl_unit(v: Vec3) -> Vec3 {
    if max_f64(abs(v.x),max_f64(abs(v.y),abs(v.z))) < 1.17549435e-38 { return v3(0.0,0.0,0.0); }
    return v3_scale(v,1.0/v3_len(v));
}

fn gl_project(v: Vec3, n: Vec3) -> Vec3 { return gl_unit(v3_sub(v,v3_scale(n,v3_dot(n,v)))); }

fn gl_perpendicular(n: Vec3) -> Vec3 {
    if abs(n.x) <= abs(n.y) && abs(n.x) <= abs(n.z) { return gl_project(v3(1.0,0.0,0.0),n); }
    if abs(n.y) <= abs(n.z) { return gl_project(v3(0.0,1.0,0.0),n); }
    return gl_project(v3(0.0,0.0,1.0),n);
}

fn gl_vertex_order(p: const f32[:], n: const f32[:], uv: const f32[:], i: i64, j: i64) -> i64 {
    for k in 3 {
        if p[3*i+k] != p[3*j+k] { return if p[3*i+k] < p[3*j+k] { -1 } else { 1 }; }
        if n[3*i+k] != n[3*j+k] { return if n[3*i+k] < n[3*j+k] { -1 } else { 1 }; }
    }
    for k in 2 {
        if uv[2*i+k] != uv[2*j+k] { return if uv[2*i+k] < uv[2*j+k] { -1 } else { 1 }; }
    }
    return 0;
}

fn gl_face(p: const f32[:], uv: const f32[:], a: i64, b: i64, c: i64) -> GlFace {
    let v = gl_vertex(p,3*a);
    let ab = v3_sub(gl_vertex(p,3*b),v);
    let ac = v3_sub(gl_vertex(p,3*c),v);
    let x = (uv[2*b] as f64)-uv[2*a];
    let y = (uv[2*a+1] as f64)-uv[2*b+1];
    let u = (uv[2*c] as f64)-uv[2*a];
    let w = (uv[2*a+1] as f64)-uv[2*c+1];
    let area = x*w-y*u;
    let sign = if area > 0.0 { 1.0 } else { -1.0 };
    var s = v3(0.0,0.0,0.0);
    var t = s;
    var flat = true;
    if abs(area) > 1.17549435e-38 {
        let os = v3_sub(v3_scale(ab,w),v3_scale(ac,y));
        let ot = v3_sub(v3_scale(ac,x),v3_scale(ab,u));
        let ls = v3_len(os);
        let lt = v3_len(ot);
        if ls > 1.17549435e-38 { s = v3_scale(os,sign/ls); }
        if lt > 1.17549435e-38 { t = v3_scale(ot,sign/lt); }
        flat = min_f64(ls,lt)/abs(area) <= 1.17549435e-38;
    }
    return GlFace {s,t,area > 0.0,flat};
}

fn gl_corner(k: i64, offset: i64) -> i64 { return k-k%3+(k+offset)%3; }

// Each corner contributes its projected tangent weighted by its angle.
// Accumulate in face order, excluding corners with opposing directions.
fn gl_group_basis(group: i64[>..]&, faces: const GlFace[:], vertex: const i64[:],
                  p: const f32[:], n: Vec3, basis: GlBasis[>..]&, spaces: Vec3[:]) {
    sort(group) { a,b => a < b };
    basis.clear();
    let center = gl_vertex(p,3*vertex[group[0]]);
    for k in group {
        let f = faces[k/3];
        let before = gl_vertex(p,3*vertex[gl_corner(k,2)]);
        let after = gl_vertex(p,3*vertex[gl_corner(k,1)]);
        let a = gl_project(v3_sub(before,center),n);
        let b = gl_project(v3_sub(after,center),n);
        let cos = clamp_f64(v3_dot(a,b),-1.0,1.0);
        let angle = atan2_pure(sqrt((1.0-cos)*(1.0+cos)),cos);
        basis.push(GlBasis {gl_project(f.s,n),gl_project(f.t,n),angle});
    }
    for k,i in group {
        let f = faces[k/3];
        var sum = v3(0.0,0.0,0.0);
        for other,j in group {
            if faces[other/3].flat { continue; }
            if !f.flat && i != j && (v3_dot(basis[i].s,basis[j].s) <= -1.0 ||
                v3_dot(basis[i].t,basis[j].t) <= -1.0) { continue; }
            sum = v3_add(sum,v3_scale(basis[j].s,basis[j].weight));
        }
        spaces[k] = gl_unit(sum);
    }
}

fn gl_tangents(p: const f32[:], normals: const f32[:], uv: const f32[:], indices: i64[>..]&,
               tangents: f32[>..]&, copies: i64[>..]&) {
    // Weld identical position, normal and UV tuples for adjacency only.
    let count = p.len/3;
    var order: i64[>..] = [];
    var weld: i64[>..] = [];
    weld.resize(count,0);
    for i in count { order.push(i); }
    sort(order) { i,j => gl_vertex_order(p,normals,uv,i,j) < 0 };
    var rep: i64 = 0;
    for id,i in order {
        if i == 0 || gl_vertex_order(p,normals,uv,rep,id) != 0 { rep = id; }
        weld[id] = rep;
    }
    var vertex: i64[>..] = [];
    for index in indices { vertex.push(weld[index]); }
    var faces: GlFace[>..] = [];
    for i in indices.len/3 {
        faces.push(gl_face(p,uv,indices[i*3],indices[i*3+1],indices[i*3+2]));
    }
    var edges: GlEdge[>..] = [];
    var neighbor: i64[>..] = [];
    neighbor.resize(indices.len,-1);
    for a,k in vertex {
        let b = vertex[gl_corner(k,1)];
        if a < b { edges.push(GlEdge {a,b,k}); }
        else if b < a { edges.push(GlEdge {b,a,k}); }
    }
    sort(edges) { x,y =>
        x.a < y.a || (x.a == y.a && (x.b < y.b || (x.b == y.b && x.corner < y.corner)))
    };
    var edge: i64 = 0;
    while edge+1 < edges.len {
        let a = edges[edge];
        let b = edges[edge+1];
        edge += 1;
        if a.a != b.a || a.b != b.b { continue; }
        edge += 1;
        if a.corner/3 != b.corner/3 {
            neighbor[a.corner] = b.corner/3;
            neighbor[b.corner] = a.corner/3;
        }
    }

    var visited: bool[>..] = [];
    var spaces: Vec3[>..] = [];
    visited.resize(indices.len,false);
    spaces.resize(indices.len,v3(0.0,0.0,0.0));
    var pending: i64[>..] = [];
    var group: i64[>..] = [];
    var basis: GlBasis[>..] = [];
    for id,k in vertex {
        if visited[k] || faces[k/3].flat { continue; }
        let sign = faces[k/3].preserving;
        group.clear();
        pending.push(k);
        while pending.len > 0 {
            let at = pending[pending.len-1];
            let _ = pending.pop();
            if visited[at] { continue; }
            let f = at/3;
            if faces[f].flat && !faces[f].used { faces[f].preserving = sign; }
            if faces[f].preserving != sign { continue; }
            visited[at] = true;
            faces[f].used = true;
            group.push(at);
            for side in 2 {
                let other = neighbor[gl_corner(at,2-2*side)];
                if other < 0 { continue; }
                for c in 3 {
                    let next = other*3+c;
                    if vertex[next] == id { pending.push(next); break; }
                }
            }
        }
        gl_group_basis(group,faces,vertex,p,gl_vertex(normals,3*id),basis,spaces);
    }

    // Only split corners whose stored f32 tangent or handedness differs.
    // Other attributes (including every morph target) use the same copies.
    var links: i64[>..] = [];
    links.resize(count,-1);
    tangents.resize(4*count,0.0);
    for id,k in indices {
        var s = spaces[k];
        var w: f32 = 1.0;
        if v3_dot(s,s) == 0.0 { s = gl_perpendicular(gl_vertex(normals,3*id)); }
        else if !faces[k/3].preserving { w = -1.0; }
        let lanes: f32[4] = [s.x as! f32,s.y as! f32,s.z as! f32,w];
        var dst = id;
        while tangents[4*dst+3] != 0.0 {
            var same = true;
            for i in 4 { if tangents[4*dst+i] != lanes[i] { same = false; break; } }
            if same { break; }
            if links[dst] < 0 {
                links[dst] = links.len;
                links.push(-1);
                copies.push(id);
                tangents.append(lanes);
                dst = links.len-1;
                break;
            }
            dst = links[dst];
        }
        for i in 4 { tangents[4*dst+i] = lanes[i]; }
        indices[k] = dst;
    }
    for id in count {
        if tangents[4*id+3] != 0.0 { continue; }
        let _ = gl_vector(tangents,4*id,gl_perpendicular(gl_vertex(normals,3*id)));
        tangents[4*id+3] = 1.0;
    }
}
