// Pen Session Protocol v2 & Packet Codec (matching protocol/schema.json and pen-protocol).
import std;
import os;
import json;
import binary;
import math_ext;
import sha256;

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

// Render packet magic & layout constants (protocol/schema.json).
const PACKET_MAGIC: f32 = 4670534.0;      // 0x474446
const EXTENSIONS_MARKER: f32 = 5260632.0; // 0x504558
const PROVENANCE_TAG: i64 = 0;

const PACKET_HEADER_FLOATS: i64 = 266;
const FRAME_HEADER_FLOATS: i64 = 5;
const EVENT_FLOATS: i64 = 5;

const DRAW_FLOATS: i64 = 24;
const SOLID_FLOATS: i64 = 1;
const SOLID_FACE_FLOATS: i64 = 5;
const DECAL_FLOATS: i64 = 18;
const SOUND_FLOATS: i64 = 7;
const SPRITE_FLOATS: i64 = 17;
const INSET_FLOATS: i64 = 48;
const PREFERENCE_FLOATS: i64 = 256;
const FIELD_FLOATS: i64 = 7;
const UI_NODE_FLOATS: i64 = 24;
const SERVICE_REQUEST_FLOATS: i64 = 8;
const BUS_FLOATS: i64 = 10;
const VOICE_FLOATS: i64 = 12;
const POSE_FLOATS: i64 = 5;
const EMITTER_FLOATS: i64 = 47;
const LIGHT_FLOATS: i64 = 14;
const CASCADE_FLOATS: i64 = 18;
const PROBE_FLOATS: i64 = 28;
const REFLECTION_PROBE_FLOATS: i64 = 21;
const FOG_VOLUME_FLOATS: i64 = 15;
const LISTENER_FLOATS: i64 = 12;
const PANNER_FLOATS: i64 = 22;
const INSTANCE_FLOATS: i64 = 26;
const INSTANCE_REMOVAL_FLOATS: i64 = 2;
const BONE_MATRIX_FLOATS: i64 = 19;
const MORPH_WEIGHT_FLOATS: i64 = 4;
const MOTION_FLOATS: i64 = 17;
const RIBBON_FLOATS: i64 = 12;
const HAPTIC_FLOATS: i64 = 4;
const REVERB_ZONE_FLOATS: i64 = 12;
const SYNTH_VOICE_FLOATS: i64 = 16;
const AREA_LIGHT_FLOATS: i64 = 19;
const PBR_DECAL_FLOATS: i64 = 26;
const CAMERA_TARGET_FLOATS: i64 = 40;
const VIDEO_STREAM_FLOATS: i64 = 5;

const MAX_STATE_FLOATS: i64 = 16777215;
const MAX_EVENTS: i64 = 100000;
const MAX_DRAWS: i64 = 100000;
const MAX_SOLIDS: i64 = 100000;
const MAX_DECALS: i64 = 4096;
const MAX_SOUNDS: i64 = 256;
const MAX_SPRITES: i64 = 65536;
const MAX_INSETS: i64 = 64;
const MAX_FIELD_PATCHES: i64 = 4096;
const MAX_DRAW_EXTRA: i64 = 32;
const MAX_UI_NODES: i64 = 4096;
const MAX_SERVICE_REQUESTS: i64 = 256;
const MAX_BUSES: i64 = 16;
const MAX_VOICES: i64 = 256;
const MAX_POSES: i64 = 65536;
const MAX_EMITTERS: i64 = 1024;
const MAX_LIGHTS: i64 = 4096;
const MAX_CASCADES: i64 = 4;
const MAX_PROBES: i64 = 16384;
const MAX_REFLECTION_PROBES: i64 = 64;
const MAX_FOG_VOLUMES: i64 = 32;
const MAX_PANNERS: i64 = 512;
const MAX_INSTANCES: i64 = 100000;
const MAX_INSTANCE_REMOVALS: i64 = 100000;
const MAX_BONE_MATRICES: i64 = 65536;
const MAX_MORPH_WEIGHTS: i64 = 65536;
const MAX_MOTIONS: i64 = 100000;
const MAX_RIBBONS: i64 = 65536;
const MAX_HAPTICS: i64 = 32;
const MAX_REVERB_ZONES: i64 = 32;
const MAX_SYNTHS: i64 = 64;
const MAX_AREA_LIGHTS: i64 = 64;
const MAX_PBR_DECALS: i64 = 1024;
const MAX_CAMERA_TARGETS: i64 = 8;
const MAX_VIDEO_STREAMS: i64 = 16;
const MAX_EXTENSIONS: i64 = 64;
const MAX_EXTENSION_TAG: i64 = 65535;
const MAX_EXTENSION_LANES: i64 = 1048576;
const MAX_SERVICE_DATA: i64 = 16384;
const MAX_ACTIONS: i64 = 256;
const MAX_ACTION_BINDINGS: i64 = 8;
const ENGINE_PREFERENCES: i64 = 64;

