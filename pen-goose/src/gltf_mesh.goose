// Static glTF geometry is baked into world space. Keep collider samples
// in the node's local space and preserve the original vertex numbering.
import std;
import math;
import animation;
import json;
import gltf_assets;
import gltf_cache;
import gltf_tangents;
import gltf_vat;
import gltf_rig;
import gltf_data;
import math_ext;
import protocol;

fn gl_attribute(root: json::Node&, b: const GlBuffers&, attrs: json::Node&, key: const u8[:],
                channels: i64, count: i64, out: f32[>..]&) -> bool {
    if !json::member(attrs,key) { return true; }
    let a = gl_accessor(root,b,gl_int(attrs,key));
    let rgb = key == "COLOR_0" && a.channels == 3;
    if a.count == 0 || (count > 0 && a.count != count) || (a.channels != channels && !rgb) { return false; }
    for i in a.count {
        for c in a.channels {
            let v = gl_lane(b,a,i,c) as! f32;
            if !is_finite_f32(v) { return false; }
            out.push(v);
        }
        if rgb { out.push(1.0); }
    }
    return true;
}

fn gl_indices(root: json::Node&, b: const GlBuffers&, prim: json::Node&, count: i64, out: i64[>..]&) -> bool {
    if !json::member(prim,"indices") {
        for i in count { out.push(i); }
        return count%3 == 0;
    }
    let a = gl_accessor(root,b,gl_int(prim,"indices"));
    if a.count <= 0 || a.count%3 != 0 || a.channels != 1 || a.normalized ||
       (a.kind != 5121 && a.kind != 5123 && a.kind != 5125) { return false; }
    for i in a.count {
        let v = gl_lane(b,a,i,0) as i64;
        if v >= count { return false; }
        out.push(v);
    }
    return true;
}

fn gl_smooth(positions: const f32[:], indices: const i64[:], normals: f32[>..]&) -> bool {
    var sums: Vec3[>..] = [];
    sums.resize(positions.len/3,v3(0.0,0.0,0.0));
    for i in indices.len/3 {
        let a = gl_vertex(positions,3*indices[3*i]);
        let b = gl_vertex(positions,3*indices[3*i+1]);
        let c = gl_vertex(positions,3*indices[3*i+2]);
        let n = v3_cross(v3_sub(b,a),v3_sub(c,a));
        for j in 3 {
            let id = indices[i*3+j];
            sums[id] = v3_add(sums[id],n);
        }
    }
    normals.resize(positions.len,0.0);
    for v,i in sums { if !gl_vector(normals,3*i,v) { return false; } }
    return true;
}

fn gl_mirrored(m: const Mat4&) -> bool {
    let a = v3(m.m[0],m.m[1],m.m[2]);
    let b = v3(m.m[4],m.m[5],m.m[6]);
    let c = v3(m.m[8],m.m[9],m.m[10]);
    return v3_dot(v3_cross(a,b),c) < 0.0;
}

fn gl_targets(root: json::Node&, b: const GlBuffers&, prim: json::Node&, count: i64, world: const Mat4&,
              normal: const Mat4&, copies: const i64[:], out: u8[>..]&) -> bool {
    let targets = gl_count(prim,"targets");
    if targets == 0 { return true; }
    out.append(",\"morphs\":[");
    for i in targets {
        let attrs = gl_at(prim,"targets",i);
        if !attrs { return false; }
        var p: f32[>..] = [];
        var n: f32[>..] = [];
        if !gl_attribute(root,b,attrs,"POSITION",3,count,p) || !gl_attribute(root,b,attrs,"NORMAL",3,count,n) { return false; }
        if p.len == 0 { p.resize(3*count,0.0); }
        var any = false;
        for j in count {
            let at = j*3;
            if !gl_vector(p,at,mat4_mul_dir(world,gl_vertex(p,at))) { return false; }
            if n.len != 0 {
                let v = mat4_mul_dir(normal,gl_vertex(n,at));
                if !gl_vector(n,at,v) { return false; }
                if v.x != 0.0 || v.y != 0.0 || v.z != 0.0 { any = true; }
            }
        }
        if i > 0 { out.push(','); }
        gl_duplicate(p,3,copies);
        gl_duplicate(n,3,copies);
        out.append("{\"positions\":"); gl_numbers(out,p);
        if any { out.append(",\"normals\":"); gl_numbers(out,n); }
        out.push('}');
    }
    out.push(']');
    return true;
}

struct GlBounds {
    low: f32[3] = [3.4028234e38;3],
    high: f32[3] = [-3.4028234e38;3],
}

