// Iterate the default scene in parent-first order. The neutral scene stores
// local transforms. Static geometry and standalone lights use world space.
import std;
import json;
import math;
import math_ext;
import animation;
import gltf_data;
import gltf_assets;
import gltf_tangents;
import gltf_mesh;
import protocol;

fn gl_transform(node: json::Node&, dst: f32[:], local: Mat4&) -> bool {
    if !json::member(node,"matrix") {
        if !gl_array(node,"translation",dst[..3]) || !gl_array(node,"rotation",dst[3..7]) ||
           !gl_array(node,"scale",dst[7..]) { return false; }
        local = local_matrix(dst);
        for &v in local.m { v = (v as! f32) as f64; }
        return true;
    }
    var lanes: f32[16] = [0.0;16];
    if !gl_array(node,"matrix",lanes) { return false; }
    local = mat4_from_f32(lanes,0);
    var r = local;
    for c in 3 {
        dst[c] = lanes[12+c];
        var scale = v3_len(gl_vertex(lanes,4*c));
        if c == 2 && gl_mirrored(local) { scale = -scale; }
        dst[7+c] = scale as! f32;
        if scale == 0.0 { return false; }
        for j in 3 { r.m[4*c+j] /= scale; }
    }
    let trace = r.m[0]+r.m[5]+r.m[10];
    if trace > 0.0 {
        let v = 2.0*sqrt(trace+1.0);
        dst[3] = ((r.m[6]-r.m[9])/v) as! f32;
        dst[4] = ((r.m[8]-r.m[2])/v) as! f32;
        dst[5] = ((r.m[1]-r.m[4])/v) as! f32;
        dst[6] = (v/4.0) as! f32;
    } else {
        var i: i64 = 0;
        if r.m[5] > r.m[0] { i = 1; }
        if r.m[10] > r.m[i*5] { i = 2; }
        let j = (i+1)%3; let k = (i+2)%3;
        let v = 2.0*sqrt(1.0+r.m[5*i]-r.m[5*j]-r.m[5*k]);
        dst[i+3] = (v/4.0) as! f32;
        dst[j+3] = ((r.m[4*i+j]+r.m[4*j+i])/v) as! f32;
        dst[k+3] = ((r.m[4*i+k]+r.m[4*k+i])/v) as! f32;
        dst[6] = ((r.m[4*j+k]-r.m[4*k+j])/v) as! f32;
    }
    return true;
}

struct GlVisit { index: i64, parent: i64 }

fn gl_children(node: json::Node&, key: const u8[:], parent: i64, stack: GlVisit[>..]&) -> bool {
    let count = gl_count(node,key);
    for i in count {
        let index,ok = json::as_i64(gl_at(node,key,count-i-1));
        if !ok || index < 0 { return false; }
        stack.push(GlVisit {index,parent});
    }
    return true;
}

fn gl_walk(root: json::Node&, s: GlImport&, scale: f32) -> bool {
    let scene = gl_at(root,"scenes",gl_int(root,"scene",0));
    if !scene { return false; }
    s.root_scale = scale;
    var stack: GlVisit[>..] = [];
    var seen: bool[>..] = [];
    seen.resize(gl_count(root,"nodes"),false);
    if !gl_children(scene,"nodes",-1,stack) { return false; }
    while stack.len > 0 {
        let visit = stack[stack.len-1];
        let _ = stack.pop();
        let id = visit.index;
        if id >= seen.len || seen[id] { return false; }
        seen[id] = true;
        let node = gl_at(root,"nodes",id);
        if !node || !gl_children(node,"children",s.placements.len,stack) { return false; }
        var p = GlPlacement {index: id,parent: visit.parent,world: mat4_identity()};
        var local = mat4_identity();
        if !gl_transform(node,p.transform,local) { return false; }
        if visit.parent >= 0 { p.world = mat4_mul(s.placements[visit.parent].world,local); }
        else {
            p.world = local;
        }
        let mesh = gl_int(node,"mesh");
        if mesh >= 0 {
            let item = gl_at(root,"meshes",mesh);
            if !item { return false; }
            s.primitives += gl_count(item,"primitives");
        }
        s.placements.push(p);
    }
    return s.primitives > 0;
}