// Service codes
const SERVICE_STEAM: i64 = 0;
const SERVICE_CLIPBOARD: i64 = 1;
const SERVICE_URL: i64 = 2;
const SERVICE_PLATFORM: i64 = 3;
const SERVICE_PATHFINDING: i64 = 4;
const SERVICE_DEVTOOLS: i64 = 5;
const SERVICE_PHYSICS: i64 = 6;
const SERVICE_NAVMESH: i64 = 7;
const SERVICE_SPATIAL: i64 = 8;
const SERVICE_NOISE: i64 = 9;
const SERVICE_INPUT: i64 = 10;
const SERVICE_PREFERENCES: i64 = 11;
const SERVICE_LOCALE: i64 = 12;
const SERVICE_CAPTIONS: i64 = 13;
const SERVICE_REPORTS: i64 = 14;
const SERVICE_KERNEL: i64 = 15;

// Service statuses
const SVC_STATUS_OK: i64 = 0;
const SVC_STATUS_UNAVAILABLE: i64 = 1;
const SVC_STATUS_FAILED: i64 = 2;
const SVC_STATUS_UNKNOWN: i64 = 3;

// Platform operations
const PLATFORM_OP_OS: i64 = 0;
const PLATFORM_OP_LOCALE: i64 = 1;
const PLATFORM_OP_DEVICE: i64 = 2;

// Input service operations, devices, sources
const INPUT_OP_DECLARE: i64 = 0;
const INPUT_OP_CAPTURE: i64 = 1;
const INPUT_OP_CANCEL: i64 = 2;
const INPUT_OP_BIND: i64 = 3;
const INPUT_OP_UNBIND: i64 = 4;
const INPUT_OP_RESET: i64 = 5;
const INPUT_OP_BINDINGS: i64 = 6;

const INPUT_DEVICE_KEYBOARD: i64 = 0;
const INPUT_DEVICE_GAMEPAD: i64 = 1;
const INPUT_DEVICE_STEAM: i64 = 2;
const INPUT_DEVICE_TOUCH: i64 = 3;

const INPUT_SOURCE_KEY: i64 = 0;
const INPUT_SOURCE_MOUSE: i64 = 1;
const INPUT_SOURCE_PAD_BUTTON: i64 = 2;
const INPUT_SOURCE_PAD_AXIS: i64 = 3;

// Preferences operations & engine preferences
const PREFERENCES_OP_SET: i64 = 0;
const ENGINE_PREF_COLOR_FILTER: i64 = 0;
const ENGINE_PREF_FILTER_STRENGTH: i64 = 1;
const ENGINE_PREF_TEXT_SCALE: i64 = 2;
const ENGINE_PREF_REDUCED_MOTION: i64 = 3;

const COLOR_FILTER_NONE: i64 = 0;
const COLOR_FILTER_COUNT: i64 = 5;

// Locale operations & plural categories
const LOCALE_OP_TEXT: i64 = 0;
const LOCALE_OP_LANGUAGE: i64 = 1;
const LOCALE_OP_PLURAL: i64 = 2;

