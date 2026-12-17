// A cut through the hierarchy must replace every member of a group at
// the same distance. Store shared error spheres on the children and the
// parents, and keep group seams fixed through each simplification round.
import std;
import math;
import binary;
import math_ext;
import meshlets;
import mesh_collapse;
import mesh_format;

struct ClusterSphere {
    xyz: f32[3] = [0.0;3], radius: f32 = 0.0,
}

// Seven vec4s, in the order used by PMSH and meshlet_dag_cut.wgsl.
struct HierarchyNode {
    bounds: ClusterSphere = ClusterSphere {},
    cone: f32[4] = [0.0;4],
    local: ClusterSphere = ClusterSphere {},
    parent: ClusterSphere = ClusterSphere {},
    errors: f32[4] = [0.0;4],
    counts: u32[4] = [0;4],
    meta: u32[4] = [0;4],
}

struct Bundle {
    first: i64 = 0, count: i64 = 1,
    links: i64 = 0, end: i64 = 0,
    used: bool = false, score: i64 = 0,
}

struct ClusterEdge {
    key: u64, owner: u32,
}

root struct Hierarchy {
    nodes: HierarchyNode[>..] = [],
    indices: u32[>..] = [],
    levels: u32 = 0, leaves: u32 = 0, roots: u32 = 0,
}

fn next_radius(x: f64) -> f32 {
    return binary::f32_of_bits(binary::bits_of_f32(x as! f32)+1);
}

fn sphere_center(s: ClusterSphere) -> Vec3 { return v3(s.xyz[0],s.xyz[1],s.xyz[2]); }

fn enclosing(spheres: const ClusterSphere[:]) -> ClusterSphere {
    var result = ClusterSphere {};
    for j in 3 {
        var low: f64 = 0.0;
        var high: f64 = 0.0;
        for s,i in spheres {
            let x = s.xyz[j] as f64;
            let r = s.radius as f64;
            if i == 0 || x-r < low { low = x-r; }
            if i == 0 || x+r > high { high = x+r; }
        }
        result.xyz[j] = ((low+high)*0.5) as! f32;
    }
    let center = sphere_center(result);
    var radius: f64 = 0.0;
    for s in spheres { radius = max(radius,v3_len(v3_sub(sphere_center(s),center))+(s.radius as f64)); }
    result.radius = next_radius(radius*1.000001);
    return result;
}

fn read_sphere(data: const u8[:], at: i64) -> ClusterSphere {
    return ClusterSphere { xyz: [mesh_float(data,at),mesh_float(data,at+4),mesh_float(data,at+8)],
                           radius: mesh_float(data,at+12) };
}

fn check_cone(points: const f32[:], indices: const u32[:], cone: f32[:]) {
    if cone[3] >= 1.0 { return; }
    let axis = v3(cone[0],cone[1],cone[2]);
    let length = v3_len(axis);
    var cosine: f64 = 1.0;
    for j in indices.len/3 {
        let n = face_normal(points,indices[j*3],indices[j*3+1],indices[j*3+2]);
        cosine = min(cosine,v3_dot(n,axis)/(length*v3_len(n)));
    }
    if cosine <= 0.0 || length > 1.000001 { cone[3] = 1.0; }
    else {
        let conservative = next_radius(length*sqrt(max(0.0,1.0-cosine*cosine))+0.000002);
        cone[3] = min(1.0,max(cone[3],conservative));
    }
}

fn append_nodes(tree: Hierarchy&, points: const f32[:], descriptors: const u8[:], indices: const u32[:],
                level: u32, sphere: ClusterSphere, error: f32) -> Bundle {
    let first = tree.nodes.len;
    for i in descriptors.len/64 {
        let at = i*64;
        var node = HierarchyNode {};
        node.bounds = read_sphere(descriptors,at);
        for j in 4 {
            node.cone[j] = mesh_float(descriptors,at+16+j*4);
            node.counts[j] = binary::u32le(descriptors,at+32+j*4);
        }
        let start = node.counts[0] as i64;
        check_cone(points,indices[start..start+(node.counts[1] as i64)],node.cone);
        node.counts[0] += tree.indices.len as u32;
        node.local = if level == 0 { node.bounds } else { sphere };
        node.parent = node.local;
        node.errors = [error,1.0e30,level as f32,0.0];
        let group = if level == 0 { tree.nodes.len } else { first };
        node.meta = [group as u32,0xffffffff,level,binary::u32le(descriptors,at+48)];
        tree.nodes.push(node);
    }
    tree.indices.append(indices);
    return Bundle { first: first, count: tree.nodes.len-first };
}

