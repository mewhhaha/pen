// The simulation hashes ordinary wire packets directly. A retained packet
// describes an edit, so its replay witness instead covers the resulting
// typed frame. Stream the same walk as pen-protocol without building a
// second copy of the scene or modifying the captured guest packet.
import binary;
import packets;
import protocol;
import retained_scene;
import math_ext;
import sha256;

fn hash_count(h: u64&, count: i64) {
    h = fnv1a_lane(h,count as f32);
}

fn hash_values(h: u64&, values: const f32[:]) {
    for value in values { h = fnv1a_lane(h,value); }
}

// Whole fields are decoded as unsigned integers. Preserve the sign of
// floating-point zero, but canonicalize -0 in flags, indices and counts.
fn typed_value(value: f32, lane: i64, bounds: const i64[:]) -> f32 {
    if binary::bits_of_f32(value) == 0x80000000 {
        for i in bounds.len/2 { if bounds[i*2] == lane { return 0.0; } }
    }
    return value;
}

fn hash_record(h: u64&, p: const f32[:], at: i64, first: i64, end: i64, bounds: const i64[:]) {
    for lane in first..end { h = fnv1a_lane(h,typed_value(p[at+lane],lane,bounds)); }
}

fn hash_matrix(h: u64&, matrix: const Mat4&) {
    for value in matrix.m { h = fnv1a_lane(h,value as! f32); }
}

fn hash_draw(h: u64&, p: const f32[:], at: i64, extras: i64&) {
    hash_record(h,p,at,0,LANE_DRAW_PARAMETERS,BOUNDS_DRAW);
    let params = at+LANE_DRAW_PARAMETERS;
    if p[params] == 4.0 {
        hash_count(h,1);
        hash_values(h,p[params+1..params+5]);
    } else { hash_count(h,0); }
    let n = 4*(p[at+LANE_DRAW_EXTRA] as! i64);
    if n > 0 {
        hash_count(h,1);
        hash_count(h,n);
        hash_values(h,p[extras..extras+n]);
        extras += n;
    } else { hash_count(h,0); }
}

fn hash_instance(h: u64&, obj: const RetainedInst&) {
    hash_count(h,obj.mesh);
    hash_count(h,obj.mat);
    hash_matrix(h,obj.model);
    if obj.override_params {
        hash_count(h,1);
        hash_values(h,obj.parameters);
    } else { hash_count(h,0); }
    hash_count(h,0); // no extra vectors on a retained draw
}

fn hash_records(h: u64&, p: const f32[:], at: i64&, count_lane: i64, stride: i64) {
    let count = p[count_lane] as! i64;
    hash_count(h,count);
    let end = at+count*stride;
    hash_values(h,p[at..end]);
    at = end;
}

fn hash_records(h: u64&, p: const f32[:], at: i64&, count_lane: i64, stride: i64, bounds: const i64[:]) {
    let count = p[count_lane] as! i64;
    hash_count(h,count);
    for _ in count {
        hash_record(h,p,at,0,stride,bounds);
        at += stride;
    }
}

fn hash_variable(h: u64&, p: const f32[:], at: i64&, width: i64, n: i64, bounds: const i64[:]) {
    hash_record(h,p,at,0,width,bounds);
    at += width;
    hash_count(h,n);
    hash_values(h,p[at..at+n]);
    at += n;
}

fn hash_services(h: u64&, p: const f32[:], lay: const PacketLayout&) {
    var count: i64 = 0;
    var at = lay.services_start;
    for _ in lay.services_count {
        let request = service_request(p,at);
        if request.service != SERVICE_KERNEL { count += 1; }
        at = request.vals_start+request.vals_len;
    }
    hash_count(h,count);
    at = lay.services_start;
    for _ in lay.services_count {
        let request = service_request(p,at);
        if request.service != SERVICE_KERNEL {
            hash_variable(h,p,at,SERVICE_REQUEST_FLOATS,request.vals_len,BOUNDS_SERVICE_REQUEST);
        } else { at = request.vals_start+request.vals_len; }
    }
}

