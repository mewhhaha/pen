// Pen Session Protocol v2 & Packet Codec (matching protocol/schema.json and pen-protocol).
import std;
import text_util;
import packets;
import os;
import json;
import json_parse;
import binary;
import math_ext;
import sha256;
import packet_origin;
import frame_diagnostic;

// Session Protocol v2 handshake & operation constants.
const HANDSHAKE_MAGIC: f32 = 4670544.0; // 0x474450
const PROGRAM_VERSION: f32 = 2.0;

const OP_STOP: i64 = 0;
const OP_CREATE: i64 = 1;
const OP_FRAME: i64 = 2;
const OP_SNAPSHOT: i64 = 3;
const OP_RESTORE: i64 = 4;
const OP_SCENE: i64 = 5;
const OP_LOAD_SCENE: i64 = 6;

const FRAME_HEADER_FLOATS: i64 = 5;

struct EventRecord {
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    e: f32,
}

fn ev_make(tag: i64, b: f32, c: f32, d: f32, e: f32) -> EventRecord {
    return EventRecord { a: tag as f32, b: b, c: c, d: d, e: e };
}

// Key code mapping identical to pen_protocol::boundary::key_code.
fn key_code(key: const u8[:]) -> f32 {
    if str_eq(key, "ArrowLeft") { return KEY_ARROW_LEFT as f32; }
    if str_eq(key, "ArrowRight") { return KEY_ARROW_RIGHT as f32; }
    if str_eq(key, "ArrowUp") { return KEY_ARROW_UP as f32; }
    if str_eq(key, "ArrowDown") { return KEY_ARROW_DOWN as f32; }
    if str_eq(key, "Tab") { return KEY_TAB as f32; }
    if str_eq(key, "Delete") { return KEY_DELETE as f32; }
    if str_eq(key, "Escape") { return KEY_ESCAPE as f32; }
    if str_eq(key, "Backspace") { return KEY_BACKSPACE as f32; }
    if str_eq(key, "Enter") { return KEY_ENTER as f32; }
    if str_eq(key, "PageUp") { return KEY_PAGE_UP as f32; }
    if str_eq(key, "PageDown") { return KEY_PAGE_DOWN as f32; }
    if str_eq(key, "Home") { return KEY_HOME as f32; }
    if str_eq(key, "End") { return KEY_END as f32; }
    if str_eq(key, "Insert") { return KEY_INSERT as f32; }
    if str_eq(key, "F1") { return KEY_F1 as f32; }
    if str_eq(key, "F2") { return KEY_F2 as f32; }
    if str_eq(key, "F3") { return KEY_F3 as f32; }
    if str_eq(key, "F4") { return KEY_F4 as f32; }
    if str_eq(key, "F5") { return KEY_F5 as f32; }
    if str_eq(key, "F6") { return KEY_F6 as f32; }
    if str_eq(key, "F7") { return KEY_F7 as f32; }
    if str_eq(key, "F8") { return KEY_F8 as f32; }
    if str_eq(key, "F9") { return KEY_F9 as f32; }
    if str_eq(key, "F10") { return KEY_F10 as f32; }
    if str_eq(key, "F11") { return KEY_F11 as f32; }
    if str_eq(key, "F12") { return KEY_F12 as f32; }
    if str_eq(key, "Shift") { return KEY_SHIFT as f32; }
    if str_eq(key, "Control") { return KEY_CONTROL as f32; }
    if str_eq(key, "Alt") { return KEY_ALT as f32; }
    if str_eq(key, "Meta") { return KEY_META as f32; }
    return 0.0;
}

// The integer nearest to v, for 0 <= v < 2^23. Adding 2^23 leaves it in the
// low bits, which costs much less than a general float conversion.
fn small_whole(v: f32) -> i64 {
    return (binary::bits_of_f32(v+8388608.0) & 0x7fffff) as i64;
}

fn whole_nonneg(v: f32) -> i64, bool {
    // A NaN fails both comparisons.
    if !(v >= 0.0 && v <= 16777215.0) { return 0, false; }
    if v >= 8388608.0 { return v as! i64, true; }
    let iv = small_whole(v);
    if (iv as f32) != v { return 0, false; }
    return iv, true;
}

fn check_count(packet: const f32[:], idx: i64, max_val: i64) -> i64, bool {
    if idx < 0 || idx >= packet.len { return 0,false; }
    let v = packet[idx];
    if !(v >= 0.0 && v <= (max_val as f32)) { return 0, false; }
    if v >= 8388608.0 { return v as! i64, true; }
    let iv = small_whole(v);
    if (iv as f32) != v { return 0, false; }
    return iv, true;
}

// Leave the current depth convention in place for orthographic views.
// A right-handed perspective with an infinite far plane has m[10] == 0.
fn camera_reversed(proj: const f32[:], current: bool) -> bool {
    if proj[11] < -0.5 && all_f32_finite(proj) {
        if proj[10] >= 0.0 && proj[14] > 0.0 { return true; }
        if proj[10] < 0.0 && proj[14] < 0.0 { return false; }
    }
    return current;
}

// Adding one to an exponent of all ones carries into the sign bit, so the
// carries can be collected eight lanes at a time.
fn all_f32_finite(vals: const f32[:]) -> bool {
    const EXPONENT: u64 = 0x7f80_0000_7f80_0000;
    const ONE: u64 = 0x0080_0000_0080_0000;
    var rest = bytes_of(vals);
    var carry: u64 = 0;
    while rest.len >= 32 {
        carry |= (binary::u64le(rest,0) & EXPONENT)+ONE;
        carry |= (binary::u64le(rest,8) & EXPONENT)+ONE;
        carry |= (binary::u64le(rest,16) & EXPONENT)+ONE;
        carry |= (binary::u64le(rest,24) & EXPONENT)+ONE;
        rest = rest[32..];
    }
    while rest.len >= 4 {
        carry |= ((binary::u32le(rest,0) & 0x7f80_0000) as u64)+0x0080_0000;
        rest = rest[4..];
    }
    return (carry & 0x8000_0000_8000_0000) == 0;
}

fn validate_schema_f32(v: f32) -> i64, bool {
    let n, ok = whole_nonneg(v);
    if !ok || n < 1 || n > MAX_STATE_FLOATS {
        return 0, false;
    }
    return n, true;
}

// Encodes an input frame packet identically to pen_protocol::boundary::encode_frame.
fn encode_input_frame(
    elapsed: f64,
    width: i64,
    height: i64,
    events: const EventRecord[:],
    state: const f32[:],
    out: f32[>..]&,
) -> bool {
    out.clear();
    if !is_finite_f64(elapsed) || elapsed < 0.0 { return false; }
    if width < 1 || width > 0xffffff || height < 1 || height > 0xffffff { return false; }
    if events.len > MAX_EVENTS || state.len > MAX_STATE_FLOATS { return false; }
    out.push(elapsed as! f32);
    out.push(width as f32);
    out.push(height as f32);
    out.push(events.len as f32);
    out.push(state.len as f32);
    for ev in events {
        if !is_finite_f32(ev.a) || !is_finite_f32(ev.b) || !is_finite_f32(ev.c) || !is_finite_f32(ev.d) || !is_finite_f32(ev.e) {
            return false;
        }
        out.push(ev.a);
        out.push(ev.b);
        out.push(ev.c);
        out.push(ev.d);
        out.push(ev.e);
    }
    for s in state {
        if !is_finite_f32(s) { return false; }
        out.push(s);
    }
    return true;
}

// Flat string list stored as (start, len) pairs into a shared byte pool.
struct StrSpan {
    start: i64,
    len: i64,
}

root struct Catalog {
    revision: i64 = 0,
    text: u8[>..] = [],
    meshes: StrSpan[>..] = [],
    materials: StrSpan[>..] = [],
    sounds: StrSpan[>..] = [],
}

fn catalog_str(cat: const Catalog&, sp: StrSpan) -> const u8[:] {
    return cat.text[sp.start..sp.start + sp.len];
}

fn catalog_push_str(cat: Catalog&, s: const u8[:]) -> StrSpan {
    let st = cat.text.len;
    cat.text.append(s);
    return StrSpan { start: st, len: s.len };
}