fn gl_camera(root: json::Node&, idx: i64, out: u8[>..]&) -> bool {
    let camera = gl_at(root,"cameras",idx);
    let kind = gl_text(camera,"type");
    let lens = json::member(camera,kind);
    if !lens || (kind != "perspective" && kind != "orthographic") { return false; }
    let perspective = kind == "perspective";
    let fov = if perspective { (gl_float(lens,"yfov")*180.0/PI) as! f32 } else { 45.0 as f32 };
    out.append(",\"camera\":{\"perspective\":"); json::format_bool(out,perspective);
    out.append(",\"fov_deg\":"); format(out,fov);
    out.append(",\"near\":"); format(out,gl_float(lens,"znear"));
    out.append(",\"far\":"); format(out,gl_float(lens,"zfar",500.0)); out.push('}');
    return true;
}

fn gl_light(root: json::Node&, node: json::Node&, idx: i64, p: const GlPlacement&,
            out: u8[>..]&, lights: u8[>..]&) -> bool {
    let list = json::member(json::member(root,"extensions"),"KHR_lights_punctual");
    let light = gl_at(list,"lights",idx);
    let kind = gl_text(light,"type");
    if !light || (kind != "directional" && kind != "point" && kind != "spot") { return false; }
    var name: u8[>..] = [];
    name.append(gl_text(light,"name"));
    if name.len == 0 { name.append(gl_text(node,"name")); }
    if name.len == 0 { name.append("light"); format(name,idx); }
    var color: f32[3] = [1.0;3];
    if !gl_array(light,"color",color) { return false; }
    let pos: f32[3] = [p.world.m[12] as! f32,p.world.m[13] as! f32,p.world.m[14] as! f32];
    let dir = v3_norm(v3(-p.world.m[8],-p.world.m[9],-p.world.m[10]));
    let direction: f32[3] = [dir.x as! f32,dir.y as! f32,dir.z as! f32];
    if lights.len > 0 { lights.push(','); }
    lights.append("{\"name\":"); json::format_string(lights,name);
    lights.append(",\"position\":"); gl_numbers(lights,pos);
    lights.append(",\"direction\":"); gl_numbers(lights,direction);
    var common: u8[>..] = [];
    common.append("\"kind\":"); json::format_string(common,kind);
    common.append(",\"color\":"); gl_numbers(common,color);
    common.append(",\"intensity\":"); format(common,gl_float(light,"intensity",1.0));
    out.append(",\"light\":{"); out.append(common);
    lights.push(','); lights.append(common);
    let distance = gl_float(light,"range",20.0);
    out.append(",\"range\":"); format(out,distance);
    if json::member(light,"range") && distance > 0.0 { lights.append(",\"range\":"); format(lights,distance); }
    if kind == "spot" {
        let spot = json::member(light,"spot");
        let inner = gl_float(spot,"innerConeAngle");
        let outer = gl_float(spot,"outerConeAngle",PI/4.0);
        out.append(",\"inner_cone\":"); format(out,inner);
        out.append(",\"outer_cone\":"); format(out,outer);
        lights.append(",\"inner_cone_angle\":"); format(lights,inner);
        lights.append(",\"outer_cone_angle\":"); format(lights,outer);
    }
    lights.push('}'); out.push('}');
    return true;
}

fn gl_node_start(s: GlImport&, name: const u8[:], parent: i64, p: const GlPlacement&) {
    if s.node_count > 0 { s.scene.push(','); }
    s.node_count += 1;
    s.scene.append("{\"name\":"); json::format_string(s.scene,name);
    if parent >= 0 { s.scene.append(",\"parent\":"); format(s.scene,parent); }
    s.scene.append(",\"transform\":{\"position\":"); gl_numbers(s.scene,p.transform[..3]);
    s.scene.append(",\"rotation\":"); gl_numbers(s.scene,p.transform[3..7]);
    var size: f32[3] = [1.0;3];
    for c in 3 {
        size[c] = p.transform[7+c];
        if p.parent < 0 && abs(s.root_scale-1.0) > 0.000001 { size[c] *= s.root_scale; }
    }
    s.scene.append(",\"scale\":"); gl_numbers(s.scene,size);
    s.scene.push('}');
}

fn gl_collider(s: GlImport&, p: const GlPlacement&, suffix: const u8[:]) {
    s.colliders += 1;
    s.scene.append(",\"collider\":{\"shape\":");
    if suffix == "-convcol" && p.points.len > 0 {
        s.scene.append("\"convex_hull\",\"points\":[");
        for j in p.points.len/3 {
            if j > 0 { s.scene.push(','); }
            let at = p.points.start+3*j;
            gl_numbers(s.scene,s.points[at..at+3]);
        }
        s.scene.push(']');
    } else if suffix == "-col" && p.count > 0 {
        s.scene.append("\"tri_mesh\",\"mesh\":"); json::format_string(s.scene,gl_key(s,s.meshes[p.first].mesh));
    } else {
        s.scene.append("\"box\",\"half_extents\":"); gl_numbers(s.scene,p.half);
    }
    s.scene.push('}');
}