// Only scene draws shift when the retained range is inserted. An inset
// owns its own draw list. Explicit motions precede the generated ones.
fn hash_targets(h: u64&, p: const f32[:], at: i64&, count_lane: i64, stride: i64, draw: i64,
                inset: i64, after: i64, scene: const RetainedScene&, bounds: const i64[:]) {
    let n = p[count_lane] as! i64;
    var generated: i64 = 0;
    if count_lane == HDR_MOTION_COUNT {
        generated = scene.motions.len;
        if generated > MAX_MOTIONS-n { generated = MAX_MOTIONS-n; }
    }
    hash_count(h,n+generated);
    for _ in n {
        hash_record(h,p,at,0,draw,bounds);
        var index = p[at+draw] as! i64;
        if index >= after && (inset < 0 || p[at+inset] == 0.0) { index += scene.order.len; }
        hash_count(h,index);
        hash_record(h,p,at,draw+1,stride,bounds);
        at += stride;
    }
    for i in generated {
        hash_count(h,scene.motions[i].draw);
        hash_matrix(h,scene.motions[i].previous);
    }
}

fn hash_published_frame(p: const f32[:], lay: const PacketLayout&, scene: const RetainedScene&) -> u64 {
    if !lay.valid { return 0; }
    if !lay.retained_enabled { return hash_canonical_render_packet(p); }
    var h = fnv1a_init();
    for i in CANONICAL_HEADER {
        var value = typed_value(p[i],i,BOUNDS_HEADER);
        if i == HDR_EXPOSURE_CUT || i == HDR_RETAINED_ENABLED || i == HDR_RETAINED_RESET ||
           i == HDR_RETAINED_AFTER { value = 0.0; }
        if i == HDR_QUALITY_MSAA && value != 4.0 { value = 1.0; }
        h = fnv1a_lane(h,value);
    }
    hash_count(h,0); // session v2 keeps state inside the guest
    hash_count(h,lay.draws_count+scene.order.len);
    var extras = lay.extras_start;
    for i in lay.draws_count+1 {
        if i == lay.retained_after {
            for slot in scene.order { hash_instance(h,scene.slots[slot]); }
        }
        if i < lay.draws_count { hash_draw(h,p,lay.draws_start+i*DRAW_FLOATS,extras); }
    }
    hash_count(h,lay.solids_count);
    var at = lay.solids_start;
    for _ in lay.solids_count {
        let faces = p[at] as! i64;
        hash_count(h,faces);
        at += SOLID_FLOATS;
        for _ in faces {
            hash_record(h,p,at,0,SOLID_FACE_FLOATS,BOUNDS_SOLID_FACE);
            at += SOLID_FACE_FLOATS;
        }
    }
    hash_records(h,p,at,HDR_DECAL_COUNT,DECAL_FLOATS,BOUNDS_DECAL);
    hash_records(h,p,at,HDR_SOUND_COUNT,SOUND_FLOATS,BOUNDS_SOUND);
    hash_records(h,p,at,HDR_SPRITE_COUNT,SPRITE_FLOATS,BOUNDS_SPRITE);
    hash_count(h,lay.insets_count);
    var child = lay.inset_draws_start;
    for _ in lay.insets_count {
        hash_record(h,p,at,0,LANE_INSET_DRAWS+1,BOUNDS_INSET);
        for _ in p[at+LANE_INSET_DRAWS] as! i64 {
            hash_draw(h,p,child,extras);
            child += DRAW_FLOATS;
        }
        hash_record(h,p,at,LANE_INSET_DRAWS+1,INSET_FLOATS,BOUNDS_INSET);
        at += INSET_FLOATS;
    }
    if lay.preferences_lanes > 0 {
        hash_count(h,1);
        hash_count(h,lay.preferences_lanes);
        hash_values(h,p[lay.preferences_start..lay.fields_start]);
    } else { hash_count(h,0); }
    hash_count(h,lay.fields_count);
    at = lay.fields_start;
    for _ in lay.fields_count {
        let n = (p[at+LANE_FIELD_COLUMNS] as! i64)*(p[at+LANE_FIELD_ROWS] as! i64);
        hash_variable(h,p,at,FIELD_FLOATS,n,BOUNDS_FIELD);
    }
    hash_count(h,lay.ui_count);
    for _ in lay.ui_count {
        let n = p[at+LANE_UI_NODE_TEXT_LENGTH] as! i64;
        hash_variable(h,p,at,UI_NODE_FLOATS,n,BOUNDS_UI_NODE);
    }
    hash_services(h,p,lay);
    at = lay.buses_start;
    hash_records(h,p,at,HDR_BUS_COUNT,BUS_FLOATS,BOUNDS_BUS);
    hash_records(h,p,at,HDR_VOICE_COUNT,VOICE_FLOATS,BOUNDS_VOICE);
    hash_targets(h,p,at,HDR_POSE_COUNT,POSE_FLOATS,LANE_POSE_DRAW,LANE_POSE_INSET,lay.retained_after,scene,BOUNDS_POSE);
    hash_records(h,p,at,HDR_EMITTER_COUNT,EMITTER_FLOATS,BOUNDS_EMITTER);
    hash_records(h,p,at,HDR_LIGHT_COUNT,LIGHT_FLOATS,BOUNDS_LIGHT);
    hash_records(h,p,at,HDR_CASCADE_COUNT,CASCADE_FLOATS);
    hash_records(h,p,at,HDR_PROBE_COUNT,PROBE_FLOATS);
    hash_records(h,p,at,HDR_REFLECTION_PROBE_COUNT,REFLECTION_PROBE_FLOATS,BOUNDS_REFLECTION_PROBE);
    hash_records(h,p,at,HDR_FOG_VOLUME_COUNT,FOG_VOLUME_FLOATS,BOUNDS_FOG_VOLUME);
    hash_records(h,p,at,HDR_LISTENER_COUNT,LISTENER_FLOATS);
    hash_records(h,p,at,HDR_PANNER_COUNT,PANNER_FLOATS,BOUNDS_PANNER);
    hash_count(h,0); // instance updates and removals are fully resolved
    hash_count(h,0);
    at = lay.bones_start;
    hash_targets(h,p,at,HDR_BONE_MATRIX_COUNT,BONE_MATRIX_FLOATS,LANE_BONE_MATRIX_DRAW,
                 LANE_BONE_MATRIX_INSET,lay.retained_after,scene,BOUNDS_BONE_MATRIX);
    hash_targets(h,p,at,HDR_MORPH_WEIGHT_COUNT,MORPH_WEIGHT_FLOATS,LANE_MORPH_WEIGHT_DRAW,
                 LANE_MORPH_WEIGHT_INSET,lay.retained_after,scene,BOUNDS_MORPH_WEIGHT);
    hash_targets(h,p,at,HDR_MOTION_COUNT,MOTION_FLOATS,LANE_MOTION_DRAW,-1,lay.retained_after,scene,BOUNDS_MOTION);
    hash_records(h,p,at,HDR_RIBBON_COUNT,RIBBON_FLOATS,BOUNDS_RIBBON);
    hash_records(h,p,at,HDR_HAPTIC_COUNT,HAPTIC_FLOATS,BOUNDS_HAPTIC);
    hash_records(h,p,at,HDR_REVERB_ZONE_COUNT,REVERB_ZONE_FLOATS,BOUNDS_REVERB_ZONE);
    hash_records(h,p,at,HDR_SYNTH_COUNT,SYNTH_VOICE_FLOATS,BOUNDS_SYNTH_VOICE);
    hash_records(h,p,at,HDR_AREA_LIGHT_COUNT,AREA_LIGHT_FLOATS,BOUNDS_AREA_LIGHT);
    hash_records(h,p,at,HDR_PBR_DECAL_COUNT,PBR_DECAL_FLOATS,BOUNDS_PBR_DECAL);
    hash_records(h,p,at,HDR_CAMERA_TARGET_COUNT,CAMERA_TARGET_FLOATS,BOUNDS_CAMERA_TARGET);
    hash_records(h,p,at,HDR_VIDEO_STREAM_COUNT,VIDEO_STREAM_FLOATS,BOUNDS_VIDEO_STREAM);
    return h;
}