fn catalog_read_array(cat: Catalog&, arr_node: const json::Node&, list: StrSpan[>..]&) -> bool {
    if !json_is_arr(arr_node) { return false; }
    var cur .= arr_node.first;
    while cur {
        let s, ok = json::as_string(cur);
        if !ok { return false; }
        list.push(catalog_push_str(cat, s));
        cur .= cur.next;
    }
    return true;
}

fn read_catalog_file(path: const u8[:], cat: Catalog&, err_out: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path, raw) {
        err_out.append("cannot read catalog: ");
        err_out.append(path);
        return false;
    }
    return decode_catalog(raw,cat,err_out);
}

fn decode_catalog(raw: u8[:], cat: Catalog&, err_out: u8[>..]&) -> bool {
    cat.text.clear();
    cat.meshes.clear();
    cat.materials.clear();
    cat.sounds.clear();
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = parse_json(raw, doc, dec);
    if !root {
        err_out.append("invalid catalog JSON: ");
        err_out.append(perr);
        return false;
    }
    if !json_is_obj(root) {
        err_out.append("catalog root must be JSON object");
        return false;
    }
    let m = json::member(root, "meshes");
    if m {
        if !catalog_read_array(cat, m, cat.meshes) {
            err_out.append("catalog.meshes must be an array of strings");
            return false;
        }
    }
    let mat = json::member(root, "materials");
    if mat {
        if !catalog_read_array(cat, mat, cat.materials) {
            err_out.append("catalog.materials must be an array of strings");
            return false;
        }
    }
    let snd = json::member(root, "sounds");
    if snd {
        if !catalog_read_array(cat, snd, cat.sounds) {
            err_out.append("catalog.sounds must be an array of strings");
            return false;
        }
    }
    return true;
}

// Section offsets & counts validated from a render packet.
struct PacketLayout {
    has_diagnostic: bool = false,
    valid: bool,
    schema: i64,
    state_start: i64,
    state_lanes: i64,
    draws_start: i64,
    draws_count: i64,
    solids_start: i64,
    solids_count: i64,
    solids_lanes: i64,
    decals_start: i64,
    decals_count: i64,
    sounds_start: i64,
    sounds_count: i64,
    sprites_start: i64,
    sprites_count: i64,
    insets_start: i64,
    insets_count: i64,
    inset_draws_start: i64,
    inset_draws_count: i64,
    preferences_start: i64,
    preferences_lanes: i64,
    fields_start: i64,
    fields_count: i64,
    fields_lanes: i64,
    ui_start: i64,
    ui_count: i64,
    ui_lanes: i64,
    services_start: i64,
    services_count: i64,
    services_lanes: i64,
    buses_start: i64,
    buses_count: i64,
    voices_start: i64,
    voices_count: i64,
    listener_start: i64,
    panners_start: i64,
    reverb_start: i64,
    synth_start: i64,
    area_start: i64,
    emitters_start: i64,
    emitters_count: i64,
    lights_start: i64,
    lights_count: i64,
    probes_start: i64,
    reflections_start: i64,
    fog_start: i64,
    instances_start: i64,
    instances_count: i64,
    instance_removals_start: i64,
    instance_removals_count: i64,
    bones_start: i64,
    bones_count: i64,
    ribbons_start: i64,
    ribbons_count: i64,
    pbr_decals_start: i64,
    pbr_decals_count: i64,
    cameras_start: i64,
    cameras_count: i64,
    extras_start: i64,
    extras_end: i64,
    extensions_count: i64,
    save_requested: bool,
    load_requested: bool,
    scene_save_requested: bool,
    scene_load_requested: bool,
    checkpoint_requested: bool,
    undo_requested: bool,
    redo_requested: bool,
    exit_requested: bool,
    retained_enabled: bool,
    retained_reset: bool,
    retained_after: i64,
}

fn empty_layout() -> PacketLayout {
    return PacketLayout {
        valid: false, schema: 0,
        state_start: 0, state_lanes: 0,
        draws_start: 0, draws_count: 0,
        solids_start: 0, solids_count: 0, solids_lanes: 0,
        decals_start: 0, decals_count: 0,
        sounds_start: 0, sounds_count: 0,
        sprites_start: 0, sprites_count: 0,
        insets_start: 0, insets_count: 0,
        inset_draws_start: 0, inset_draws_count: 0,
        preferences_start: 0, preferences_lanes: 0,
        fields_start: 0, fields_count: 0, fields_lanes: 0,
        ui_start: 0, ui_count: 0, ui_lanes: 0,
        services_start: 0, services_count: 0, services_lanes: 0,
        buses_start: 0, buses_count: 0,
        voices_start: 0, voices_count: 0,
        listener_start: 0, panners_start: 0, reverb_start: 0, synth_start: 0, area_start: 0,
        emitters_start: 0, emitters_count: 0,
        lights_start: 0, lights_count: 0, probes_start: 0, reflections_start: 0, fog_start: 0,
        instances_start: 0, instances_count: 0,
        instance_removals_start: 0, instance_removals_count: 0,
        bones_start: 0, bones_count: 0,
        ribbons_start: 0, ribbons_count: 0,
        pbr_decals_start: 0, pbr_decals_count: 0,
        cameras_start: 0, cameras_count: 0,
        extras_start: 0, extras_end: 0, extensions_count: 0,
        save_requested: false, load_requested: false,
        scene_save_requested: false, scene_load_requested: false,
        checkpoint_requested: false, undo_requested: false,
        redo_requested: false, exit_requested: false,
        retained_enabled: false, retained_reset: false, retained_after: 0,
    };
}

// All lane values have already passed the packet-wide finiteness check.
// Record bounds include integer flags and catalog indices. Lengths and
// offsets depending on other fields are checked in the section walkers.
fn valid_records(p: const f32[:], first: i64, n: i64, width: i64, bounds: const i64[:], cat: const Catalog&) -> bool {
    for record in n {
        let base = first+record*width;
        for i in bounds.len/2 {
            var limit = bounds[i*2+1];
            if limit == -1 { limit = cat.meshes.len-1; }
            else if limit == -2 { limit = cat.materials.len-1; }
            else if limit == -3 { limit = cat.sounds.len-1; }
            let _,ok = check_count(p,base+bounds[i*2],limit);
            if !ok { return false; }
        }
    }
    return true;
}

fn valid_solid_section(p: const f32[:], first: i64, end: i64, n: i64, cat: const Catalog&) -> bool {
    var at = first;
    for _ in n {
        if at+SOLID_FLOATS > end { return false; }
        let faces,ok = check_count(p,at,MAX_SOLID_FACES);
        at += SOLID_FLOATS;
        if !ok || faces < 4 || at+faces*SOLID_FACE_FLOATS > end ||
           !valid_records(p,at,faces,SOLID_FACE_FLOATS,BOUNDS_SOLID_FACE,cat) { return false; }
        for i in faces {
            let base = at+i*SOLID_FACE_FLOATS;
            if v3_len(v3(p[base],p[base+1],p[base+2])) < 1e-6 { return false; }
        }
        at += faces*SOLID_FACE_FLOATS;
    }
    return at == end;
}

fn valid_ui_section(p: const f32[:], first: i64, end: i64, n: i64, cat: const Catalog&) -> bool {
    var at = first;
    for _ in n {
        if at+UI_NODE_FLOATS > end || !valid_records(p,at,1,UI_NODE_FLOATS,BOUNDS_UI_NODE,cat) { return false; }
        let text = p[at+LANE_UI_NODE_TEXT_LENGTH] as! i64;
        let name = p[at+LANE_UI_NODE_NAME_LENGTH] as! i64;
        let description = p[at+LANE_UI_NODE_DESCRIPTION_LENGTH] as! i64;
        if name+description > text { return false; }
        at += UI_NODE_FLOATS+text;
    }
    return at == end;
}

fn valid_draw_data(p: const f32[:], matrix: i64, params: i64) -> bool {
    if p[params] != 0.0 && p[params] != 4.0 { return false; }
    return invertible_transform(p,matrix);
}

fn invertible_transform(p: const f32[:], matrix: i64) -> bool {
    let a = p[matrix] as f64;
    let b = p[matrix+1] as f64;
    let c = p[matrix+2] as f64;
    let d = p[matrix+4] as f64;
    let e = p[matrix+5] as f64;
    let f = p[matrix+6] as f64;
    let g = p[matrix+8] as f64;
    let h = p[matrix+9] as f64;
    let i = p[matrix+10] as f64;
    return abs_f64(a*(e*i-f*h)-d*(b*i-c*h)+g*(b*f-c*e)) >= 1.0e-12;
}

