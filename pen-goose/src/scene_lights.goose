// Camera-space selection for shadow-casting point and spot lights.
import std;
import math;
import math_ext;
import packets;
import protocol;

struct ClipPlane {
    normal: Vec3 = Vec3 { x: 0.0, y: 0.0, z: 0.0 },
    offset: f64 = 0.0,
}

struct Frustum {
    planes: ClipPlane[6] = [ClipPlane {};6],
}

fn clipping_planes(vp: const Mat4&) -> Frustum {
    // The camera, cascade and cube matrices cross the renderer
    // boundary as f32. Extract planes from that same rounded product.
    var matrix: f32[16] = [0.0;16];
    for x,i in vp.m { matrix[i] = x as! f32; }
    var frustum = Frustum {};
    for i in 6 {
        let row = i/2;
        let sign: f64 = if i%2 == 0 { 1.0 } else { -1.0 };
        var plane: f64[4] = [0.0;4];
        for j in 4 {
            let w: f64 = if i == 4 { 0.0 } else { matrix[j*4+3] };
            plane[j] = w+sign*matrix[j*4+row];
        }
        let n = v3(plane[0],plane[1],plane[2]);
        let length = v3_len(n);
        if length > 1.0e-12 && is_finite_f64(length) {
            let normal = v3((n.x/length) as! f32,(n.y/length) as! f32,(n.z/length) as! f32);
            frustum.planes[i] = ClipPlane {normal: normal, offset: (plane[3]/length) as! f32};
        }
    }
    return frustum;
}

fn intersects(frustum: const Frustum&, center: Vec3, radius: f64) -> bool {
    let edge = -radius*1.0001-0.00001;
    let x = center.x;
    let y = center.y;
    let z = center.z;
    for i in 6 {
        let plane .= frustum.planes[i];
        if plane.normal.x*x + plane.normal.y*y + plane.normal.z*z + plane.offset < edge { return false; }
    }
    return true;
}

struct LocalCandidate {
    index: i64,
    id: f32,
    size: f64,
}

struct LightFace {
    light: i64 = 0,
    side: i64 = 0,
    view: Mat4,
    projection: Mat4,
    vp: Mat4,
}

struct LocalShadow {
    first: i64 = -1,
    cube: bool = false,
    texel: f32 = 0.0,
}

fn light_face(eye: Vec3, forward: Vec3, up: Vec3, half: f64, near: f64, far: f64) -> LightFace {
    let right = v3_norm(v3_cross(forward,up));
    let above = v3_cross(right,forward);
    let view = Mat4 { m: [
        right.x,above.x,-forward.x,0.0,
        right.y,above.y,-forward.y,0.0,
        right.z,above.z,-forward.z,0.0,
        -v3_dot(right,eye),-v3_dot(above,eye),v3_dot(forward,eye),1.0,
    ] };
    var projection = Mat4 { m: [0.0;16] };
    projection.m[0] = 1.0/half;
    projection.m[5] = 1.0/half;
    projection.m[10] = far/(near-far);
    projection.m[11] = -1.0;
    projection.m[14] = near*far/(near-far);
    let vp = mat4_mul(projection,view);
    return LightFace { view: view, projection: projection, vp: vp };
}

fn cube_direction(i: i64) -> Vec3 {
    let sign: f64 = if i%2 == 0 { 1.0 } else { -1.0 };
    if i < 2 { return v3(sign,0.0,0.0); }
    if i < 4 { return v3(0.0,sign,0.0); }
    return v3(0.0,0.0,sign);
}

fn local_lights(p: const f32[:], lay: const PacketLayout&, limit: i64,
                records: LocalShadow[>..]&, faces: LightFace[>..]&) {
    let budget = p[HDR_SHADOW_LOCAL] as! i64;
    let size: f64 = p[HDR_SHADOW_LOCAL_TEXELS];
    if budget < 1 || size < 16.0 { return; }
    let view = mat4_from_f32(p,HDR_VIEW);
    let projection = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(projection,view);
    let frustum = clipping_planes(vp);
    let inverse = mat4_inverse(view);
    let eye = v3(inverse.m[12],inverse.m[13],inverse.m[14]);
    var asking: LocalCandidate[>..] = [];
    for i in lay.lights_count {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        if p[at+LANE_LIGHT_SHADOW] == 0.0 { continue; }
        let center = v3(p[at],p[at+1],p[at+2]);
        let r: f64 = p[at+LANE_LIGHT_RADIUS];
        if r <= 0.0 || !intersects(frustum,center,r) { continue; }
        let distance = v3_len(v3_sub(center,eye));
        let rank = r/max_f64(1.0e-6,max_f64(distance,r*0.05));
        asking.push(LocalCandidate { index: i, id: p[at+LANE_LIGHT_ID], size: rank });
    }
    sort(asking) { a,b => a.size > b.size || (a.size == b.size &&
        (a.id < b.id || (a.id == b.id && a.index < b.index))) };
    var used: i64 = 0;
    let y = v3(0.0,1.0,0.0);
    let z = v3(0.0,0.0,1.0);
    for pick in asking {
        if used >= budget { break; }
        let at = lay.lights_start+pick.index*LIGHT_FLOATS;
        let center = v3(p[at],p[at+1],p[at+2]);
        let pos = at+LANE_LIGHT_DIRECTION;
        let direction = v3(p[pos],p[pos+1],p[pos+2]);
        let cone: f64 = p[at+LANE_LIGHT_OUTER];
        let spot = cone > 0.17364817766693033 && v3_dot(direction,direction) > 1.0e-12;
        let count: i64 = if spot { 1 } else { 6 };
        if faces.len+count > limit { continue; }
        let far: f64 = p[at+LANE_LIGHT_RADIUS];
        let near = min_f64(far*0.5,clamp_f64(far*0.004,0.02,0.25));
        // Reserve four texels around each face for the shadow filter.
        let tangent = if spot { sqrt(max_f64(0.0,1.0-cone*cone))/cone } else { 1.0 };
        let half = max_f64(1.0e-8,tangent)*size/(size-8.0);
        records[pick.index] = LocalShadow { first: faces.len, cube: !spot, texel: (2.0*half/size) as! f32 };
        for face in count {
            let forward = if spot { v3_norm(direction) } else { cube_direction(face) };
            let up = if abs_f64(forward.y) > 0.99 { z } else { y };
            var lens = light_face(center,forward,up,half,near,far);
            lens.light = pick.index;
            lens.side = face;
            faces.push(lens);
        }
        used += 1;
    }
}