struct GlLod {
    parent: i64, name: StrSpan,
    levels: i64[4] = [-1;4],
}

fn gl_lod_level(name: const u8[:]) -> i64 {
    if name.len <= 5 { return -1; }
    let stem = name[..name.len-1];
    let n = name[name.len-1];
    if n < '0' || n > '3' || !(ends_with(stem,"_LOD") || ends_with(stem,"-lod")) { return -1; }
    return (n as i64)-48;
}

fn gl_group(s: GlImport&, group: const GlLod&, name: const u8[:]) {
    let thresholds: f32[4] = [1.0,0.5,0.25,0.125];
    var lods: u8[>..] = [];
    for idx,level in group.levels {
        if idx < 0 { continue; }
        let p = s.placements[idx];
        let mesh = s.meshes[p.first];
        if lods.len == 0 {
            gl_node_start(s,name,group.parent,p);
            s.scene.append(",\"meshes\":[");
            var first: u8[>..] = [];
            gl_mesh_ref(s,mesh,first);
            s.scene.append(first);
            s.scene.append(",\"lods\":[");
        } else { lods.push(','); }
        gl_mesh_ref(s,mesh,lods);
        lods.append(",\"screen_threshold\":"); format(lods,thresholds[level]); lods.push('}');
    }
    s.scene.append(lods);
    s.scene.append("]}]}");
    s.groups += 1;
}

fn gl_scene(root: json::Node&, s: GlImport&, source: const u8[:], name: const u8[:]) -> bool {
    s.scene.append("{\"name\":"); json::format_string(s.scene,name);
    s.scene.append(",\"source\":"); json::format_string(s.scene,source);
    s.scene.append(",\"nodes\":[");
    var groups: GlLod[>..] = [];
    var pool: u8[>..] = [];
    for i in s.placements.len {
        let p = s.placements[i];
        let node = gl_at(root,"nodes",p.index);
        if !node { return false; }
        let parent = if p.parent < 0 { -1 } else { s.placements[p.parent].node };
        var label: u8[>..] = [];
        label.append(gl_text(node,"name"));
        if label.len == 0 { label.append("node_"); format(label,p.index); }
        let camera = gl_int(node,"camera");
        let light = gl_int(json::member(json::member(node,"extensions"),"KHR_lights_punctual"),"light");
        let level = gl_lod_level(label);
        if level >= 0 && p.count > 0 && gl_count(node,"children") == 0 && camera < 0 && light < 0 {
            let base = label[..label.len-5];
            var slot: i64 = 0;
            while slot < groups.len {
                let item = groups[slot];
                let key = pool[item.name.start..item.name.start+item.name.len];
                if item.parent > parent || (item.parent == parent && compare(key,base) >= 0) { break; }
                slot += 1;
            }
            if slot == groups.len || groups[slot].parent != parent ||
               pool[groups[slot].name.start..groups[slot].name.start+groups[slot].name.len] != base {
                let g = GlLod {parent: parent,name: StrSpan {pool.len,base.len}};
                pool.append(base);
                groups.push(g);
                var j = groups.len-1;
                while j > slot { groups[j] = groups[j-1]; j -= 1; }
                groups[slot] = g;
            }
            groups[slot].levels[level] = i;
            continue;
        }
        var end = label.len;
        let suffixes: const u8[:][3] = ["-colonly","-convcol","-col"];
        for suffix in suffixes {
            if ends_with(label,suffix) { end -= suffix.len; break; }
        }
        s.placements[i].node = s.node_count;
        gl_node_start(s,label[..end],parent,p);
        if p.count > 0 && label[end..] != "-colonly" {
            var refs: u8[>..] = [];
            for j in p.count {
                if j > 0 { refs.push(','); }
                gl_mesh_ref(s,s.meshes[p.first+j],refs); refs.push('}');
            }
            s.scene.append(",\"meshes\":["); s.scene.append(refs); s.scene.push(']');
        }
        if gl_int(node,"skin") >= 0 && s.clip_names.len > 0 {
            s.scene.append(",\"clips\":["); s.scene.append(s.clip_names); s.scene.push(']');
        }
        if end < label.len { gl_collider(s,p,label[end..]); }
        if camera >= 0 && !gl_camera(root,camera,s.scene) { return false; }
        if light >= 0 && !gl_light(root,node,light,p,s.scene,s.lights) { return false; }
        s.scene.push('}');
    }
    for g in groups { gl_group(s,g,pool[g.name.start..g.name.start+g.name.len]); }
    s.scene.append("]}\n");
    return true;
}