// A projected box may carry perspective, so the upper three rows alone
// cannot establish whether the inverse exists.
fn invertible_projector(p: const f32[:], at: i64) -> bool {
    let model = mat4_from_f32(p,at);
    let m = model.m;
    let s0 = m[0]*m[5]-m[4]*m[1];
    let s1 = m[0]*m[6]-m[4]*m[2];
    let s2 = m[0]*m[7]-m[4]*m[3];
    let s3 = m[1]*m[6]-m[5]*m[2];
    let s4 = m[1]*m[7]-m[5]*m[3];
    let s5 = m[2]*m[7]-m[6]*m[3];
    let c5 = m[10]*m[15]-m[14]*m[11];
    let c4 = m[9]*m[15]-m[13]*m[11];
    let c3 = m[9]*m[14]-m[13]*m[10];
    let c2 = m[8]*m[15]-m[12]*m[11];
    let c1 = m[8]*m[14]-m[12]*m[10];
    let c0 = m[8]*m[13]-m[12]*m[9];
    return abs_f64(s0*c5-s1*c4+s2*c3+s3*c2-s4*c1+s5*c0) >= 1.0e-12;
}

fn valid_draw_target(p: const f32[:], insets: i64, inset_at: i64, draw_at: i64) -> bool {
    let index,ok = check_count(p,inset_at,p[HDR_INSET_COUNT] as! i64);
    if !ok { return false; }
    var n = p[HDR_DRAW_COUNT] as! i64;
    if index > 0 { n = p[insets+(index-1)*INSET_FLOATS+LANE_INSET_DRAWS] as! i64; }
    let _,valid = check_count(p,draw_at,n-1);
    return valid;
}

fn valid_emitter(p: const f32[:], at: i64) -> bool {
    for lane in [LANE_EMITTER_RATE,LANE_EMITTER_LIFETIME,LANE_EMITTER_RADIUS,LANE_EMITTER_SPREAD,
                 LANE_EMITTER_DRAG,LANE_EMITTER_SIZE_START,LANE_EMITTER_SIZE_END,LANE_EMITTER_SOFT_DEPTH,
                 LANE_EMITTER_LIT,LANE_EMITTER_FLIPBOOK_FPS] {
        if p[at+lane] < 0.0 { return false; }
    }
    for i in 8 { if p[at+LANE_EMITTER_COLOR_START+i] < 0.0 { return false; } }
    return true;
}

// Exposure and grade still travel in the packet when automatic exposure
// or a post effect is disabled. A later pass may use their settings.
fn valid_picture_controls(p: const f32[:], err: u8[>..]&) -> bool {
    if p[HDR_SHADOW_TEXELS] > 0.0 && p[HDR_CASCADE_COUNT] == 0.0 {
        err.append("a sun shadow map size needs at least one cascade"); return false;
    }
    for i in [HDR_FOG_RADIUS,HDR_FOG_DENSITY,HDR_FOG_EDGE,HDR_FOG_DISTANCE,HDR_FOG_SUN,HDR_FOG_AMBIENT] {
        if p[i] < 0.0 {
            err.append("fog's radius, density, edge, distance, sun and ambient must not be negative"); return false;
        }
    }
    if p[HDR_FOG_HEIGHT] <= 0.0 || p[HDR_FOG_NOISE_SCALE] <= 0.0 {
        err.append("fog needs a positive height and noise scale"); return false;
    }
    if abs(p[HDR_FOG_ANISOTROPY]) > 1.0 || p[HDR_FOG_SKY] < 0.0 || p[HDR_FOG_SKY] > 1.0 ||
       p[HDR_FOG_NOISE] < 0.0 || p[HDR_FOG_NOISE] > 1.0 {
        err.append("fog's anisotropy must be within -1..1, its sky and noise within 0..1"); return false;
    }
    for i in 3 {
        if p[HDR_FOG_ALBEDO+i] < 0.0 { err.append("fog's albedo must not be negative"); return false; }
    }
    let light = HDR_LIGHT_DIRECTION;
    if v3_len(v3(p[light],p[light+1],p[light+2])) < 1e-8 {
        err.append("light direction must be nonzero"); return false;
    }
    if abs(p[HDR_ABERRATION]) > 0.25 || abs(p[HDR_ABERRATION+1]) > 0.25 {
        err.append("aberration must be finite and within a screen"); return false;
    }
    if p[HDR_BLUR] < 0.0 || p[HDR_BLUR] > 0.5 {
        err.append("blur must be within 0..0.5"); return false;
    }
    if p[HDR_MOTION_BLUR_STRENGTH] < 0.0 || p[HDR_MOTION_BLUR_STRENGTH] > 4.0 ||
       p[HDR_MOTION_BLUR_MAX_RADIUS] < 0.0 || p[HDR_MOTION_BLUR_MAX_RADIUS] > 0.25 {
        err.append("motion blur strength must be within 0..4 and max_radius within 0..0.25"); return false;
    }
    if p[HDR_GRADE_SHARPNESS] < 0.0 || p[HDR_GRADE_SHARPNESS] > 1.0 ||
       p[HDR_GRADE_GRAIN] < 0.0 || p[HDR_GRADE_GRAIN] > 1.0 ||
       p[HDR_GRADE_FLARE] < 0.0 || p[HDR_GRADE_FLARE] > 2.0 ||
       p[HDR_GRADE_OUTLINE_STRENGTH] < 0.0 || p[HDR_GRADE_OUTLINE_STRENGTH] > 1.0 {
        err.append("grade sharpness/grain/outline_strength/flare must be finite and in range"); return false;
    }
    if p[HDR_DOF_FOCUS_DISTANCE] < 0.0 || p[HDR_DOF_FOCUS_RANGE] < 0.0 ||
       p[HDR_DOF_APERTURE] < 0.0 || p[HDR_DOF_APERTURE] > 1.0 ||
       p[HDR_DOF_MAX_BLUR] < 0.0 || p[HDR_DOF_MAX_BLUR] > 0.1 {
        err.append("depth of field settings must be finite and within range"); return false;
    }
    if abs(p[HDR_EXPOSURE_COMPENSATION]) > 16.0 || p[HDR_EXPOSURE_MIN] < -16.0 ||
       p[HDR_EXPOSURE_MAX] > 16.0 || p[HDR_EXPOSURE_MIN] > p[HDR_EXPOSURE_MAX] {
        err.append("exposure compensation and limits must be finite stops within -16..16, the least no more than the most"); return false;
    }
    if p[HDR_EXPOSURE_BRIGHTEN] < 0.0 || p[HDR_EXPOSURE_BRIGHTEN] > 1000.0 ||
       p[HDR_EXPOSURE_DARKEN] < 0.0 || p[HDR_EXPOSURE_DARKEN] > 1000.0 ||
       p[HDR_EXPOSURE_DT] < 0.0 || p[HDR_EXPOSURE_DT] > 1000000.0 {
        err.append("exposure speeds must be rates of 0..1000 a second, and its time 0 or more"); return false;
    }
    if p[HDR_EXPOSURE_LOW] < 0.0 || p[HDR_EXPOSURE_LOW] >= p[HDR_EXPOSURE_HIGH] ||
       p[HDR_EXPOSURE_HIGH] > 1.0 || p[HDR_EXPOSURE_CENTRE] < 0.0 || p[HDR_EXPOSURE_CENTRE] > 1.0 {
        err.append("exposure percentiles must be within 0..1, the low below the high, and its centre weight within 0..1"); return false;
    }
    let low = p[HDR_EXPOSURE_RANGE_LOW];
    let high = p[HDR_EXPOSURE_RANGE_HIGH];
    if low < -64.0 || high > 64.0 || high <= low || high-low > 32.0 {
        err.append("the exposure histogram's range must run up by at most 32 stops, within -64..64"); return false;
    }
    if p[HDR_EXPOSURE_TARGET] <= 0.0 || p[HDR_EXPOSURE_TARGET] > 10000.0 {
        err.append("the exposure's middle grey must be a positive luminance"); return false;
    }
    if abs(p[HDR_GRADE_TEMPERATURE]) > 1.0 || abs(p[HDR_GRADE_TINT]) > 1.0 ||
       abs(p[HDR_GRADE_EXPOSURE]) > 8.0 || abs(p[HDR_GRADE_VIBRANCE]) > 1.0 ||
       p[HDR_GRADE_CONTRAST] < 0.0 || p[HDR_GRADE_CONTRAST] > 4.0 ||
       p[HDR_GRADE_PIVOT] < 0.0001 || p[HDR_GRADE_PIVOT] > 1000.0 ||
       p[HDR_GRADE_SATURATION] < 0.0 || p[HDR_GRADE_SATURATION] > 4.0 {
        err.append("the grade's white balance, exposure, contrast, pivot, saturation and vibrance must be within their ranges"); return false;
    }
    for i in 3 {
        if abs(p[HDR_GRADE_LIFT+i]) > 0.5 || p[HDR_GRADE_GAMMA+i] < 0.1 || p[HDR_GRADE_GAMMA+i] > 4.0 ||
           p[HDR_GRADE_GAIN+i] < 0.0 || p[HDR_GRADE_GAIN+i] > 8.0 {
            err.append("the grade's lift must be within -0.5..0.5, its gamma within 0.1..4 and its gain within 0..8"); return false;
        }
    }
    for i in HDR_GRADE_LUT_BLEND..HDR_GRADE_VIGNETTE_RADIUS+1 {
        if p[i] < 0.0 || p[i] > 1.0 {
            err.append("the grade's table blend and weight and its vignette must be within 0..1"); return false;
        }
    }
    for i in HDR_CLEAR..HDR_CLEAR+4 {
        if p[i] < 0.0 || p[i] > 1.0 { err.append("clear color must have 0..1 channels"); return false; }
    }
    return true;
}