fn gl_mesh(root: json::Node&, b: const GlBuffers&, s: GlImport&, placed: GlPlacement&,
           prim: json::Node&, label: const u8[:], bounds: GlBounds&) -> bool {
    let attrs = json::member(prim,"attributes");
    if !attrs { return false; }
    var positions: f32[>..] = [];
    var normals: f32[>..] = [];
    var uvs: f32[>..] = [];
    var uvs1: f32[>..] = [];
    var colors: f32[>..] = [];
    var tangents: f32[>..] = [];
    var indices: i64[>..] = [];
    if !gl_attribute(root,b,attrs,"POSITION",3,0,positions) || positions.len == 0 { return false; }
    let count = positions.len/3;
    if !gl_indices(root,b,prim,count,indices) || !gl_attribute(root,b,attrs,"NORMAL",3,count,normals) ||
       !gl_attribute(root,b,attrs,"TEXCOORD_0",2,count,uvs) || !gl_attribute(root,b,attrs,"TEXCOORD_1",2,count,uvs1) ||
       !gl_attribute(root,b,attrs,"COLOR_0",4,count,colors) || !gl_attribute(root,b,attrs,"TANGENT",4,count,tangents) {
        return false;
    }
    if normals.len == 0 && !gl_smooth(positions,indices,normals) { return false; }
    let textured = uvs.len > 0;
    if !textured { uvs.resize(2*count,0.0); }
    var rig: u8[>..] = [];
    let node = gl_at(root,"nodes",placed.index);
    let skinned = gl_int(node,"skin") >= 0 && gl_int(attrs,"JOINTS_0") >= 0;
    let joints = gl_rig(root,b,s,placed.index,skinned,gl_count(prim,"targets"),rig);
    if joints < 0 { return false; }
    let ext = json::member(node,"extensions");
    let instances = json::member(json::member(ext,"EXT_mesh_gpu_instancing"),"attributes");
    let world = if joints > 0 || instances { mat4_identity() } else { placed.world };
    let normal = mat4_normal(world);
    let mirrored = gl_mirrored(world);
    for i in count {
        for c in 3 {
            let x = positions[i*3+c];
            if x < bounds.low[c] { bounds.low[c] = x; }
            if x > bounds.high[c] { bounds.high[c] = x; }
        }
        if placed.points.len < 256*3 {
            s.points.append(positions[i*3..i*3+3]);
            placed.points.len += 3;
        }
        let p = mat4_mul_point(world,gl_vertex(positions,i*3));
        let n = mat4_mul_dir(normal,gl_vertex(normals,i*3));
        if !gl_vector(positions,i*3,p) || !gl_vector(normals,i*3,v3_norm(n)) { return false; }
        if tangents.len > 0 {
            let tangent = mat4_mul_dir(world,gl_vertex(tangents,i*4));
            if !gl_vector(tangents,i*4,v3_norm(tangent)) { return false; }
            if mirrored { tangents[4*i+3] = -tangents[4*i+3]; }
        }
    }
    if mirrored {
        for i in indices.len/3 {
            let tmp = indices[i*3+2];
            indices[i*3+2] = indices[i*3+1];
            indices[i*3+1] = tmp;
        }
    }
    var copies: i64[>..] = [];
    let surface = gl_at(root,"materials",gl_int(prim,"material"));
    let anisotropy = json::member(json::member(surface,"extensions"),"KHR_materials_anisotropy");
    if textured && tangents.len == 0 && (json::member(surface,"normalTexture") ||
       gl_float(anisotropy,"anisotropyStrength") != 0.0) {
        gl_tangents(positions,normals,uvs,indices,tangents,copies);
        gl_duplicate(positions,3,copies);
        gl_duplicate(normals,3,copies);
        gl_duplicate(uvs,2,copies);
        gl_duplicate(uvs1,2,copies);
        gl_duplicate(colors,4,copies);
    }
    gl_cache_order(indices,count+copies.len);
    var out: u8[>..] = [];
    out.append("{\"positions\":"); gl_numbers(out,positions);
    out.append(",\"normals\":"); gl_numbers(out,normals);
    out.append(",\"uvs\":"); gl_numbers(out,uvs);
    if uvs1.len > 0 { out.append(",\"uvs1\":"); gl_numbers(out,uvs1); }
    if colors.len > 0 { out.append(",\"colors\":"); gl_numbers(out,colors); }
    out.append(",\"indices\":[");
    for v,i in indices {
        if i > 0 { out.push(','); }
        format(out,v);
    }
    out.push(']');
    if tangents.len > 0 { out.append(",\"tangents\":"); gl_numbers(out,tangents); }
    let start = s.instances.len;
    if instances && !gl_instances(root,b,instances,placed.world,positions,s.instances,out,joints == 0) { return false; }
    if joints > 0 && !gl_bindings(b,gl_accessor(root,b,gl_int(attrs,"JOINTS_0")),
       gl_accessor(root,b,gl_int(attrs,"WEIGHTS_0")),count,joints,skinned,copies,out) { return false; }
    out.append(rig);
    if !gl_targets(root,b,prim,count,world,normal,copies,out) { return false; }
    out.append("}\n");
    let material = gl_material(root,b,s,gl_int(prim,"material"));
    if material < 0 { return false; }
    let key = gl_add(s,label,".mesh.json",out);
    var vat: i64 = -1;
    if s.vat_fps > 0.0 && joints > 0 && s.animations.len > 0 {
        vat = gl_bake(s,label,out,material);
        if vat < 0 { return false; }
    }
    s.meshes.push(GlMeshRef { mesh: key, material: material, morphs: gl_count(prim,"targets"), joints: joints,
        instances: StrSpan {start,s.instances.len-start}, vat: vat });
    return true;
}

