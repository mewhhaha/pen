// Read the animation streams once. Filter channels and remap their targets
// separately for each primitive's skeleton, preserving the document clip IDs.
import std;
import json;
import gltf_assets;
import gltf_data;
import protocol;

fn gl_stream(b: const GlBuffers&, a: GlAccessor, out: u8[>..]&) -> bool {
    out.push('[');
    for i in a.count {
        for c in a.channels {
            if i+c > 0 { out.push(','); }
            let v = gl_lane(b,a,i,c) as! f32;
            if !is_finite_f32(v) { return false; }
            format(out,v);
        }
    }
    out.push(']');
    return true;
}

fn gl_animations(root: json::Node&, b: const GlBuffers&, s: GlImport&) -> bool {
    for index in gl_count(root,"animations") {
        let clip = gl_at(root,"animations",index);
        let first = s.channels.len;
        var duration: f32 = 0.0;
        for i in gl_count(clip,"channels") {
            let channel = gl_at(clip,"channels",i);
            let sampler = gl_at(clip,"samplers",gl_int(channel,"sampler"));
            let target = json::member(channel,"target");
            let id = gl_int(target,"node");
            let path = gl_text(target,"path");
            if !gl_at(root,"nodes",id) || !sampler { return false; }
            let times = gl_accessor(root,b,gl_int(sampler,"input"));
            let values = gl_accessor(root,b,gl_int(sampler,"output"));
            let mode = gl_text(sampler,"interpolation");
            let cubic = mode == "CUBICSPLINE";
            if !cubic && mode != "STEP" && mode != "" && mode != "LINEAR" { return false; }
            if times.kind != 5126 || times.channels != 1 || times.count == 0 || values.count == 0 { return false; }
            let keys = times.count * (if cubic { 3 } else { 1 });
            var morphs: i64 = 0;
            if path == "weights" {
                if values.channels != 1 || values.count%keys != 0 { return false; }
                morphs = values.count/keys;
            } else {
                if path != "rotation" && path != "translation" && path != "scale" { return false; }
                if values.channels != (if path == "rotation" { 4 } else { 3 }) || values.count != keys { return false; }
            }
            var last: f32 = -1.0;
            for k in times.count {
                let t = gl_lane(b,times,k,0) as! f32;
                if t < 0.0 || t <= last { return false; }
                last = t;
            }
            if last > duration { duration = last; }
            let start = s.animation.len;
            s.animation.append(",\"path\":"); json::format_string(s.animation,path);
            s.animation.append(",\"interpolation\":");
            if cubic { s.animation.append("\"cubic\""); }
            else if mode == "STEP" { s.animation.append("\"step\""); }
            else { s.animation.append("\"linear\""); }
            s.animation.append(",\"times\":");
            if !gl_stream(b,times,s.animation) { return false; }
            s.animation.append(",\"values\":");
            if !gl_stream(b,values,s.animation) { return false; }
            s.animation.push('}');
            s.channels.push(GlChannel {id,morphs,StrSpan {start,s.animation.len-start}});
        }
        if index > 0 { s.clips.push(','); s.clip_names.push(','); }
        let name_start = s.clip_names.len;
        if json::member(clip,"name") { json::format_string(s.clip_names,gl_text(clip,"name")); }
        else { s.clip_names.append("\"clip"); format(s.clip_names,index); s.clip_names.push('"'); }
        let start = s.clips.len;
        s.clips.append("{\"name\":"); s.clips.append(s.clip_names[name_start..]);
        s.clips.append(",\"duration\":"); format(s.clips,duration);
        s.animations.push(GlClip {StrSpan {start,s.clips.len-start},StrSpan {first,s.channels.len-first},duration});
        s.clips.push('}');
    }
    return true;
}

fn gl_bindings(b: const GlBuffers&, joint: GlAccessor, weight: GlAccessor, vertices: i64, size: i64,
               skinned: bool, out: u8[>..]&) -> bool {
    if skinned && (joint.count != vertices || weight.count != vertices ||
       joint.channels != 4 || weight.channels != 4 || joint.normalized ||
       (joint.kind != 5121 && joint.kind != 5123) ||
       (weight.kind != 5126 && (!weight.normalized || (weight.kind != 5121 && weight.kind != 5123)))) {
        return false;
    }
    out.append(",\"joints\":[");
    var weights: f32[>..] = [];
    for i in vertices {
        var ids: i64[4] = [0;4];
        var w: f32[4] = [0.0;4];
        var total: f32 = 0.0;
        if skinned {
            for c in 4 {
                ids[c] = gl_lane(b,joint,i,c) as i64;
                let v = gl_lane(b,weight,i,c) as! f32;
                if v > 0.0 { w[c] = v; total += v; }
            }
        }
        if total > 0.0 && is_finite_f32(total) {
            for c in 4 { w[c] /= total; }
        } else {
            for c in 1..4 { ids[c] = 0; w[c] = 0.0; }
            w[0] = 1.0;
        }
        for c in 4 {
            if ids[c] >= size { return false; }
            if i+c > 0 { out.push(','); }
            format(out,ids[c]);
        }
        weights.append(w);
    }
    out.append("],\"weights\":"); gl_numbers(out,weights);
    return true;
}