fn valid_environment(p: const f32[:], probes: i64, reflections: i64, fog: i64, end: i64) -> bool {
    var total: i64 = 1;
    for i in 3 { total *= p[HDR_PROBE_VOLUME_NX+i] as! i64; }
    if total > 0 && p[HDR_PROBE_VOLUME_SPACING] <= 0.0 { return false; }
    if reflections != probes && total*PROBE_FLOATS != reflections-probes { return false; }
    var at = reflections;
    while at < fog {
        for v in p[at+LANE_REFLECTION_PROBE_EXTENT..at+LANE_REFLECTION_PROBE_BLEND+1] {
            if v < 0.0 { return false; }
        }
        if p[at+LANE_REFLECTION_PROBE_FAR] <= 0.0 { return false; }
        at += REFLECTION_PROBE_FLOATS;
    }
    while at < end {
        let _,ok = check_count(p,at+LANE_FOG_VOLUME_SHAPE,1);
        if !ok || p[at+LANE_FOG_VOLUME_FALLOFF] > 1.0 { return false; }
        for v in p[at+LANE_FOG_VOLUME_EXTENT..at+LANE_FOG_VOLUME_DENSITY] { if v <= 0.0 { return false; } }
        for v in p[at+LANE_FOG_VOLUME_DENSITY..at+FOG_VOLUME_FLOATS] { if v < 0.0 { return false; } }
        at += FOG_VOLUME_FLOATS;
    }
    return true;
}

fn valid_lighting(p: const f32[:], first: i64, lights: i64, cascades: i64) -> bool {
    for i in lights {
        let at = first+i*LIGHT_FLOATS;
        if !(p[at+LANE_LIGHT_RADIUS] > 0.0) { return false; }
        for j in LANE_LIGHT_INNER..LANE_LIGHT_OUTER+1 {
            if !(p[at+j] >= -1.0 && p[at+j] <= 1.0) { return false; }
        }
    }
    var previous: f32 = 0.0;
    for i in cascades {
        let at = first+lights*LIGHT_FLOATS+i*CASCADE_FLOATS;
        for j in [1,2,3,4,6,7,8,9,11] { if p[at+j] != 0.0 { return false; } }
        let far = p[at+LANE_CASCADE_FAR];
        if p[at] <= 0.0 || p[at+5] <= 0.0 || p[at+15] != 1.0 ||
           p[at+LANE_CASCADE_TEXEL] <= 0.0 || far <= previous { return false; }
        previous = far;
    }
    return true;
}

fn valid_field_section(p: const f32[:], start: i64, end: i64, count: i64, cat: const Catalog&) -> bool {
    var at = start;
    for _ in count {
        if at+FIELD_FLOATS > end || !valid_records(p,at,1,FIELD_FLOATS,BOUNDS_FIELD,cat) { return false; }
        let cols = p[at+LANE_FIELD_COLUMNS] as! i64;
        let rows = p[at+LANE_FIELD_ROWS] as! i64;
        if cols+(p[at+LANE_FIELD_X] as! i64) > (p[at+LANE_FIELD_WIDTH] as! i64) ||
           rows+(p[at+LANE_FIELD_Z] as! i64) > (p[at+LANE_FIELD_HEIGHT] as! i64) { return false; }
        at += FIELD_FLOATS+cols*rows;
    }
    return at == end;
}

// Validates a render packet against schema and catalog, matching pen_protocol::boundary::decode_raw.
fn validate_render_packet(packet: const f32[:], schema: i64, cat: const Catalog&, err: u8[>..]&) -> PacketLayout {
    var layout = decode_render_packet(packet,schema,cat,err);
    if !layout.valid { layout.has_diagnostic = explain_rejection(packet,schema,cat,err); }
    return layout;
}

