// Camera visibility and discrete LOD. Pick one index range per draw so
// its color, shadow, motion and outline passes agree on the silhouette.
import std;
import math;
import math_ext;
import packets;
import asset_data;
import gpu;
import gpu_draw;
import scene_data;
import scene_lights;

fn mesh_sphere(points: const f32[:], sphere: f32[:]) {
    var low: f64[3] = [0.0;3];
    var high: f64[3] = [0.0;3];
    for i in 3 { low[i] = points[i]; high[i] = points[i]; }
    for i in points.len/3 {
        for j in 3 {
            let v = points[3*i+j] as f64;
            low[j] = min(low[j],v);
            high[j] = max(high[j],v);
        }
    }
    for j in 3 {
        low[j] = (low[j]+high[j])*0.5;
        sphere[j] = low[j] as! f32;
    }
    var farthest: f64 = 0.0;
    for i in points.len/3 {
        var d: f64 = 0.0;
        for j in 3 {
            let r = (points[3*i+j] as f64)-low[j];
            d += r*r;
        }
        farthest = max(farthest,d);
    }
    sphere[3] = (sqrt(farthest)*1.00001+0.000001) as! f32;
}

fn mesh_stretch(m: const Mat4&) -> f64 {
    let x = v3(m.m[0],m.m[1],m.m[2]);
    let y = v3(m.m[4],m.m[5],m.m[6]);
    let z = v3(m.m[8],m.m[9],m.m[10]);
    let a = v3_dot(x,x);
    let b = v3_dot(y,y);
    let c = v3_dot(z,z);
    let xy = v3_dot(x,y);
    let xz = v3_dot(x,z);
    let yz = v3_dot(y,z);
    if xy*xy <= 1.0e-8*a*b && xz*xz <= 1.0e-8*a*c && yz*yz <= 1.0e-8*b*c {
        return sqrt(max(a,max(b,c)));
    }
    // A shear can stretch a diagonal farther than any individual axis.
    return sqrt(a+b+c);
}

fn mesh_detail(g: const GpuFrame&, assets: const AssetStore&, p: const f32[:], draws: MeshDraw[:],
               meshes: const MeshBuffers[:], uniforms: const f32[:], keys: UniformKey[:]) {
    let view = mat4_from_f32(p,HDR_VIEW);
    let proj = mat4_from_f32(p,HDR_PROJECTION);
    let vp = mat4_mul(proj,view);
    let planes = clipping_planes(vp);
    let row = v3(vp.m[3],vp.m[7],vp.m[11]);
    let reach = v3_len(row);
    let pixels = abs_f64(proj.m[5])*(g.scene_h as f64)*0.5;
    for &draw in draws {
        let buffers .= meshes[draw.mesh];
        if draw.solid || buffers.instances != 0 || draw.skin_group != 0 || draw.vertex != buffers.vertex { continue; }
        let shader = assets.materials[draw.material].shader_id;
        let margin = g.programs[shader].stages.margin;
        if margin < 0.0 { continue; }
        let at = (draw.offset as i64)/4;
        let row_id = at/DRAW_STRIDE;
        let b = buffers.sphere;
        // A rewritten uniform resets the key. A mesh swap can also
        // change its local sphere even when all uniforms stay the same.
        if keys[row_id].mesh != draw.mesh {
            let model = mat4_from_f32(uniforms,at);
            keys[row_id].mesh = draw.mesh;
            keys[row_id].center = mat4_mul_point(model,v3(b[0],b[1],b[2]));
            keys[row_id].stretch = mesh_stretch(model);
        }
        let center = keys[row_id].center;
        let stretch = keys[row_id].stretch;
        let radius = ((b[3]+margin) as f64)*stretch;
        draw.center = center;
        draw.radius = radius;
        draw.hidden = !intersects(planes,center,radius);
        let mesh: const MeshRec& = assets.meshes[draw.mesh];
        if mesh.levels < 2 || margin > 0.0 || pixels <= 0.0 { continue; }
        let nearest = max(0.0001,v3_dot(row,center)+vp.m[15]-radius*reach);
        let scale = pixels*stretch/nearest;
        var first = mesh.idx_count;
        for i in 1..mesh.levels {
            if (mesh.lod_errors[i] as f64)*scale <= 1.0 {
                draw.first = first as u32;
                draw.count = mesh.lod_counts[i] as u32;
            }
            first += mesh.lod_counts[i];
        }
    }
}