fn gl_rig(root: json::Node&, b: const GlBuffers&, s: const GlImport&, id: i64, attrs: json::Node&,
          vertices: i64, targets: i64, out: u8[>..]&) -> i64 {
    let node = gl_at(root,"nodes",id);
    let skin_id = gl_int(node,"skin");
    let skinned = skin_id >= 0 && gl_int(attrs,"JOINTS_0") >= 0;
    var morph = false;
    for ch in s.channels {
        if ch.target == id && ch.morphs > 0 {
            if ch.morphs != targets { return -1; }
            morph = true;
        }
    }
    if !skinned && !morph { return 0; }
    let skin = gl_at(root,"skins",skin_id);
    let size = if skinned { gl_count(skin,"joints") } else { 1 };
    if size == 0 || !gl_bindings(b,gl_accessor(root,b,gl_int(attrs,"JOINTS_0")),
       gl_accessor(root,b,gl_int(attrs,"WEIGHTS_0")),vertices,size,skinned,out) { return -1; }

    // Mark all joint ancestors. A reverse pass works because scene order is
    // parent first. The forward pass then gives each node its rig-local ID.
    var slots: i64[>..] = [];
    slots.resize(gl_count(root,"nodes"),-1);
    var joints: i64[>..] = [];
    if morph { slots[id] = -2; }
    for i in size {
        var index = id;
        if skinned {
            let n,ok = json::as_i64(gl_at(skin,"joints",i));
            if !ok || n < 0 || n >= slots.len { return -1; }
            index = n;
        }
        slots[index] = -2;
        joints.push(index);
    }
    for i in s.placements.len {
        let p = s.placements[s.placements.len-i-1];
        if slots[p.index] == -2 && p.parent >= 0 { slots[s.placements[p.parent].index] = -2; }
    }
    out.append(",\"skeleton\":[");
    var next: i64 = 0;
    for p in s.placements {
        if slots[p.index] != -2 { continue; }
        slots[p.index] = next;
        if next > 0 { out.push(','); }
        next += 1;
        let item = gl_at(root,"nodes",p.index);
        out.append("{\"name\":");
        if json::member(item,"name") { json::format_string(out,gl_text(item,"name")); }
        else { out.append("\"node"); format(out,p.index); out.push('"'); }
        if p.parent >= 0 { out.append(",\"parent\":"); format(out,slots[s.placements[p.parent].index]); }
        out.append(",\"translation\":"); gl_numbers(out,p.transform[..3]);
        out.append(",\"rotation\":"); gl_numbers(out,p.transform[3..7]);
        out.append(",\"scale\":"); gl_numbers(out,p.transform[7..]);
        out.push('}');
    }
    out.append("],\"skin\":[");
    let bind = gl_accessor(root,b,gl_int(skin,"inverseBindMatrices"));
    let supplied = skinned && json::member(skin,"inverseBindMatrices");
    if supplied && (bind.channels != 16 || bind.kind != 5126 || bind.count < size) { return -1; }
    for index,i in joints {
        if slots[index] < 0 { return -1; }
        if i > 0 { out.push(','); }
        out.append("{\"node\":"); format(out,slots[index]);
        out.append(",\"inverseBind\":");
        var matrix: f32[16] = [0.0;16];
        for c in 16 {
            if supplied { matrix[c] = gl_lane(b,bind,i,c) as! f32; }
            else if c%5 == 0 { matrix[c] = 1.0; }
            if !is_finite_f32(matrix[c]) { return -1; }
        }
        gl_numbers(out,matrix); out.push('}');
    }
    out.append("],\"clips\":[");
    for clip,i in s.animations {
        if i > 0 { out.push(','); }
        let h = clip.header;
        out.append(s.clips[h.start..h.start+h.len]); out.append(",\"channels\":[");
        var comma = false;
        for j in clip.channels.len {
            let ch = s.channels[clip.channels.start+j];
            if slots[ch.target] < 0 || (ch.morphs > 0 && ch.target != id) { continue; }
            if comma { out.push(','); }
            comma = true;
            out.append("{\"node\":"); format(out,slots[ch.target]);
            out.append(s.animation[ch.data.start..ch.data.start+ch.data.len]);
        }
        out.append("]}");
    }
    out.push(']');
    return size;
}