fn decode_render_packet(
    packet: const f32[:],
    expected_schema: i64,
    cat: const Catalog&,
    err_out: u8[>..]&,
) -> PacketLayout {
    var lay = empty_layout();
    if packet.len < PACKET_HEADER_FLOATS || packet[HDR_MAGIC] != PACKET_MAGIC || packet[HDR_SCHEMA] != (expected_schema as f32) {
        err_out.append("game returned an invalid frame header or state schema");
        return lay;
    }
    if !all_f32_finite(packet) {
        err_out.append("game returned a nonfinite float32 lane");
        return lay;
    }
    if !valid_records(packet,0,1,PACKET_HEADER_FLOATS,BOUNDS_HEADER,cat) {
        err_out.append("game returned an invalid header count or flag");
        return lay;
    }
    let state_lanes, ok0 = check_count(packet, HDR_STATE_COUNT, MAX_STATE_FLOATS);
    let draws_count, ok1 = check_count(packet, HDR_DRAW_COUNT, MAX_DRAWS);
    let solids_count, ok2 = check_count(packet, HDR_SOLID_COUNT, MAX_SOLIDS);
    let solids_lanes, ok3 = check_count(packet, HDR_SOLID_LANES, MAX_SOLIDS_LANES);
    let decals_count, ok4 = check_count(packet, HDR_DECAL_COUNT, MAX_DECALS);
    let sounds_count, ok5 = check_count(packet, HDR_SOUND_COUNT, MAX_SOUNDS);
    let sprites_count, ok6 = check_count(packet, HDR_SPRITE_COUNT, MAX_SPRITES);
    let insets_count, ok7 = check_count(packet, HDR_INSET_COUNT, MAX_INSETS);
    let inset_draws_count, ok8 = check_count(packet, HDR_INSET_DRAW_COUNT, MAX_DRAWS);
    let preferences_lanes, ok9 = check_count(packet, HDR_PREFERENCE_COUNT, PREFERENCE_FLOATS);
    let fields_count, ok10 = check_count(packet, HDR_FIELD_COUNT, MAX_FIELD_PATCHES);
    let fields_lanes, ok11 = check_count(packet, HDR_FIELD_LANES, MAX_FIELDS_LANES);
    let ui_count, ok12 = check_count(packet, HDR_UI_COUNT, MAX_UI_NODES);
    let ui_lanes, ok13 = check_count(packet, HDR_UI_LANES, MAX_UI_LANES);
    let services_count, ok14 = check_count(packet, HDR_SERVICE_COUNT, MAX_SERVICE_REQUESTS);
    let services_lanes, ok15 = check_count(packet, HDR_SERVICE_LANES, MAX_SERVICES_LANES);
    let buses_count, ok16 = check_count(packet, HDR_BUS_COUNT, MAX_BUSES);
    let voices_count, ok17 = check_count(packet, HDR_VOICE_COUNT, MAX_VOICES);
    let poses_count, ok18 = check_count(packet, HDR_POSE_COUNT, MAX_POSES);
    let emitters_count, ok19 = check_count(packet, HDR_EMITTER_COUNT, MAX_EMITTERS);
    let lights_count, ok20 = check_count(packet, HDR_LIGHT_COUNT, MAX_LIGHTS);
    let cascades_count, ok21 = check_count(packet, HDR_CASCADE_COUNT, MAX_CASCADES);
    let probes_count, ok22 = check_count(packet, HDR_PROBE_COUNT, MAX_PROBES);
    let refl_probes_count, ok23 = check_count(packet, HDR_REFLECTION_PROBE_COUNT, MAX_REFLECTION_PROBES);
    let listener_count, ok24 = check_count(packet, HDR_LISTENER_COUNT, 1);
    let panners_count, ok25 = check_count(packet, HDR_PANNER_COUNT, MAX_PANNERS);
    let instances_count, ok26 = check_count(packet, HDR_INSTANCE_COUNT, MAX_INSTANCES);
    let inst_rem_count, ok27 = check_count(packet, HDR_INSTANCE_REMOVAL_COUNT, MAX_INSTANCE_REMOVALS);
    let fog_vol_count, ok28 = check_count(packet, HDR_FOG_VOLUME_COUNT, MAX_FOG_VOLUMES);
    let bone_count, ok29 = check_count(packet, HDR_BONE_MATRIX_COUNT, MAX_BONE_MATRICES);
    let morph_count, ok30 = check_count(packet, HDR_MORPH_WEIGHT_COUNT, MAX_MORPH_WEIGHTS);
    let motion_count, ok31 = check_count(packet, HDR_MOTION_COUNT, MAX_MOTIONS);
    let ribbon_count, ok32 = check_count(packet, HDR_RIBBON_COUNT, MAX_RIBBONS);
    let haptic_count, ok33 = check_count(packet, HDR_HAPTIC_COUNT, MAX_HAPTICS);
    let reverb_count, ok34 = check_count(packet, HDR_REVERB_ZONE_COUNT, MAX_REVERB_ZONES);
    let synth_count, ok35 = check_count(packet, HDR_SYNTH_COUNT, MAX_SYNTHS);
    let area_count, ok36 = check_count(packet, HDR_AREA_LIGHT_COUNT, MAX_AREA_LIGHTS);
    let pbr_decal_count, ok37 = check_count(packet, HDR_PBR_DECAL_COUNT, MAX_PBR_DECALS);
    let cam_target_count, ok38 = check_count(packet, HDR_CAMERA_TARGET_COUNT, MAX_CAMERA_TARGETS);
    let video_count, ok39 = check_count(packet, HDR_VIDEO_STREAM_COUNT, MAX_VIDEO_STREAMS);
    if !ok0 || !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || !ok7 || !ok8 || !ok9 ||
       !ok10 || !ok11 || !ok12 || !ok13 || !ok14 || !ok15 || !ok16 || !ok17 || !ok18 || !ok19 ||
       !ok20 || !ok21 || !ok22 || !ok23 || !ok24 || !ok25 || !ok26 || !ok27 || !ok28 || !ok29 ||
       !ok30 || !ok31 || !ok32 || !ok33 || !ok34 || !ok35 || !ok36 || !ok37 || !ok38 || !ok39 {
        err_out.append("game returned an invalid frame section count");
        return lay;
    }

    let state_start = PACKET_HEADER_FLOATS;
    let draws_start = state_start + state_lanes;
    let solids_start = draws_start + draws_count * DRAW_FLOATS;
    let decals_start = solids_start + solids_lanes;
    let sounds_start = decals_start + decals_count * DECAL_FLOATS;
    let sprites_start = sounds_start + sounds_count * SOUND_FLOATS;
    let insets_start = sprites_start + sprites_count * SPRITE_FLOATS;
    let inset_draws_start = insets_start + insets_count * INSET_FLOATS;
    let preferences_start = inset_draws_start + inset_draws_count * DRAW_FLOATS;
    let fields_start = preferences_start + preferences_lanes;
    let ui_start = fields_start + fields_lanes;
    let services_start = ui_start + ui_lanes;
    let buses_start = services_start + services_lanes;
    let voices_start = buses_start + buses_count * BUS_FLOATS;
    let poses_start = voices_start + voices_count * VOICE_FLOATS;
    let emitters_start = poses_start + poses_count * POSE_FLOATS;
    let lights_start = emitters_start + emitters_count * EMITTER_FLOATS;
    let cascades_start = lights_start + lights_count * LIGHT_FLOATS;
    let probes_start = cascades_start + cascades_count * CASCADE_FLOATS;
    let refl_probes_start = probes_start + probes_count * PROBE_FLOATS;
    let fog_vol_start = refl_probes_start + refl_probes_count * REFLECTION_PROBE_FLOATS;
    let listener_start = fog_vol_start + fog_vol_count * FOG_VOLUME_FLOATS;
    let panners_start = listener_start + listener_count * LISTENER_FLOATS;
    let instances_start = panners_start + panners_count * PANNER_FLOATS;
    let inst_rem_start = instances_start + instances_count * INSTANCE_FLOATS;
    let bone_start = inst_rem_start + inst_rem_count * INSTANCE_REMOVAL_FLOATS;
    let morph_start = bone_start + bone_count * BONE_MATRIX_FLOATS;
    let motion_start = morph_start + morph_count * MORPH_WEIGHT_FLOATS;
    let ribbon_start = motion_start + motion_count * MOTION_FLOATS;
    let haptic_start = ribbon_start + ribbon_count * RIBBON_FLOATS;
    let reverb_start = haptic_start + haptic_count * HAPTIC_FLOATS;
    let synth_start = reverb_start + reverb_count * REVERB_ZONE_FLOATS;
    let area_start = synth_start + synth_count * SYNTH_VOICE_FLOATS;
    let pbr_decal_start = area_start + area_count * AREA_LIGHT_FLOATS;
    let cam_target_start = pbr_decal_start + pbr_decal_count * PBR_DECAL_FLOATS;
    let video_start = cam_target_start + cam_target_count * CAMERA_TARGET_FLOATS;
    let extras_start = video_start + video_count * VIDEO_STREAM_FLOATS;

    if packet.len < extras_start {
        err_out.append("game returned a truncated frame packet");
        return lay;
    }

    if !valid_records(packet,draws_start,draws_count,DRAW_FLOATS,BOUNDS_DRAW,cat) ||
       !valid_records(packet,insets_start,insets_count,INSET_FLOATS,BOUNDS_INSET,cat) ||
       !valid_records(packet,inset_draws_start,inset_draws_count,DRAW_FLOATS,BOUNDS_DRAW,cat) {
        err_out.append("invalid draw, inset or catalog reference"); return lay;
    }
    if !valid_records(packet,decals_start,decals_count,DECAL_FLOATS,BOUNDS_DECAL,cat) ||
       !valid_records(packet,sprites_start,sprites_count,SPRITE_FLOATS,BOUNDS_SPRITE,cat) ||
       !valid_records(packet,emitters_start,emitters_count,EMITTER_FLOATS,BOUNDS_EMITTER,cat) ||
       !valid_records(packet,ribbon_start,ribbon_count,RIBBON_FLOATS,BOUNDS_RIBBON,cat) ||
       !valid_records(packet,pbr_decal_start,pbr_decal_count,PBR_DECAL_FLOATS,BOUNDS_PBR_DECAL,cat) {
        err_out.append("invalid decal, sprite or effect"); return lay;
    }
    for i in area_count {
        let at = area_start+i*AREA_LIGHT_FLOATS;
        if packet[at+LANE_AREA_LIGHT_INTENSITY] < 0.0 || packet[at+LANE_AREA_LIGHT_WIDTH] < 0.0 ||
           packet[at+LANE_AREA_LIGHT_HEIGHT] < 0.0 || packet[at+LANE_AREA_LIGHT_RANGE] < 0.0 {
            err_out.append("negative area light intensity, extent or range"); return lay;
        }
    }
    for i in decals_count {
        let at = decals_start+i*DECAL_FLOATS;
        let opacity = packet[at+LANE_DECAL_OPACITY];
        if opacity < 0.0 || opacity > 1.0 || !invertible_transform(packet,at+LANE_DECAL_TRANSFORM) {
            err_out.append("invalid decal transform or opacity"); return lay;
        }
    }
    for i in pbr_decal_count {
        if !invertible_projector(packet,pbr_decal_start+i*PBR_DECAL_FLOATS+LANE_PBR_DECAL_TRANSFORM) {
            err_out.append("invalid PBR decal transform"); return lay;
        }
    }
    if !valid_records(packet,sounds_start,sounds_count,SOUND_FLOATS,BOUNDS_SOUND,cat) ||
       !valid_records(packet,buses_start,buses_count,BUS_FLOATS,BOUNDS_BUS,cat) ||
       !valid_records(packet,voices_start,voices_count,VOICE_FLOATS,BOUNDS_VOICE,cat) ||
       !valid_records(packet,panners_start,panners_count,PANNER_FLOATS,BOUNDS_PANNER,cat) ||
       !valid_records(packet,synth_start,synth_count,SYNTH_VOICE_FLOATS,BOUNDS_SYNTH_VOICE,cat) ||
       !valid_records(packet,reverb_start,reverb_count,REVERB_ZONE_FLOATS,BOUNDS_REVERB_ZONE,cat) {
        err_out.append("invalid sound, bus or voice"); return lay;
    }
    if !valid_records(packet,lights_start,lights_count,LIGHT_FLOATS,BOUNDS_LIGHT,cat) ||
       !valid_records(packet,area_start,area_count,AREA_LIGHT_FLOATS,BOUNDS_AREA_LIGHT,cat) ||
       !valid_records(packet,refl_probes_start,refl_probes_count,REFLECTION_PROBE_FLOATS,BOUNDS_REFLECTION_PROBE,cat) ||
       !valid_records(packet,fog_vol_start,fog_vol_count,FOG_VOLUME_FLOATS,BOUNDS_FOG_VOLUME,cat) {
        err_out.append("invalid light or volume"); return lay;
    }
    if !valid_records(packet,cam_target_start,cam_target_count,CAMERA_TARGET_FLOATS,BOUNDS_CAMERA_TARGET,cat) ||
       !valid_records(packet,video_start,video_count,VIDEO_STREAM_FLOATS,BOUNDS_VIDEO_STREAM,cat) ||
       !valid_records(packet,haptic_start,haptic_count,HAPTIC_FLOATS,BOUNDS_HAPTIC,cat) {
        err_out.append("invalid camera, video or haptic request"); return lay;
    }
    for i in cam_target_count {
        let c = cam_target_start+i*CAMERA_TARGET_FLOATS;
        if packet[c+LANE_CAMERA_TARGET_SPLIT_SCREEN] == 0.0 { continue; }
        let x = packet[c+LANE_CAMERA_TARGET_VIEWPORT_X];
        let y = packet[c+LANE_CAMERA_TARGET_VIEWPORT_Y];
        let w = packet[c+LANE_CAMERA_TARGET_VIEWPORT_W];
        let h = packet[c+LANE_CAMERA_TARGET_VIEWPORT_H];
        if x < 0.0 || x > 1.0 || y < 0.0 || y > 1.0 || w <= 0.0 || h <= 0.0 ||
           x+w > 1.0001 || y+h > 1.0001 {
            err_out.append("split-screen camera target viewport must lie within [0, 1] with positive size");
            return lay;
        }
    }
    for i in video_count {
        let v = video_start+i*VIDEO_STREAM_FLOATS;
        if packet[v+LANE_VIDEO_STREAM_TIME] < 0.0 || packet[v+LANE_VIDEO_STREAM_SPEED] < 0.0 {
            err_out.append("video stream time and speed must be non-negative");
            return lay;
        }
    }
    if !valid_records(packet,instances_start,instances_count,INSTANCE_FLOATS,BOUNDS_INSTANCE,cat) {
        err_out.append("invalid retained identity, order or asset reference"); return lay;
    }
    if !valid_records(packet,inst_rem_start,inst_rem_count,INSTANCE_REMOVAL_FLOATS,BOUNDS_INSTANCE_REMOVAL,cat) {
        err_out.append("invalid retained removal identity"); return lay;
    }
    if !valid_picture_controls(packet,err_out) { return lay; }
    if !valid_solid_section(packet,solids_start,decals_start,solids_count,cat) {
        err_out.append("solid faces need a plane and a material"); return lay;
    }
    if !valid_ui_section(packet,ui_start,services_start,ui_count,cat) {
        err_out.append("game returned invalid interface nodes"); return lay;
    }
    for i in emitters_count {
        if !valid_emitter(packet,emitters_start+i*EMITTER_FLOATS) {
            err_out.append("game returned invalid emitter parameters"); return lay;
        }
    }
    for i in ribbon_count {
        let start = ribbon_start+i*RIBBON_FLOATS;
        for lane in LANE_RIBBON_WIDTH..RIBBON_FLOATS {
            if packet[start+lane] < 0.0 { err_out.append("game returned invalid ribbon point"); return lay; }
        }
    }
    if !valid_environment(packet,probes_start,refl_probes_start,fog_vol_start,listener_start) {
        err_out.append("game returned invalid sky, probes or fog");
        return lay;
    }
    if !valid_lighting(packet,lights_start,lights_count,cascades_count) {
        err_out.append("game returned invalid lights or shadow maps");
        return lay;
    }
    if !valid_field_section(packet,fields_start,ui_start,fields_count,cat) {
        err_out.append("game returned an invalid field patch");
        return lay;
    }
    if !valid_service_section(packet, services_start, buses_start, services_count, cat) {
        err_out.append("game returned an invalid service section");
        return lay;
    }
    var inset_total: i64 = 0;
    for i in insets_count {
        inset_total += packet[insets_start+i*INSET_FLOATS+LANE_INSET_DRAWS] as! i64;
    }
    if inset_total != inset_draws_count {
        err_out.append("game returned inset draws that do not match");
        return lay;
    }
    var extras_lanes: i64 = 0;
    for i in draws_count+inset_draws_count {
        let base = if i < draws_count { draws_start+i*DRAW_FLOATS }
                   else { inset_draws_start+(i-draws_count)*DRAW_FLOATS };
        let n = packet[base+LANE_DRAW_PARAMETERS];
        if n != 0.0 && n != 4.0 {
            err_out.append("draw parameters must contain zero or four lanes"); return lay;
        }
        // Only main-scene draws require a world normal matrix here.
        if i < draws_count && !invertible_transform(packet,base+LANE_DRAW_TRANSFORM) {
            err_out.append("draw transform must be invertible"); return lay;
        }
        extras_lanes += 4*(packet[base+LANE_DRAW_EXTRA] as! i64);
    }
    for i in instances_count {
        let base = instances_start+i*INSTANCE_FLOATS;
        if !valid_draw_data(packet,base+LANE_INSTANCE_TRANSFORM,base+LANE_INSTANCE_PARAMETERS) {
            err_out.append("invalid retained transform or parameters");
            return lay;
        }
    }
    for i in poses_count {
        let at = poses_start+i*POSE_FLOATS;
        let _,clip_ok = check_count(packet,at+LANE_POSE_CLIP,65535);
        if !clip_ok || !valid_draw_target(packet,insets_start,at+LANE_POSE_INSET,at+LANE_POSE_DRAW) ||
           packet[at+LANE_POSE_WEIGHT] < 0.0 {
            err_out.append("invalid pose or pose target"); return lay;
        }
    }
    for i in bone_count {
        let at = bone_start+i*BONE_MATRIX_FLOATS;
        let _,ok = check_count(packet,at+LANE_BONE_MATRIX_JOINT,1023);
        if !ok || !valid_draw_target(packet,insets_start,at+LANE_BONE_MATRIX_INSET,at+LANE_BONE_MATRIX_DRAW) {
            err_out.append("invalid bone matrix or joint target"); return lay;
        }
    }
    for i in morph_count {
        let at = morph_start+i*MORPH_WEIGHT_FLOATS;
        let _,ok = check_count(packet,at+LANE_MORPH_WEIGHT_TARGET,255);
        if !ok || !valid_draw_target(packet,insets_start,at+LANE_MORPH_WEIGHT_INSET,at+LANE_MORPH_WEIGHT_DRAW) {
            err_out.append("invalid morph weight or target"); return lay;
        }
    }
    for i in motion_count {
        let at = motion_start+i*MOTION_FLOATS;
        let _,ok = check_count(packet,at+LANE_MOTION_DRAW,draws_count-1);
        if !ok {
            err_out.append("invalid motion matrix or draw target"); return lay;
        }
    }

    let extras_end = extras_start + extras_lanes;
    if packet.len < extras_end {
        err_out.append("game returned truncated draw extras");
        return lay;
    }
    var extensions_end = extras_end;
    var ext_count: i64 = 0;
    var seen_origin = false;
    if packet.len > extensions_end {
        if packet.len < extensions_end + 2 || packet[extensions_end] != EXTENSIONS_MARKER {
            err_out.append("game returned trailing non-extension lanes");
            return lay;
        }
        let cnt, cok = check_count(packet, extensions_end + 1, MAX_EXTENSIONS);
        if !cok {
            err_out.append("invalid extension count");
            return lay;
        }
        extensions_end += 2;
        for _ in cnt {
            if packet.len < extensions_end + 2 {
                err_out.append("truncated extension header");
                return lay;
            }
            let tag, tok = check_count(packet, extensions_end, MAX_EXTENSION_TAG);
            let ln, lok = check_count(packet, extensions_end + 1, MAX_EXTENSION_LANES);
            if !tok || !lok || packet.len < extensions_end + 2 + ln {
                err_out.append("invalid extension section");
                return lay;
            }
            if tag == PROVENANCE_TAG {
                if seen_origin { err_out.append("duplicate development provenance"); return lay; }
                var ignored: u8[>..] = [];
                if !read_packet_origin(packet[extensions_end+2..extensions_end+2+ln],extras_end,-1,ignored) {
                    err_out.append("invalid development provenance");
                    return lay;
                }
                seen_origin = true;
            } else {
                ext_count += 1;
            }
            extensions_end += 2 + ln;
        }
    }
    if packet.len != extensions_end {
        err_out.append("game returned oversized frame packet");
        return lay;
    }

    lay.valid = true;
    lay.schema = expected_schema;
    lay.state_start = state_start;
    lay.state_lanes = state_lanes;
    lay.draws_start = draws_start;
    lay.draws_count = draws_count;
    lay.solids_start = solids_start;
    lay.solids_count = solids_count;
    lay.solids_lanes = solids_lanes;
    lay.decals_start = decals_start;
    lay.decals_count = decals_count;
    lay.sounds_start = sounds_start;
    lay.sounds_count = sounds_count;
    lay.sprites_start = sprites_start;
    lay.sprites_count = sprites_count;
    lay.insets_start = insets_start;
    lay.insets_count = insets_count;
    lay.inset_draws_start = inset_draws_start;
    lay.inset_draws_count = inset_draws_count;
    lay.preferences_start = preferences_start;
    lay.preferences_lanes = preferences_lanes;
    lay.fields_start = fields_start;
    lay.fields_count = fields_count;
    lay.fields_lanes = fields_lanes;
    lay.ui_start = ui_start;
    lay.ui_count = ui_count;
    lay.ui_lanes = ui_lanes;
    lay.services_start = services_start;
    lay.services_count = services_count;
    lay.services_lanes = services_lanes;
    lay.buses_start = buses_start;
    lay.buses_count = buses_count;
    lay.voices_start = voices_start;
    lay.voices_count = voices_count;
    lay.listener_start = listener_start;
    lay.panners_start = panners_start;
    lay.reverb_start = reverb_start;
    lay.synth_start = synth_start;
    lay.area_start = area_start;
    lay.emitters_start = emitters_start;
    lay.emitters_count = emitters_count;
    lay.lights_start = lights_start;
    lay.lights_count = lights_count;
    lay.probes_start = probes_start;
    lay.reflections_start = refl_probes_start;
    lay.fog_start = fog_vol_start;
    lay.instances_start = instances_start;
    lay.instances_count = instances_count;
    lay.instance_removals_start = inst_rem_start;
    lay.instance_removals_count = inst_rem_count;
    lay.bones_start = bone_start;
    lay.bones_count = bone_count;
    lay.ribbons_start = ribbon_start;
    lay.ribbons_count = ribbon_count;
    lay.pbr_decals_start = pbr_decal_start;
    lay.pbr_decals_count = pbr_decal_count;
    lay.cameras_start = cam_target_start;
    lay.cameras_count = cam_target_count;
    lay.extras_start = extras_start;
    lay.extras_end = extras_end;
    lay.extensions_count = ext_count;
    lay.save_requested = packet[HDR_SAVE_REQUESTED] == 1.0;
    lay.load_requested = packet[HDR_LOAD_REQUESTED] == 1.0;
    lay.scene_save_requested = packet[HDR_SCENE_SAVE_REQUESTED] == 1.0;
    lay.scene_load_requested = packet[HDR_SCENE_LOAD_REQUESTED] == 1.0;
    lay.checkpoint_requested = packet[HDR_CHECKPOINT_REQUESTED] == 1.0;
    lay.undo_requested = packet[HDR_UNDO_REQUESTED] == 1.0;
    lay.redo_requested = packet[HDR_REDO_REQUESTED] == 1.0;
    lay.exit_requested = packet[HDR_EXIT_REQUESTED] == 1.0;
    lay.retained_enabled = packet[HDR_RETAINED_ENABLED] == 1.0;
    lay.retained_reset = packet[HDR_RETAINED_RESET] == 1.0;
    lay.retained_after = packet[HDR_RETAINED_AFTER] as! i64;
    return lay;
}