const PLURAL_ZERO: i64 = 0;
const PLURAL_ONE: i64 = 1;
const PLURAL_TWO: i64 = 2;
const PLURAL_FEW: i64 = 3;
const PLURAL_MANY: i64 = 4;
const PLURAL_OTHER: i64 = 5;

// Captions operations
const CAPTIONS_OP_TEXT: i64 = 0;
const CAPTIONS_OP_ACTIVE: i64 = 1;

// Kernel operations
const KERNEL_OP_CTX_BEGIN: i64 = 0;
const KERNEL_OP_CTX_CHUNK: i64 = 1;
const KERNEL_OP_CTX_COMMIT: i64 = 2;
const KERNEL_OP_RUN_BATCH: i64 = 3;

// Header lane offsets
const HDR_MAGIC: i64 = 0;
const HDR_SCHEMA: i64 = 1;
const HDR_STATE_COUNT: i64 = 2;
const HDR_DRAW_COUNT: i64 = 3;
const HDR_SOLID_COUNT: i64 = 4;
const HDR_SOLID_LANES: i64 = 5;
const HDR_DECAL_COUNT: i64 = 6;
const HDR_SOUND_COUNT: i64 = 7;
const HDR_SPRITE_COUNT: i64 = 8;
const HDR_INSET_COUNT: i64 = 9;
const HDR_INSET_DRAW_COUNT: i64 = 10;
const HDR_PREFERENCE_COUNT: i64 = 11;
const HDR_SAVE_REQUESTED: i64 = 12;
const HDR_LOAD_REQUESTED: i64 = 13;
const HDR_SCENE_SAVE_REQUESTED: i64 = 14;
const HDR_SCENE_LOAD_REQUESTED: i64 = 15;
const HDR_CHECKPOINT_REQUESTED: i64 = 16;
const HDR_UNDO_REQUESTED: i64 = 17;
const HDR_REDO_REQUESTED: i64 = 18;
const HDR_EXIT_REQUESTED: i64 = 19;
const HDR_VIEW: i64 = 20;
const HDR_PROJECTION: i64 = 36;
const HDR_CLEAR: i64 = 52;
const HDR_AMBIENT: i64 = 56;
const HDR_LIGHT_DIRECTION: i64 = 59;
const HDR_LIGHT_COLOR: i64 = 62;
const HDR_SKY_ZENITH: i64 = 74;
const HDR_SKY_HORIZON: i64 = 77;
const HDR_SKY_GROUND: i64 = 80;
const HDR_FOG_RADIUS: i64 = 125;
const HDR_FOG_DENSITY: i64 = 126;
const HDR_FOG_HEIGHT: i64 = 127;
const HDR_FIELD_COUNT: i64 = 157;
const HDR_FIELD_LANES: i64 = 158;
const HDR_UI_COUNT: i64 = 159;
const HDR_UI_LANES: i64 = 160;
const HDR_SERVICE_COUNT: i64 = 161;
const HDR_SERVICE_LANES: i64 = 162;
const HDR_BUS_COUNT: i64 = 163;
const HDR_VOICE_COUNT: i64 = 164;
const HDR_POSE_COUNT: i64 = 165;
const HDR_EMITTER_COUNT: i64 = 166;
const HDR_LIGHT_COUNT: i64 = 168;
const HDR_CASCADE_COUNT: i64 = 169;
const HDR_PROBE_COUNT: i64 = 170;
const HDR_REFLECTION_PROBE_COUNT: i64 = 171;
const HDR_LISTENER_COUNT: i64 = 172;
const HDR_PANNER_COUNT: i64 = 173;
const HDR_RETAINED_ENABLED: i64 = 176;
const HDR_RETAINED_RESET: i64 = 177;
const HDR_RETAINED_AFTER: i64 = 178;
const HDR_INSTANCE_COUNT: i64 = 179;
const HDR_INSTANCE_REMOVAL_COUNT: i64 = 180;
const HDR_EXPOSURE_CUT: i64 = 194;
const HDR_FOG_VOLUME_COUNT: i64 = 234;
const HDR_BONE_MATRIX_COUNT: i64 = 235;
const HDR_MORPH_WEIGHT_COUNT: i64 = 236;
const HDR_MOTION_COUNT: i64 = 244;
const HDR_RIBBON_COUNT: i64 = 246;
const HDR_HAPTIC_COUNT: i64 = 249;
const HDR_REVERB_ZONE_COUNT: i64 = 250;
const HDR_SYNTH_COUNT: i64 = 251;
const HDR_AREA_LIGHT_COUNT: i64 = 262;
const HDR_PBR_DECAL_COUNT: i64 = 263;
const HDR_CAMERA_TARGET_COUNT: i64 = 264;
const HDR_VIDEO_STREAM_COUNT: i64 = 265;

