// Packet comparisons use owned numbers. Keep the 120 summaries even when
// the older detailed frames have already cycled out of the 16 MiB buffer.
import std;
import packets;
import protocol;
import retained_scene;

const TRACE_CAPACITY: i64 = 4194304;
const TRACE_SETTINGS: i64 = 15;

root struct PacketTrace {
    frames: i64[>..] = [],
    lanes: f32[>..] = [],
    next: i64 = 0,
}

fn trace_lane(t: PacketTrace&,v: f32) {
    if t.next < TRACE_CAPACITY { t.lanes.push(v); }
    else { t.lanes[t.next%TRACE_CAPACITY] = v; }
    t.next += 1;
}

fn trace_append(t: PacketTrace&,values: const f32[:]) {
    for v in values { trace_lane(t,v); }
}

fn trace_item(t: PacketTrace&,values: const f32[:]) {
    trace_lane(t,values.len as f32);
    trace_append(t,values);
}

fn trace_list(t: PacketTrace&,values: const f32[:],at: i64,n: i64,width: i64) {
    for i in n {
        let start = at+i*width;
        trace_item(t,values[start..start+width]);
    }
}

// These are the fields compared by pen-runtime's settings_changed.
// Multiple noncontiguous wire ranges may describe one logical field.
fn trace_settings(t: PacketTrace&,p: const f32[:],lay: const PacketLayout&) {
    trace_item(t,p[HDR_VIEW..HDR_PROJECTION]);
    trace_item(t,p[HDR_PROJECTION..HDR_CLEAR]);
    trace_item(t,p[HDR_CLEAR..HDR_AMBIENT]);
    trace_item(t,p[HDR_AMBIENT..HDR_LIGHT_DIRECTION]);
    trace_item(t,p[HDR_LIGHT_DIRECTION..HDR_LIGHT_COLOR]);
    trace_item(t,p[HDR_LIGHT_COLOR..HDR_ABERRATION]);
    trace_item(t,p[HDR_ABERRATION..HDR_QUALITY_MSAA]);
    let quality: f32[17] = [
        if p[HDR_QUALITY_MSAA] == 4.0 { 4.0 } else { 1.0 }, p[HDR_QUALITY_FXAA],
        p[HDR_QUALITY_SCALE],p[HDR_QUALITY_FILTERING],p[HDR_QUALITY_OCCLUSION],
        p[HDR_QUALITY_SKY],p[HDR_QUALITY_EFFECTS],p[HDR_QUALITY_BLOOM],p[HDR_QUALITY_TAA],
        p[HDR_QUALITY_SSR],p[HDR_QUALITY_VOLUMETRICS],p[HDR_QUALITY_SSGI],p[HDR_QUALITY_OIT],
        p[HDR_QUALITY_PHYSICAL_SKY],p[HDR_QUALITY_UPSCALE],p[HDR_QUALITY_RAY_TRACING],p[HDR_QUALITY_DDGI],
    ];
    trace_item(t,quality);
    trace_item(t,p[HDR_SKY_ZENITH..HDR_PROBE_VOLUME_REVISION]);
    trace_lane(t,(HDR_SHADOW_VIEW-HDR_FOG_RADIUS+HDR_QUALITY_VOLUMETRICS-HDR_FOG_EDGE) as f32);
    trace_append(t,p[HDR_FOG_RADIUS..HDR_SHADOW_VIEW]);
    trace_append(t,p[HDR_FOG_EDGE..HDR_QUALITY_VOLUMETRICS]);
    trace_item(t,p[HDR_SHADOW_VIEW..HDR_BLUR]);
    trace_item(t,p[HDR_BLUR..HDR_BLUR+1]);
    trace_item(t,p[HDR_CLOUDS_COVER..HDR_HIDE_CURSOR]);
    trace_item(t,p[HDR_HIDE_CURSOR..HDR_HIDE_CURSOR+1]);
    trace_item(t,p[lay.preferences_start..lay.fields_start]);
}

fn trace_draw(t: PacketTrace&,p: const f32[:],at: i64,extras: i64&) {
    let count = p[at+LANE_DRAW_PARAMETERS] as! i64;
    let n = 4*(p[at+LANE_DRAW_EXTRA] as! i64);
    let width = LANE_DRAW_PARAMETERS+1+count;
    trace_lane(t,(width+n) as f32);
    trace_append(t,p[at..at+width]);
    trace_append(t,p[extras..extras+n]);
    extras += n;
}

fn trace_instance(t: PacketTrace&,instance: const RetainedInst&) {
    let n = if instance.override_params { 4 } else { 0 };
    trace_lane(t,(LANE_DRAW_PARAMETERS+1+n) as f32);
    trace_lane(t,instance.mesh as f32);
    trace_lane(t,instance.mat as f32);
    for v in instance.model.m { trace_lane(t,v as f32); }
    trace_lane(t,n as f32);
    if n > 0 { trace_append(t,instance.parameters); }
}