// Canonical FNV-1a hash of a render packet, stripping ephemeral service::KERNEL
// requests and normalizing exposure.cut to 0.0 (bit-exact with pen-protocol).
fn hash_canonical_render_packet(packet: const f32[:]) -> u64 {
    var h = fnv1a_init();
    if packet.len >= PACKET_HEADER_FLOATS && packet[HDR_MAGIC] == PACKET_MAGIC {
        let sc, ok_sc = whole_nonneg(packet[HDR_SERVICE_COUNT]);
        let sl, ok_sl = whole_nonneg(packet[HDR_SERVICE_LANES]);
        if ok_sc && ok_sl && sc > 0 && sl > 0 {
            let s0, k0 = whole_nonneg(packet[HDR_STATE_COUNT]);
            let s1, k1 = whole_nonneg(packet[HDR_DRAW_COUNT]);
            let s2, k2 = whole_nonneg(packet[HDR_SOLID_LANES]);
            let s3, k3 = whole_nonneg(packet[HDR_DECAL_COUNT]);
            let s4, k4 = whole_nonneg(packet[HDR_SOUND_COUNT]);
            let s5, k5 = whole_nonneg(packet[HDR_SPRITE_COUNT]);
            let s6, k6 = whole_nonneg(packet[HDR_INSET_COUNT]);
            let s7, k7 = whole_nonneg(packet[HDR_INSET_DRAW_COUNT]);
            let s8, k8 = whole_nonneg(packet[HDR_PREFERENCE_COUNT]);
            let s9, k9 = whole_nonneg(packet[HDR_FIELD_LANES]);
            let s10, k10 = whole_nonneg(packet[HDR_UI_LANES]);
            if k0 && k1 && k2 && k3 && k4 && k5 && k6 && k7 && k8 && k9 && k10 {
                let svc_start = PACKET_HEADER_FLOATS + s0 + s1 * DRAW_FLOATS + s2 +
                    s3 * DECAL_FLOATS + s4 * SOUND_FLOATS + s5 * SPRITE_FLOATS +
                    s6 * INSET_FLOATS + s7 * DRAW_FLOATS + s8 + s9 + s10;
                let svc_end = svc_start + sl;
                if svc_end <= packet.len {
                    var cursor = svc_start;
                    var kept_count: i64 = 0;
                    var kept_lanes: i64 = 0;
                    var has_kernel = false;
                    var valid = true;
                    for _ in sc {
                        if cursor + SERVICE_REQUEST_FLOATS > svc_end {
                            valid = false;
                            break;
                        }
                        let code, ck = whole_nonneg(packet[cursor + LANE_SERVICE_REQUEST_SERVICE]);
                        let vc, vk = whole_nonneg(packet[cursor + LANE_SERVICE_REQUEST_VALUE_COUNT]);
                        if !ck || !vk { valid = false; break; }
                        let end = cursor + SERVICE_REQUEST_FLOATS + vc;
                        if end > svc_end { valid = false; break; }
                        if code == SERVICE_KERNEL {
                            has_kernel = true;
                        } else {
                            kept_count += 1;
                            kept_lanes += end - cursor;
                        }
                        cursor = end;
                    }
                    if valid && cursor == svc_end && has_kernel {
                        for i in svc_start {
                            var lane = packet[i];
                            if i == HDR_SERVICE_COUNT { lane = kept_count as f32; }
                            else if i == HDR_SERVICE_LANES { lane = kept_lanes as f32; }
                            else if i == HDR_EXPOSURE_CUT { lane = 0.0; }
                            h = fnv1a_lane(h, lane);
                        }
                        var c2 = svc_start;
                        for _ in sc {
                            let code, _ = whole_nonneg(packet[c2 + LANE_SERVICE_REQUEST_SERVICE]);
                            let vc, _ = whole_nonneg(packet[c2 + LANE_SERVICE_REQUEST_VALUE_COUNT]);
                            let end = c2 + SERVICE_REQUEST_FLOATS + vc;
                            if code != SERVICE_KERNEL {
                                for j in c2..end {
                                    h = fnv1a_lane(h, packet[j]);
                                }
                            }
                            c2 = end;
                        }
                        for i in svc_end..packet.len {
                            h = fnv1a_lane(h, packet[i]);
                        }
                        return h;
                    }
                }
            }
        }
    }
    for i in packet.len {
        var lane = packet[i];
        if i == HDR_EXPOSURE_CUT && packet.len >= PACKET_HEADER_FLOATS && packet[HDR_MAGIC] == PACKET_MAGIC {
            lane = 0.0;
        }
        h = fnv1a_lane(h, lane);
    }
    return h;
}