// Event tags
const EV_KEY_DOWN: i64 = 1;
const EV_KEY_UP: i64 = 2;
const EV_POINTER_DOWN: i64 = 3;
const EV_POINTER_UP: i64 = 4;
const EV_POINTER_MOVE: i64 = 5;
const EV_WHEEL: i64 = 6;
const EV_FOCUS_LOST: i64 = 7;
const EV_ASSET_CHANGED: i64 = 8;
const EV_CONSOLE: i64 = 9;
const EV_PREFERENCE: i64 = 10;
const EV_TUNE: i64 = 11;
const EV_UI_ACTION: i64 = 12;
const EV_SERVICE_ANSWER: i64 = 13;
const EV_SERVICE_DATA: i64 = 14;
const EV_GAMEPAD_CONNECTED: i64 = 15;
const EV_GAMEPAD_DISCONNECTED: i64 = 16;
const EV_GAMEPAD_BUTTON: i64 = 17;
const EV_GAMEPAD_AXIS: i64 = 18;
const EV_ACTION: i64 = 19;
const EV_TEXT_INPUT: i64 = 20;
const EV_COMPOSITION: i64 = 21;
const EV_MOUSE_MOTION: i64 = 22;
const EV_TOUCH: i64 = 23;
const EV_PAN: i64 = 24;
const EV_PINCH: i64 = 25;
const EV_PLAYER: i64 = 26;
const EV_SESSION_STARTED: i64 = 27;
const EV_RENDERER_READY: i64 = 28;
const EV_GAME: i64 = 100;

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

fn str_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// Key code mapping identical to pen_protocol::boundary::key_code.
fn key_code(key: const u8[:]) -> f32 {
    if str_eq(key, "ArrowLeft") { return 0x110100 as f32; }
    if str_eq(key, "ArrowRight") { return 0x110101 as f32; }
    if str_eq(key, "ArrowUp") { return 0x110102 as f32; }
    if str_eq(key, "ArrowDown") { return 0x110103 as f32; }
    if str_eq(key, "Tab") { return 0x110104 as f32; }
    if str_eq(key, "Delete") { return 0x110105 as f32; }
    if str_eq(key, "Escape") { return 0x110106 as f32; }
    if str_eq(key, "Backspace") { return 0x110107 as f32; }
    if str_eq(key, "Enter") { return 0x110108 as f32; }
    if str_eq(key, "PageUp") { return 0x110109 as f32; }
    if str_eq(key, "PageDown") { return 0x11010a as f32; }
    if str_eq(key, "Home") { return 0x11010b as f32; }
    if str_eq(key, "End") { return 0x11010c as f32; }
    if str_eq(key, "Insert") { return 0x11010d as f32; }
    if str_eq(key, "F1") { return 0x110201 as f32; }
    if str_eq(key, "F2") { return 0x110202 as f32; }
    if str_eq(key, "F3") { return 0x110203 as f32; }
    if str_eq(key, "F4") { return 0x110204 as f32; }
    if str_eq(key, "F5") { return 0x110205 as f32; }
    if str_eq(key, "F6") { return 0x110206 as f32; }
    if str_eq(key, "F7") { return 0x110207 as f32; }
    if str_eq(key, "F8") { return 0x110208 as f32; }
    if str_eq(key, "F9") { return 0x110209 as f32; }
    if str_eq(key, "F10") { return 0x11020a as f32; }
    if str_eq(key, "F11") { return 0x11020b as f32; }
    if str_eq(key, "F12") { return 0x11020c as f32; }
    if str_eq(key, "Shift") { return 0x110300 as f32; }
    if str_eq(key, "Control") { return 0x110301 as f32; }
    if str_eq(key, "Alt") { return 0x110302 as f32; }
    if str_eq(key, "Meta") { return 0x110303 as f32; }
    if str_eq(key, "Space") { return 32.0; }
    if key.len == 1 {
        let c: i64 = key[0];
        if c >= 97 && c <= 122 {
            return (c - 32) as f32;
        }
        return c as f32;
    }
    return 0.0;
}