fn pair_key(a: u32, b: u32) -> u64 { return ((a as u64)<<32)|(b as u64); }

// Every manifold edge joining two bundles contributes one adjacency link.
// Negative incidence marks vertices touching open or non-manifold edges.
fn group_frontier(tree: const Hierarchy&, active: Bundle[:], incidence: i64[:], links: u64[>..]&) {
    var edges: ClusterEdge[>..] = [];
    for bundle,owner in active {
        for node in tree.nodes[bundle.first..bundle.first+bundle.count] {
            let at = node.counts[0] as i64;
            for j in node.counts[3] {
                let t = at+3*j;
                for k in 3 {
                    let a = tree.indices[t+k];
                    let b = tree.indices[t+(k+1)%3];
                    incidence[a] += 1;
                    edges.push(ClusterEdge { key: pair_key(min(a,b),max(a,b)), owner: owner as u32 });
                }
            }
        }
    }
    sort(edges) { a,b => a.key < b.key };
    var pos: i64 = 0;
    while pos < edges.len {
        let key = edges[pos].key;
        let begin = pos;
        while pos < edges.len && edges[pos].key == key { pos += 1; }
        if pos-begin != 2 {
            incidence[key>>32] = -1;
            incidence[key&0xffffffff] = -1;
        } else {
            let a = edges[begin].owner;
            let b = edges[begin+1].owner;
            if a != b { links.push(pair_key(a,b)); links.push(pair_key(b,a)); }
        }
    }
    sort(links) { a,b => a < b };
    pos = 0;
    for &bundle,i in active {
        bundle.links = pos;
        while pos < links.len && (links[pos]>>32) == (i as u64) { pos += 1; }
        bundle.end = pos;
    }
}

fn group_distance(tree: const Hierarchy&, bundle: Bundle, origin: Vec3) -> f64 {
    let v = v3_sub(sphere_center(tree.nodes[bundle.first].local),origin);
    return v3_dot(v,v);
}

fn group_neighbors(tree: const Hierarchy&, active: Bundle[:], links: const u64[:], seed: i64, ids: i64[:]) -> i64 {
    ids[0] = seed;
    active[seed].used = true;
    let origin = sphere_center(tree.nodes[active[seed].first].local);
    var size = active[seed].count;
    var n: i64 = 1;
    var adjacent: i64[>..] = [];
    while size < 4 {
        let last = active[ids[n-1]];
        for link in links[last.links..last.end] {
            let neighbor = (link&0xffffffff) as i64;
            if active[neighbor].score == 0 { adjacent.push(neighbor); }
            active[neighbor].score += 1;
        }
        var best: i64 = -1;
        var distance: f64 = 0.0;
        var score: i64 = 0;
        for i in adjacent {
            let b = active[i];
            if b.used || b.count+size > 4 || b.score < score { continue; }
            let d = group_distance(tree,b,origin);
            if b.score > score || d < distance || (d == distance && i < best) {
                best = i;
                score = b.score;
                distance = d;
            }
        }
        if best < 0 {
            var scanned: i64 = 0;
            for i in seed+1..active.len {
                let b = active[i];
                if b.used { continue; }
                if b.count+size <= 4 {
                    let d = group_distance(tree,b,origin);
                    if best < 0 || d < distance { best = i; distance = d; }
                }
                scanned += 1;
                if scanned == 32 { break; }
            }
        }
        if best < 0 { break; }
        active[best].used = true;
        size += active[best].count;
        ids[n] = best;
        n += 1;
    }
    for i in adjacent { active[i].score = 0; }
    return n;
}