// =========================================================================
// Service request extraction, answer encoding & UTF-8 <-> codepoints
// =========================================================================

struct ServiceReqEntry {
    request_id: u32,
    service: i64,
    operation: i64,
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    vals_start: i64,
    vals_len: i64,
}

// A request only stores offsets into the host's copied render packet.
// Validate the entire section before any request can have side effects.
fn valid_service_section(p: const f32[:], start: i64, end: i64, count: i64, cat: const Catalog&) -> bool {
    var at = start;
    for _ in count {
        if at+SERVICE_REQUEST_FLOATS > end ||
           !valid_records(p,at,1,SERVICE_REQUEST_FLOATS,BOUNDS_SERVICE_REQUEST,cat) { return false; }
        at += SERVICE_REQUEST_FLOATS+(p[at+LANE_SERVICE_REQUEST_VALUE_COUNT] as! i64);
    }
    return at == end;
}

fn service_request(packet: const f32[:], cur: i64) -> ServiceReqEntry {
    return ServiceReqEntry {
        request_id: packet[cur + LANE_SERVICE_REQUEST_REQUEST] as! u32,
        service: packet[cur + LANE_SERVICE_REQUEST_SERVICE] as i64,
        operation: packet[cur + LANE_SERVICE_REQUEST_OPERATION] as i64,
        a: packet[cur + LANE_SERVICE_REQUEST_A], b: packet[cur + LANE_SERVICE_REQUEST_B],
        c: packet[cur + LANE_SERVICE_REQUEST_C], d: packet[cur + LANE_SERVICE_REQUEST_D],
        vals_start: cur + SERVICE_REQUEST_FLOATS,
        vals_len: packet[cur + LANE_SERVICE_REQUEST_VALUE_COUNT] as i64,
    };
}