fn whole_nonneg(v: f32) -> i64, bool {
    if !is_finite_f32(v) || v < 0.0 || v > 16777215.0 {
        return 0, false;
    }
    let iv = v as! i64;
    if (iv as f32) != v {
        return 0, false;
    }
    return iv, true;
}

fn check_count(packet: const f32[:], idx: i64, max_val: i64) -> i64, bool {
    let v = packet[idx];
    if !is_finite_f32(v) || v < 0.0 || v > (max_val as f32) {
        return 0, false;
    }
    if v < 8388608.0 {
        let iv = v as! i64;
        if (iv as f32) != v {
            return 0, false;
        }
        return iv, true;
    }
    return v as! i64, true;
}

fn check_flag(packet: const f32[:], idx: i64) -> bool, bool {
    let v = packet[idx];
    if v == 0.0 { return false, true; }
    if v == 1.0 { return true, true; }
    return false, false;
}

fn all_f32_finite(vals: const f32[:]) -> bool {
    for v in vals {
        if !is_finite_f32(v) { return false; }
    }
    return true;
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

fn json_is_arr(n: const json::Node&) -> bool {
    match n.val {
        Arr => { return true; },
        _ => { return false; },
    }
    return false;
}

fn json_is_obj(n: const json::Node&) -> bool {
    match n.val {
        Obj => { return true; },
        _ => { return false; },
    }
    return false;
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
    cat.text.clear();
    cat.meshes.clear();
    cat.materials.clear();
    cat.sounds.clear();
    var raw: u8[>..] = [];
    if !read_file(path, raw) {
        err_out.append("cannot read catalog: ");
        err_out.append(path);
        return false;
    }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(raw, doc, dec);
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
    voices_start: i64,
    voices_count: i64,
    emitters_start: i64,
    emitters_count: i64,
    lights_start: i64,
    lights_count: i64,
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
        voices_start: 0, voices_count: 0,
        emitters_start: 0, emitters_count: 0,
        lights_start: 0, lights_count: 0,
        instances_start: 0, instances_count: 0,
        instance_removals_start: 0, instance_removals_count: 0,
        bones_start: 0, bones_count: 0,
        ribbons_start: 0, ribbons_count: 0,
        pbr_decals_start: 0, pbr_decals_count: 0,
        extras_start: 0, extras_end: 0, extensions_count: 0,
        save_requested: false, load_requested: false,
        scene_save_requested: false, scene_load_requested: false,
        checkpoint_requested: false, undo_requested: false,
        redo_requested: false, exit_requested: false,
        retained_enabled: false, retained_reset: false, retained_after: 0,
    };
}