fn gl_meshes(root: json::Node&, b: const GlBuffers&, s: GlImport&) -> bool {
    for index in s.placements.len {
        var placed = s.placements[index];
        let node = gl_at(root,"nodes",placed.index);
        let id = gl_int(node,"mesh");
        if id < 0 { continue; }
        let mesh = gl_at(root,"meshes",id);
        if !node || !mesh { return false; }
        var bounds = GlBounds {};
        placed.first = s.meshes.len;
        placed.points.start = s.points.len;
        let count = gl_count(mesh,"primitives");
        for j in count {
            let prim = gl_at(mesh,"primitives",j);
            if !prim { return false; }
            if gl_int(prim,"mode",4) != 4 { continue; }
            var label: u8[>..] = [];
            if s.primitives > 1 {
                label.append(gl_text(mesh,"name"));
                if label.len == 0 { label.append(gl_text(node,"name")); }
                if label.len == 0 { label.append("mesh"); format(label,id); }
                if count > 1 { label.push('_'); format(label,j); }
            }
            if !gl_mesh(root,b,s,placed,prim,label,bounds) { return false; }
        }
        placed.count = s.meshes.len-placed.first;
        if placed.points.len > 0 {
            for c in 3 { placed.half[c] = max_f64(0.01,(bounds.high[c]-bounds.low[c])*0.5) as! f32; }
        }
        s.placements[index] = placed;
    }
    return s.meshes.len > 0;
}

// Keep instanced vertices local. The runtime consumes a world matrix plus
// four material lanes per instance and a single bound for the whole draw.
fn gl_instances(root: json::Node&, b: const GlBuffers&, attrs: json::Node&, world: const Mat4&,
                positions: const f32[:], list: u8[>..]&, out: u8[>..]&, draw: bool) -> bool {
    let names: const u8[:][3] = ["TRANSLATION","ROTATION","SCALE"];
    let starts: i64[3] = [0,3,7];
    var streams: GlAccessor[3] = [GlAccessor {};3];
    var count: i64 = 0;
    for name,i in names {
        if !json::member(attrs,name) { continue; }
        let a = gl_accessor(root,b,gl_int(attrs,name));
        let signed_rotation = i == 1 && a.normalized && (a.kind == 5120 || a.kind == 5122);
        if a.count == 0 || (count > 0 && a.count != count) || (a.kind != 5126 && !signed_rotation) ||
           a.channels != (if i == 1 { 4 } else { 3 }) { return false; }
        count = a.count;
        streams[i] = a;
    }
    if count == 0 { return false; }
    var bounds = GlBounds {};
    var combined = GlBounds {};
    for v,i in positions {
        if v < bounds.low[i%3] { bounds.low[i%3] = v; }
        if v > bounds.high[i%3] { bounds.high[i%3] = v; }
    }
    list.push('[');
    if draw { out.append(",\"instances\":{\"data\":["); }
    for i in count {
        var trs: f32[10] = [0.0,0.0,0.0,0.0,0.0,0.0,1.0,1.0,1.0,1.0];
        for a,k in streams {
            for j in a.channels {
                let v = gl_lane(b,a,i,j) as! f32;
                if !is_finite_f32(v) { return false; }
                trs[starts[k]+j] = v;
            }
        }
        if i > 0 { list.push(','); }
        list.append("{\"translation\":"); gl_numbers(list,trs[..3]);
        list.append(",\"rotation\":"); gl_numbers(list,trs[3..7]);
        list.append(",\"scale\":"); gl_numbers(list,trs[7..]); list.push('}');
        if !draw { continue; }
        var squared = 0.0;
        for v in trs[3..7] { squared += (v as f64)*(v as f64); }
        if squared > 0.0 {
            let length = sqrt(squared);
            for &v in trs[3..7] { v = (v/length) as! f32; }
        } else { trs[6] = 1.0; }
        let local = local_matrix(trs);
        let m = mat4_mul(world,local);
        if i > 0 { out.push(','); }
        for v in m.m {
            if !is_finite_f32(v as! f32) { return false; }
            format(out,v as! f32); out.push(',');
        }
        out.append("0,0,0,0");
        for corner in 8 {
            var point: f32[3] = [0.0;3];
            for j in 3 { point[j] = if (corner & (1<<j)) == 0 { bounds.low[j] } else { bounds.high[j] }; }
            let v = mat4_mul_point(m,gl_vertex(point,0));
            if !gl_vector(point,0,v) { return false; }
            for j in 3 {
                if point[j] < combined.low[j] { combined.low[j] = point[j]; }
                if point[j] > combined.high[j] { combined.high[j] = point[j]; }
            }
        }
    }
    list.push(']');
    if draw {
        out.append("],\"min\":"); gl_numbers(out,combined.low);
        out.append(",\"max\":"); gl_numbers(out,combined.high); out.push('}');
    }
    return true;
}