fn utf8_to_codepoints(s: const u8[:], out: f32[>..]&) {
    var i: i64 = 0;
    while i < s.len {
        let b0 = s[i] as u32;
        var cp: u32 = 0xFFFD;
        if b0 < 0x80 {
            cp = b0;
            i += 1;
        } else if (b0 & 0xE0) == 0xC0 && i + 1 < s.len {
            let b1 = s[i + 1] as u32;
            cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F);
            i += 2;
        } else if (b0 & 0xF0) == 0xE0 && i + 2 < s.len {
            let b1 = s[i + 1] as u32;
            let b2 = s[i + 2] as u32;
            cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F);
            i += 3;
        } else if (b0 & 0xF8) == 0xF0 && i + 3 < s.len {
            let b1 = s[i + 1] as u32;
            let b2 = s[i + 2] as u32;
            let b3 = s[i + 3] as u32;
            cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F);
            i += 4;
        } else {
            i += 1;
        }
        out.push(cp as f32);
    }
}

fn push_utf8_cp(out: u8[>..]&, cp: u32) {
    if cp < 0x80 {
        out.push(cp as! u8);
    } else if cp < 0x800 {
        out.push((0xC0 | (cp >> 6)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    } else if cp < 0x10000 {
        out.push((0xE0 | (cp >> 12)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    } else if cp <= 0x10FFFF {
        out.push((0xF0 | (cp >> 18)) as! u8);
        out.push((0x80 | ((cp >> 12) & 0x3F)) as! u8);
        out.push((0x80 | ((cp >> 6) & 0x3F)) as! u8);
        out.push((0x80 | (cp & 0x3F)) as! u8);
    } else {
        out.push(0xEF); out.push(0xBF); out.push(0xBD);
    }
}

fn codepoints_to_utf8(vals: const f32[:], out: u8[>..]&) {
    for v in vals {
        let w, ok = whole_nonneg(v);
        if ok && w <= 0x10FFFF && !(w >= 0xD800 && w <= 0xDFFF) {
            push_utf8_cp(out, w as! u32);
        } else {
            push_utf8_cp(out, 0xFFFD);
        }
    }
}

// Appends ServiceAnswer + ServiceData events (3 lanes each, matching pen_runtime::services::Answer::push_events).
fn push_service_answer_events(
    req_id: u32,
    status: i64,
    value: f32,
    vals: const f32[:],
    out: EventRecord[>..]&,
) {
    var n = vals.len;
    if n > MAX_SERVICE_DATA { n = MAX_SERVICE_DATA; }
    let fv = if is_finite_f32(value) { value } else { 0.0 };
    out.push(ev_make(EV_SERVICE_ANSWER, status as f32, req_id as f32, fv, n as f32));
    var i: i64 = 0;
    while i < n {
        let v0 = if is_finite_f32(vals[i]) { vals[i] } else { 0.0 };
        let v1 = if i + 1 < n && is_finite_f32(vals[i + 1]) { vals[i + 1] } else { 0.0 };
        let v2 = if i + 2 < n && is_finite_f32(vals[i + 2]) { vals[i + 2] } else { 0.0 };
        out.push(ev_make(EV_SERVICE_DATA, req_id as f32, v0, v1, v2));
        i += 3;
    }
}

// Splices extra events right after the existing events block of an encoded input packet.
fn splice_input_events(input: f32[>..]&, extra: const EventRecord[:]) {
    if extra.len == 0 || input.len < FRAME_HEADER_FLOATS { return; }
    let base_count, ok = whole_nonneg(input[3]);
    if !ok { return; }
    let ev_end = FRAME_HEADER_FLOATS + base_count * EVENT_FLOATS;
    if ev_end > input.len { return; }
    var tail: f32[>..] = [];
    for i in ev_end..input.len {
        tail.push(input[i]);
    }
    input.resize(ev_end, 0.0);
    for ev in extra {
        input.push(ev.a);
        input.push(ev.b);
        input.push(ev.c);
        input.push(ev.d);
        input.push(ev.e);
    }
    for v in tail {
        input.push(v);
    }
    input[3] = (base_count + extra.len) as f32;
}

// Strips `strip` trailing events from an encoded input packet (Law #6: live-only CAP).
fn strip_trailing_input_events(input: f32[>..]&, strip: i64) {
    if strip <= 0 || input.len < FRAME_HEADER_FLOATS { return; }
    let count, ok = whole_nonneg(input[3]);
    if !ok || count < strip { return; }
    let ev_end = FRAME_HEADER_FLOATS + count * EVENT_FLOATS;
    let keep_end = ev_end - strip * EVENT_FLOATS;
    if ev_end > input.len { return; }
    var tail: f32[>..] = [];
    for i in ev_end..input.len {
        tail.push(input[i]);
    }
    input.resize(keep_end, 0.0);
    for v in tail {
        input.push(v);
    }
    input[3] = (count - strip) as f32;
}