// Validates a render packet against schema and catalog, matching pen_protocol::boundary::decode_raw.
fn validate_render_packet(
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
    let state_lanes, ok0 = check_count(packet, HDR_STATE_COUNT, MAX_STATE_FLOATS);
    let draws_count, ok1 = check_count(packet, HDR_DRAW_COUNT, MAX_DRAWS);
    let solids_count, ok2 = check_count(packet, HDR_SOLID_COUNT, MAX_SOLIDS);
    let solids_lanes, ok3 = check_count(packet, HDR_SOLID_LANES, 32100000);
    let decals_count, ok4 = check_count(packet, HDR_DECAL_COUNT, MAX_DECALS);
    let sounds_count, ok5 = check_count(packet, HDR_SOUND_COUNT, MAX_SOUNDS);
    let sprites_count, ok6 = check_count(packet, HDR_SPRITE_COUNT, MAX_SPRITES);
    let insets_count, ok7 = check_count(packet, HDR_INSET_COUNT, MAX_INSETS);
    let inset_draws_count, ok8 = check_count(packet, HDR_INSET_DRAW_COUNT, MAX_DRAWS);
    let preferences_lanes, ok9 = check_count(packet, HDR_PREFERENCE_COUNT, PREFERENCE_FLOATS);
    let fields_count, ok10 = check_count(packet, HDR_FIELD_COUNT, MAX_FIELD_PATCHES);
    let fields_lanes, ok11 = check_count(packet, HDR_FIELD_LANES, 16805888);
    let ui_count, ok12 = check_count(packet, HDR_UI_COUNT, MAX_UI_NODES);
    let ui_lanes, ok13 = check_count(packet, HDR_UI_LANES, 4292608);
    let services_count, ok14 = check_count(packet, HDR_SERVICE_COUNT, MAX_SERVICE_REQUESTS);
    let services_lanes, ok15 = check_count(packet, HDR_SERVICE_LANES, 4196352);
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

    if !valid_service_section(packet, services_start, buses_start, services_count) {
        err_out.append("game returned an invalid service section");
        return lay;
    }
    var extras_lanes: i64 = 0;
    for i in draws_count {
        let base = draws_start + i * DRAW_FLOATS;
        if cat.meshes.len == 0 {
            err_out.append("game drew a mesh with no meshes in the catalog");
            return lay;
        }
        let _, m_ok = check_count(packet, base, cat.meshes.len - 1);
        if !m_ok {
            err_out.append("draw mesh index out of catalog range");
            return lay;
        }
        if cat.materials.len == 0 {
            err_out.append("game used a material with no materials in the catalog");
            return lay;
        }
        let _, mat_ok = check_count(packet, base + 1, cat.materials.len - 1);
        if !mat_ok {
            err_out.append("draw material index out of catalog range");
            return lay;
        }
        let ex, ex_ok = check_count(packet, base + 23, MAX_DRAW_EXTRA);
        if !ex_ok {
            err_out.append("invalid draw extra count");
            return lay;
        }
        extras_lanes += ex * 4;
    }
    for i in inset_draws_count {
        let base = inset_draws_start + i * DRAW_FLOATS;
        let ex, ex_ok = check_count(packet, base + 23, MAX_DRAW_EXTRA);
        if !ex_ok {
            err_out.append("invalid inset draw extra count");
            return lay;
        }
        extras_lanes += ex * 4;
    }
    for i in sprites_count {
        let base = sprites_start + i * SPRITE_FLOATS;
        if cat.materials.len == 0 {
            err_out.append("game drew a sprite with no materials in the catalog");
            return lay;
        }
        let _, mat_ok = check_count(packet, base + 12, cat.materials.len - 1);
        if !mat_ok {
            err_out.append("sprite material index out of catalog range");
            return lay;
        }
    }
    for i in sounds_count {
        let base = sounds_start + i * SOUND_FLOATS;
        if cat.sounds.len == 0 {
            err_out.append("game played a sound with no sounds in the catalog");
            return lay;
        }
        let _, s_ok = check_count(packet, base, cat.sounds.len - 1);
        if !s_ok {
            err_out.append("sound clip index out of catalog range");
            return lay;
        }
    }
    for i in instances_count {
        let base = instances_start + i * INSTANCE_FLOATS;
        if cat.meshes.len == 0 || cat.materials.len == 0 {
            err_out.append("instance references missing catalog entries");
            return lay;
        }
        let _, m_ok = check_count(packet, base + 3, cat.meshes.len - 1);
        let _, mat_ok = check_count(packet, base + 4, cat.materials.len - 1);
        if !m_ok || !mat_ok {
            err_out.append("instance mesh/material index out of catalog range");
            return lay;
        }
    }

    let extras_end = extras_start + extras_lanes;
    if packet.len < extras_end {
        err_out.append("game returned truncated draw extras");
        return lay;
    }
    var extensions_end = extras_end;
    var ext_count: i64 = 0;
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
            if tag != PROVENANCE_TAG {
                ext_count += 1;
            }
            extensions_end += 2 + ln;
        }
    }
    if packet.len != extensions_end {
        err_out.append("game returned oversized frame packet");
        return lay;
    }

    let save_req, f0 = check_flag(packet, HDR_SAVE_REQUESTED);
    let load_req, f1 = check_flag(packet, HDR_LOAD_REQUESTED);
    let sc_save, f2 = check_flag(packet, HDR_SCENE_SAVE_REQUESTED);
    let sc_load, f3 = check_flag(packet, HDR_SCENE_LOAD_REQUESTED);
    let ckpt, f4 = check_flag(packet, HDR_CHECKPOINT_REQUESTED);
    let undo, f5 = check_flag(packet, HDR_UNDO_REQUESTED);
    let redo, f6 = check_flag(packet, HDR_REDO_REQUESTED);
    let exit_req, f7 = check_flag(packet, HDR_EXIT_REQUESTED);
    let ret_en, f8 = check_flag(packet, HDR_RETAINED_ENABLED);
    let ret_rst, f9 = check_flag(packet, HDR_RETAINED_RESET);
    let ret_aft, f10 = check_count(packet, HDR_RETAINED_AFTER, 100000);
    if !f0 || !f1 || !f2 || !f3 || !f4 || !f5 || !f6 || !f7 || !f8 || !f9 || !f10 {
        err_out.append("game returned an invalid header flag");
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
    lay.voices_start = voices_start;
    lay.voices_count = voices_count;
    lay.emitters_start = emitters_start;
    lay.emitters_count = emitters_count;
    lay.lights_start = lights_start;
    lay.lights_count = lights_count;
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
    lay.extras_start = extras_start;
    lay.extras_end = extras_end;
    lay.extensions_count = ext_count;
    lay.save_requested = save_req;
    lay.load_requested = load_req;
    lay.scene_save_requested = sc_save;
    lay.scene_load_requested = sc_load;
    lay.checkpoint_requested = ckpt;
    lay.undo_requested = undo;
    lay.redo_requested = redo;
    lay.exit_requested = exit_req;
    lay.retained_enabled = ret_en;
    lay.retained_reset = ret_rst;
    lay.retained_after = ret_aft;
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
                        let code, ck = whole_nonneg(packet[cursor + 1]);
                        let vc, vk = whole_nonneg(packet[cursor + 7]);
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
                            let code, _ = whole_nonneg(packet[c2 + 1]);
                            let vc, _ = whole_nonneg(packet[c2 + 7]);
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
fn valid_service_section(packet: const f32[:], start: i64, end: i64, count: i64) -> bool {
    var cur = start;
    for _ in count {
        if cur + SERVICE_REQUEST_FLOATS > end { return false; }
        let _, id_ok = check_count(packet, cur, 16777215);
        let _, svc_ok = check_count(packet, cur + 1, SERVICE_KERNEL);
        let _, op_ok = check_count(packet, cur + 2, 255);
        let n, len_ok = check_count(packet, cur + 7, MAX_SERVICE_DATA);
        if !id_ok || !svc_ok || !op_ok || !len_ok { return false; }
        cur += SERVICE_REQUEST_FLOATS + n;
    }
    return cur == end;
}

fn service_request(packet: const f32[:], cur: i64) -> ServiceReqEntry {
    return ServiceReqEntry {
        request_id: packet[cur] as! u32,
        service: packet[cur + 1] as i64,
        operation: packet[cur + 2] as i64,
        a: packet[cur + 3], b: packet[cur + 4],
        c: packet[cur + 5], d: packet[cur + 6],
        vals_start: cur + SERVICE_REQUEST_FLOATS,
        vals_len: packet[cur + 7] as i64,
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
