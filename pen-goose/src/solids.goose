// Brushes are intersections of outward-facing half spaces. Keep their
// generated meshes at the end of the asset pools and outside the catalog.
import std;
import packets;
import asset_data;
import protocol;
import math_ext;

struct SolidPlane { normal: Vec3, distance: f64, material: i64 }
struct SolidCorner { point: Vec3, angle: f64 }
struct SolidFace { plane: SolidPlane, start: i64, count: i64, next: i64 = -1 }

fn clear_solids(a: AssetStore&) {
    if a.meshes.len > a.solid_base {
        let first = a.meshes[a.solid_base];
        a.positions.resize(first.pos_start,0.0);
        a.normals.resize(first.norm_start,0.0);
        a.uvs.resize(first.uv_start,0.0);
        a.indices.resize(first.idx_start,0);
        a.meshes.resize(a.solid_base,first);
    }
    a.solid_materials.clear();
    a.solid_source.clear();
    a.solid_revision += 1;
}

fn solid_face(planes: const SolidPlane[:], index: i64, points: SolidCorner[>..]&) {
    let a = planes[index];
    points.clear();
    var sum = v3(0.0,0.0,0.0);
    for b,j in planes {
        if j == index { continue; }
        let ab = v3_cross(a.normal,b.normal);
        for k in j+1..planes.len {
            if k == index { continue; }
            let c = planes[k];
            let bc = v3_cross(b.normal,c.normal);
            let d = v3_dot(a.normal,bc);
            if abs(d) < 1e-9 { continue; }
            let ca = v3_cross(c.normal,a.normal);
            let p = v3_scale(v3_add(v3_add(v3_scale(bc,a.distance),v3_scale(ca,b.distance)),
                                     v3_scale(ab,c.distance)),1.0/d);
            var keep = true;
            for test in planes {
                if v3_dot(test.normal,p) > test.distance+0.001 { keep = false; break; }
            }
            if !keep { continue; }
            for other in points {
                if v3_len(v3_sub(p,other.point)) < 0.001 { keep = false; break; }
            }
            if keep {
                points.push(SolidCorner {p,0.0});
                sum = v3_add(sum,p);
            }
        }
    }
    if points.len < 3 { return; }
    let center = v3_scale(sum,1.0/(points.len as f64));
    let axis = if abs(a.normal.y) < 0.9 { v3(0.0,1.0,0.0) } else { v3(1.0,0.0,0.0) };
    let u = v3_norm(v3_cross(a.normal,axis));
    let v = v3_cross(a.normal,u);
    for &corner in points {
        let offset = v3_sub(corner.point,center);
        corner.angle = atan2_pure(v3_dot(offset,v),v3_dot(offset,u));
    }
    sort(points) { x,y => x.angle < y.angle };
}

fn solid_vertex(a: AssetStore&, p: Vec3, n: Vec3) {
    var u = p.x;
    var v = -p.y;
    if abs(n.x) >= abs(n.y) && abs(n.x) >= abs(n.z) { u = p.z; }
    else if abs(n.y) >= abs(n.z) { v = p.z; }
    a.positions.append([p.x as! f32,p.y as! f32,p.z as! f32]);
    a.normals.append([n.x as! f32,n.y as! f32,n.z as! f32]);
    a.uvs.append([(u*0.5) as! f32,(v*0.5) as! f32]);
}

fn solid_geometry(a: AssetStore&, p: const f32[:], lay: const PacketLayout&) {
    let raw = p[lay.solids_start..lay.solids_start+lay.solids_lanes];
    if raw == a.solid_source[..] { return; }
    clear_solids(a);
    if raw.len == 0 { return; }
    a.solid_source.append(raw);
    var head: i64[>..] = [];
    var tail: i64[>..] = [];
    head.resize(a.materials.len,-1);
    tail.resize(a.materials.len,-1);
    var planes: SolidPlane[>..] = [];
    var corners: SolidCorner[>..] = [];
    var faces: SolidFace[>..] = [];
    var vertices: Vec3[>..] = [];
    var at: i64 = 0;
    for _ in lay.solids_count {
        let count = raw[at] as i64;
        at += SOLID_FLOATS;
        planes.clear();
        for _ in count {
            let n = v3(raw[at],raw[at+1],raw[at+2]);
            let len = v3_len(n);
            planes.push(SolidPlane {v3_scale(n,1.0/len),raw[at+LANE_SOLID_FACE_DISTANCE]/len,
                                    raw[at+LANE_SOLID_FACE_MATERIAL] as i64});
            at += SOLID_FACE_FLOATS;
        }
        // Per-material lists preserve first encounter and polygon order.
        for plane,i in planes {
            solid_face(planes,i,corners);
            if corners.len < 3 { continue; }
            let mat = plane.material;
            if head[mat] < 0 {
                head[mat] = faces.len;
                a.solid_materials.push(mat);
            } else { faces[tail[mat]].next = faces.len; }
            tail[mat] = faces.len;
            faces.push(SolidFace {plane: plane,start: vertices.len,count: corners.len});
            for c in corners { vertices.push(c.point); }
        }
    }
    for mat in a.solid_materials {
        var mesh = MeshRec {pos_start: a.positions.len,vert_count: 0,norm_start: a.normals.len,
                            uv_start: a.uvs.len,idx_start: a.indices.len,idx_count: 0,loaded: true,attempted: true};
        var f = head[mat];
        while f >= 0 {
            let face = faces[f];
            for i in 1..face.count-1 {
                let triangle: i64[3] = [0,i,i+1];
                for corner in triangle {
                    solid_vertex(a,vertices[face.start+corner],face.plane.normal);
                    a.indices.push(mesh.vert_count as u32);
                    mesh.vert_count += 1;
                }
            }
            f = face.next;
        }
        mesh.idx_count = mesh.vert_count;
        mesh.lod_counts[0] = mesh.idx_count;
        a.meshes.push(mesh);
    }
}