fn replace_nodes(tree: Hierarchy&, points: const f32[:], active: const Bundle[:], ids: const i64[:],
                 incidence: const i64[:], mapping: i64[:], level: u32) -> Bundle {
    let failed = Bundle { count: 0 };
    var spheres: ClusterSphere[>..] = [];
    var error: f32 = 0.0;
    var originals: u32[>..] = [];
    var positions: f32[>..] = [];
    var tris: u32[>..] = [];
    var uses: i64[256] = [0;256];
    for id in ids {
        let group = active[id];
        for node in tree.nodes[group.first..group.first+group.count] {
            spheres.push(node.local);
            error = max(error,node.errors[0]);
            let at = node.counts[0] as i64;
            for v in tree.indices[at..at+(node.counts[1] as i64)] {
                if mapping[v] < 0 {
                    mapping[v] = originals.len;
                    originals.push(v);
                    let base = 3*(v as i64);
                    positions.append(points[base..base+3]);
                }
                uses[mapping[v]] += 1;
                tris.push(mapping[v] as u32);
            }
        }
    }
    var locked: bool[256] = [false;256];
    for v,i in originals {
        mapping[v] = -1;
        locked[i] = uses[i] != incidence[v];
    }
    let input = enclosing(spheres);
    let loss = simplify_group(positions,locked,sphere_center(input),tris);
    if loss < 0.0 || tris.len > 6*PATCH_TRIANGLES { return failed; }
    var descriptors: u8[>..] = [];
    var indices: u32[>..] = [];
    build_meshlets(positions,tris,descriptors,indices);
    if descriptors.len > 128 || descriptors.len == 0 { return failed; }
    for i in descriptors.len/64 { spheres.push(read_sphere(descriptors,i*64)); }
    let sphere = enclosing(spheres);
    let bound = next_radius((error as f64)+max(loss,0.0001*(sphere.radius as f64)));
    if !is_finite_f32(bound) || bound >= 1.0e29 { return failed; }
    for &v in indices { v = originals[v]; }
    let parents = append_nodes(tree,points,descriptors,indices,level,sphere,bound);
    for id in ids {
        let group = active[id];
        for &node in tree.nodes[group.first..group.first+group.count] {
            node.parent = sphere;
            node.errors[1] = bound;
            node.meta[1] = parents.first as u32;
        }
    }
    return parents;
}

fn hierarchy_level(tree: Hierarchy&, points: const f32[:], active: Bundle[>..]&, level: u32) -> bool {
    var incidence: i64[>..] = [];
    var mapping: i64[>..] = [];
    var links: u64[>..] = [];
    incidence.resize(points.len/3,0);
    mapping.resize(points.len/3,-1);
    group_frontier(tree,active,incidence,links);
    var next: Bundle[>..] = [];
    let before = tree.nodes.len;
    for seed in active.len {
        if active[seed].used { continue; }
        var ids: i64[4] = [0;4];
        var n = group_neighbors(tree,active,links,seed,ids);
        // A smaller group can still meet the two-parent limit when the
        // four-cluster attempt is constrained by too many boundary locks.
        loop {
            if n > 1 || active[seed].count > 1 {
                let parents = replace_nodes(tree,points,active,ids[..n],incidence,mapping,level);
                if parents.count > 0 { next.push(parents); break; }
            }
            if n == 1 { next.push(Bundle { first: active[seed].first, count: active[seed].count }); break; }
            n -= 1;
            active[ids[n]].used = false;
        }
    }
    if before == tree.nodes.len { return false; }
    active.clear();
    active.append(next);
    return true;
}

fn build_hierarchy(tree: Hierarchy&, points: const f32[:], descriptors: const u8[:], packed: const u32[:]) -> bool {
    let leaves = append_nodes(tree,points,descriptors,packed,0,ClusterSphere {},0.0);
    tree.leaves = leaves.count as u32;
    tree.levels = 1;
    var active: Bundle[>..] = [];
    for i in leaves.count { active.push(Bundle { first: i }); }
    for level in 1..8 {
        if active.len == 1 && active[0].count == 1 { break; }
        if !hierarchy_level(tree,points,active,level as u32) { break; }
        tree.levels += 1;
    }
    for b in active { tree.roots += b.count as u32; }
    return tree.levels > 1;
}