fn trace_frame(t: PacketTrace&,index: i64,shift: bool,input: const f32[:],p: const f32[:],
               lay: const PacketLayout&,scene: const RetainedScene&) {
    if shift { for i in index { t.frames[i] = t.frames[i+1]; } }
    t.frames.resize(index,0);
    t.frames.push(t.next);
    trace_append(t,input);
    trace_settings(t,p,lay);
    var extra = lay.extras_start;
    for i in lay.draws_count+1 {
        if lay.retained_enabled && i == lay.retained_after {
            for slot in scene.order { trace_instance(t,scene.slots[slot]); }
        }
        if i < lay.draws_count { trace_draw(t,p,lay.draws_start+i*DRAW_FLOATS,extra); }
    }
    var at = lay.solids_start;
    for _ in lay.solids_count {
        let end = at+SOLID_FLOATS+(p[at] as! i64)*SOLID_FACE_FLOATS;
        trace_item(t,p[at..end]);
        at = end;
    }
    trace_list(t,p,lay.decals_start,lay.decals_count,DECAL_FLOATS);
    trace_list(t,p,lay.sounds_start,lay.sounds_count,SOUND_FLOATS);
    trace_list(t,p,lay.sprites_start,lay.sprites_count,SPRITE_FLOATS);
    var child = lay.inset_draws_start;
    for i in lay.insets_count {
        let start = t.next;
        trace_lane(t,0.0);
        let inset = lay.insets_start+i*INSET_FLOATS;
        trace_append(t,p[inset..inset+INSET_FLOATS]);
        for _ in p[inset+LANE_INSET_DRAWS] as! i64 {
            trace_draw(t,p,child,extra);
            child += DRAW_FLOATS;
        }
        if t.next-start <= TRACE_CAPACITY { t.lanes[start%TRACE_CAPACITY] = (t.next-start-1) as f32; }
    }
    at = lay.fields_start;
    for _ in lay.fields_count {
        let end = at+FIELD_FLOATS+(p[at+LANE_FIELD_COLUMNS] as! i64)*(p[at+LANE_FIELD_ROWS] as! i64);
        trace_item(t,p[at..end]); at = end;
    }
    for _ in lay.ui_count {
        let end = at+UI_NODE_FLOATS+(p[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
        trace_item(t,p[at..end]); at = end;
    }
    for _ in lay.services_count {
        let end = at+SERVICE_REQUEST_FLOATS+(p[at+LANE_SERVICE_REQUEST_VALUE_COUNT] as! i64);
        trace_item(t,p[at..end]); at = end;
    }
    trace_list(t,p,lay.buses_start,lay.buses_count,BUS_FLOATS);
    trace_list(t,p,lay.voices_start,lay.voices_count,VOICE_FLOATS);
}

fn trace_equal(t: const PacketTrace&,a: i64,b: i64,width: i64) -> bool {
    for i in width {
        if t.lanes[(a+i)%TRACE_CAPACITY] != t.lanes[(b+i)%TRACE_CAPACITY] { return false; }
    }
    return true;
}

fn trace_changes(t: const PacketTrace&,a: i64&,b: i64&,na: i64,nb: i64) -> i64 {
    var changed = max(na,nb)-min(na,nb);
    for i in max(na,nb) {
        let left = if i < na { t.lanes[a%TRACE_CAPACITY] as! i64 } else { 0 };
        let right = if i < nb { t.lanes[b%TRACE_CAPACITY] as! i64 } else { 0 };
        if i < min(na,nb) && (left != right || !trace_equal(t,a+1,b+1,left)) { changed += 1; }
        if i < na { a += 1+left; }
        if i < nb { b += 1+right; }
    }
    return changed;
}

fn trace_diff(t: const PacketTrace&,summaries: const f32[:],left: i64,right: i64,reply: f32[>..]&) -> bool {
    var row_a: i64 = -1;
    var row_b: i64 = -1;
    for start,i in t.frames {
        if t.next-start > TRACE_CAPACITY { continue; }
        let position = summaries[i*DEVTOOLS_PACKET_COUNT] as! i64;
        if position == left { row_a = i; }
        if position == right { row_b = i; }
    }
    if row_a < 0 || row_b < 0 { return false; }
    var a = t.frames[row_a];
    var b = t.frames[row_b];
    reply[2] = 1.0;
    for field in 1..DEVTOOLS_PACKET_COUNT {
        let na = summaries[row_a*DEVTOOLS_PACKET_COUNT+field] as! i64;
        let nb = summaries[row_b*DEVTOOLS_PACKET_COUNT+field] as! i64;
        var count: i64 = 0;
        if field == DEVTOOLS_PACKET_EVENTS || field == DEVTOOLS_PACKET_INPUT {
            let events = field == DEVTOOLS_PACKET_EVENTS;
            let stride = if events { 5 } else { 1 };
            let header = if events { 5 } else { 0 };
            count = max(na,nb)-min(na,nb);
            for j in min(na,nb) {
                let at = header+j*stride;
                if !trace_equal(t,a+at,b+at,stride) { count += 1; }
            }
            if !events { a += na; b += nb; }
        } else if field == DEVTOOLS_PACKET_PACKET { count = if na == nb { 0 } else { 1 }; }
        else if field == DEVTOOLS_PACKET_SETTINGS { count = trace_changes(t,a,b,TRACE_SETTINGS,TRACE_SETTINGS); }
        else if field == DEVTOOLS_PACKET_REQUESTS { count = popcount((na^nb) as u64); }
        else { count = trace_changes(t,a,b,na,nb); }
        reply.push(na as f32); reply.push(nb as f32); reply.push(count as f32);
    }
    return true;
}
