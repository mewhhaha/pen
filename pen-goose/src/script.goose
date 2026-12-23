// Scripted input parser and frame stepper (matching crates/pen/src/script.rs).
import std;
import math;
import extensions;
import tunables;
import math_ext;
import devices;
import protocol;
import text_util;
import packets;

const PAGE_WIDTH: f32 = 960.0;

const STEP_WAIT: i64 = 1;
const STEP_KEY: i64 = 2;
const STEP_DOWN: i64 = 3;
const STEP_UP: i64 = 4;
const STEP_DRAG: i64 = 5;
const STEP_MOVE: i64 = 6;
const STEP_GLIDE: i64 = 7;
const STEP_CLICK: i64 = 8;
const STEP_PRESS: i64 = 9;
const STEP_RELEASE: i64 = 10;
const STEP_WHEEL: i64 = 11;
const STEP_SHOT: i64 = 12;
const STEP_SAVE: i64 = 13;
const STEP_LOAD: i64 = 14;
const STEP_QUIT: i64 = 15;
const STEP_REWIND: i64 = 16;
const STEP_PAUSE: i64 = 17;
const STEP_RESUME: i64 = 18;
const STEP_CONSOLE: i64 = 19;
const STEP_TUNE: i64 = 20;
const STEP_UI: i64 = 21;
const STEP_GAME: i64 = 22;

const STEP_MOTION: i64 = 23;
const STEP_COMPOSE: i64 = 24;
const STEP_COMMIT: i64 = 25;
const STEP_PAD: i64 = 26;
const STEP_TOUCH: i64 = 27;
const STEP_LIFT: i64 = 28;
const STEP_REPORT: i64 = 29;
const STEP_ADVANCE: i64 = 30;
const STEP_OVERLAY: i64 = 31;
const STEP_REPLAY: i64 = 32;
const STEP_REGION: i64 = 33;
const STEP_POINT: i64 = 34;
const STEP_FILM: i64 = 35;
const STEP_CUT: i64 = 36;
// The host answers these when the build, the player or the disk is ready.
const STEP_AWAIT_BUILD: i64 = 37;
const STEP_MARK: i64 = 38;
const STEP_SCENE: i64 = 39;
const STEP_ASK: i64 = 40;
const DRAG_FRAMES: i64 = 8;

struct ScriptStep {
    kind: i64,
    text_span: StrSpan,
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    count: i64,
    touch_id: u64 = 0,
}

// Both the immutable CLI plan and an in-progress fuzz run build the same
// steps. Text is addressed by span, so no borrowed argument escapes.
struct ScriptBuilder {
    text: u8[>..]&,
    steps: ScriptStep[>..]&,
}

root struct ScriptRunner {
    text: u8[>..] = [],
    steps: ScriptStep[>..] = [],
    pos: i64 = 0,
    sub_frame: i64 = 0,
    cur_x: f32 = 0.0,
    cur_y: f32 = 0.0,
    glide_x0: f32 = 0.0,
    glide_y0: f32 = 0.0,
    release_tag: i64 = 0,
    release_code: f32 = 0.0,
    composing: bool = false,
    gamepad: ScriptPad = ScriptPad {},
    touches: TouchState = TouchState {},
    paused: bool = false,
    resume_after_reload: bool = false,
    advancing: bool = false,
    quit_hit: bool = false,
    // Per-frame side actions produced by script_tick
    shot_name: u8[>..] = [],
    has_shot: bool = false,
    overlay_shot: bool = false,
    // A region or point crops the picture. Coordinates use the page size.
    shot_kind: i64 = STEP_SHOT,
    shot_area: f32[4] = [0.0; 4],
    film_every: i64 = 0,
    film_name: u8[>..] = [],
    film_cut: bool = false,
    has_scene: bool = false,
    ask_line: u8[>..] = [],
    // A step waiting for the host stays current until script_answered.
    held: i64 = 0,
    overlay_line: u8[>..] = [],
    save_path: u8[>..] = [],
    has_report: bool = false,
    report_path: u8[>..] = [],
    has_save: bool = false,
    load_path: u8[>..] = [],
    has_load: bool = false,
    rewind_frames: i64 = -1,
    replay_seconds: f64 = 0.0,
}

// Any explicit transport command supersedes automatic recovery.
fn set_paused(sc: ScriptRunner&, paused: bool) {
    sc.paused = paused;
    sc.resume_after_reload = false;
}

fn sc_push_str(sc: ScriptBuilder&, s: const u8[:]) -> StrSpan {
    let st = sc.text.len;
    sc.text.append(s);
    return StrSpan { start: st, len: s.len };
}

fn sc_str(sc: const ScriptRunner&, sp: StrSpan) -> const u8[:] {
    return sc.text[sp.start..sp.start + sp.len];
}

fn parse_f64_simple(s: const u8[:]) -> f64, bool {
    let t = trim(s);
    if t.len == 0 { return 0.0, false; }
    let v, ok = parse_flt(t);
    if ok { return v, true; }
    let iv, iok = parse_int(t);
    if iok { return iv as f64, true; }
    return 0.0, false;
}

fn parse_i64_simple(s: const u8[:]) -> i64, bool {
    let t = trim(s);
    if t.len == 0 { return 0, false; }
    return parse_int(t);
}

fn split_comma(s: const u8[:], out: StrSpan[>..]&, base: i64) {
    // Splits s on ',' recording spans relative to base.
    var st: i64 = 0;
    for i in s.len {
        if s[i] == ',' {
            out.push(StrSpan { start: base + st, len: i - st });
            st = i + 1;
        }
    }
    out.push(StrSpan { start: base + st, len: s.len - st });
}

fn parse_button(s: const u8[:]) -> f64 {
    if s == "left" { return 0.0; }
    if s == "middle" { return 1.0; }
    if s == "right" { return 2.0; }
    return -1.0;
}

const UI_NAMES: const u8[:][UI_ACTION_COUNT] = [
    "focus","blur","activate","increment","decrement","set_value","expand","collapse"
];

fn parse_ui_action(s: const u8[:]) -> f64 {
    for name,i in UI_NAMES { if s == name { return i as f64; } }
    let v, ok = parse_int(s);
    if ok && v >= 0 && v < UI_ACTION_COUNT { return v as f64; }
    return -1.0;
}

fn add_character(sc: ScriptBuilder&, kind: i64, cp: f32) {
    let code = character_key(cp);
    sc.steps.push(ScriptStep { kind: kind, text_span: StrSpan { start: 0, len: 0 },
        a: code, b: cp, c: 0.0, d: 0.0, count: 0 });
}

fn add_key(sc: ScriptBuilder&, kind: i64, key: const u8[:]) {
    if str_eq(key, "Space") { add_character(sc, kind, 32.0); return; }
    if str_eq(key, "Backquote") { add_character(sc, kind, 96.0); return; }
    if key.len == 4 && str_eq(key[0..3], "Key") {
        var cp = key[3] as f32;
        if cp >= 65.0 && cp <= 90.0 { cp += 32.0; }
        add_character(sc, kind, cp);
        return;
    }
    if key.len == 6 && str_eq(key[0..5], "Digit") {
        add_character(sc, kind, key[5] as f32);
        return;
    }
    var chars: f32[>..] = [];
    utf8_to_codepoints(key, chars);
    if chars.len == 1 { add_character(sc, kind, chars[0]); return; }
    sc.steps.push(ScriptStep { kind: kind, text_span: StrSpan { start: 0, len: 0 },
        a: key_code(key), b: 0.0, c: 0.0, d: 0.0, count: 0 });
}

fn plain_step(sc: ScriptBuilder&, kind: i64) -> bool {
    sc.steps.push(ScriptStep { kind: kind, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
    return true;
}

// X,Y[,NAME] or X,Y,W,H[,NAME].
fn capture_step(sc: ScriptBuilder&, kind: i64, val: const u8[:], err_out: u8[>..]&) -> bool {
    let count: i64 = if kind == STEP_POINT { 2 } else { 4 };
    var parts: StrSpan[>..] = [];
    split_comma(val,parts,0);
    var lanes: f64[4] = [0.0; 4];
    var valid = parts.len == count || (parts.len == count+1 && parts[count].len > 0);
    if valid {
        for i in count {
            let v,ok = parse_f64_simple(val[parts[i].start..parts[i].start+parts[i].len]);
            valid = valid && ok && is_finite_f32(v as! f32);
            lanes[i] = v;
        }
    }
    if !valid || (kind == STEP_REGION && (lanes[2] <= 0.0 || lanes[3] <= 0.0)) {
        err_out.append(if kind == STEP_POINT { "point takes X,Y[,NAME]" } else { "region takes X,Y,WIDTH,HEIGHT[,NAME]" });
        return false;
    }
    let name = if parts.len > count { val[parts[count].start..] } else if kind == STEP_POINT { "point" } else { "region" };
    let sp = sc_push_str(sc,name);
    sc.steps.push(ScriptStep { kind: kind, text_span: sp, a: lanes[0], b: lanes[1], c: lanes[2], d: lanes[3], count: 0 });
    return true;
}

fn film_step(sc: ScriptBuilder&, val: const u8[:], err_out: u8[>..]&) -> bool {
    let name,every,given = split_once(val,',');
    var count: i64 = 6;
    if given {
        let n,ok = parse_i64_simple(every);
        count = if ok { n } else { 0 };
    }
    if name.len == 0 || count < 1 || count > 3600 { err_out.append("film takes NAME[,FRAMES_BETWEEN_PICTURES]"); return false; }
    let sp = sc_push_str(sc,name);
    sc.steps.push(ScriptStep { kind: STEP_FILM, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: count });
    return true;
}

fn script_add_token(sc: ScriptBuilder&, decl: const Declarations?, tok: const u8[:], err_out: u8[>..]&) -> bool {
    if tok.len == 0 { return true; }
    let key,val,_ = split_once(tok,'=');
    if key == "quit" {
        sc.steps.push(ScriptStep { kind: STEP_QUIT, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if key == "pause" {
        sc.steps.push(ScriptStep { kind: STEP_PAUSE, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if key == "resume" {
        sc.steps.push(ScriptStep { kind: STEP_RESUME, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }

    if tok == "cut" { return plain_step(sc,STEP_CUT); }
    if tok == "built" { return plain_step(sc,STEP_AWAIT_BUILD); }
    if tok == "mark" { return plain_step(sc,STEP_MARK); }
    if tok == "scene" { return plain_step(sc,STEP_SCENE); }
    if key == "region" || key == "point" {
        return capture_step(sc,if key == "point" { STEP_POINT } else { STEP_REGION },val,err_out);
    }
    if key == "film" { return film_step(sc,val,err_out); }
    if key == "ask" {
        if val.len == 0 { err_out.append("ask takes OPERATION[,NUMBER...][,TEXT]"); return false; }
        let sp = sc_push_str(sc,val);
        sc.steps.push(ScriptStep { kind: STEP_ASK, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }

    if key == "step" {
        var count: i64 = 1;
        if val.len > 0 {
            let n, ok = parse_i64_simple(val);
            if !ok || n < 0 || n > 4294967295 { err_out.append("invalid step count"); return false; }
            count = n;
        }
        sc.steps.push(ScriptStep { kind: STEP_ADVANCE, text_span: StrSpan { start: 0, len: 0 },
            a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: count });
        return true;
    }
    if key == "report" {
        let sp = sc_push_str(sc,val);
        sc.steps.push(ScriptStep { kind: STEP_REPORT, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "wait") {
        let n, ok = parse_i64_simple(val);
        if !ok || n < 0 || n > 4294967295 { err_out.append("invalid wait=N"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_WAIT, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if str_eq(key, "key") { add_key(sc, STEP_KEY, val); return true; }
    if str_eq(key, "down") { add_key(sc, STEP_DOWN, val); return true; }
    if str_eq(key, "up") { add_key(sc, STEP_UP, val); return true; }
    if str_eq(key, "type") {
        var chars: f32[>..] = [];
        utf8_to_codepoints(val, chars);
        for cp in chars { add_character(sc, STEP_KEY, cp); }
        if chars.len == 0 {
            sc.steps.push(ScriptStep { kind: STEP_WAIT, text_span: StrSpan { start: 0, len: 0 },
                a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 1 });
        }
        return true;
    }
    if str_eq(key, "compose") || str_eq(key, "commit") {
        let kind = if str_eq(key, "compose") { STEP_COMPOSE } else { STEP_COMMIT };
        var cursor: i64 = -1;
        var end = val.len;
        if kind == STEP_COMPOSE {
            for i in val.len {
                if val[i] == ',' {
                    let n, ok = parse_i64_simple(val[i+1..val.len]);
                    if ok && n >= 0 { cursor = n; end = i; }
                }
            }
        }
        let sp = sc_push_str(sc, val[0..end]);
        sc.steps.push(ScriptStep { kind: kind, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: cursor });
        return true;
    }
    if str_eq(key, "tune") {
        var sep: i64 = -1;
        for i in val.len { if val[i] == '=' { sep = i; } }
        if sep <= 0 { err_out.append("expected tune=NAME=VALUE"); return false; }
        let value, ok = parse_f64_simple(val[sep+1..val.len]);
        if !ok || !is_finite_f32(value as! f32) { err_out.append("invalid tune value"); return false; }
        let id = tunable_id(val[..sep]);
        sc.steps.push(ScriptStep { kind: STEP_TUNE, text_span: StrSpan { start: 0, len: 0 },
            a: id as f64, b: value, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if key == "overlay" {
        if val.len == 0 || val[0] != '/' { err_out.append("overlay takes /COMMAND[,ARGUMENT...]"); return false; }
        let sp = sc_push_str(sc,val);
        sc.steps.push(ScriptStep { kind: STEP_OVERLAY, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "shot") || str_eq(key, "overlay-shot") {
        if val.len == 0 { err_out.append("missing shot name"); return false; }
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_SHOT, text_span: sp, a: if key == "overlay-shot" { 1.0 } else { 0.0 }, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if key == "save" && val.len != 0 {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_SAVE, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if key == "load" && val.len != 0 {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_LOAD, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "replay") {
        let seconds, ok = parse_f64_simple(val);
        if !ok || !(seconds > 0.0) {
            err_out.append("replay takes a positive number of seconds"); return false;
        }
        sc.steps.push(ScriptStep { kind: STEP_REPLAY, text_span: StrSpan { start: 0, len: 0 }, a: seconds, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "rewind") {
        let n, ok = parse_i64_simple(val);
        if !ok || n < 0 { err_out.append("invalid rewind=N"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_REWIND, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if key == "press" || key == "release" {
        let button = parse_button(val);
        if button < 0.0 { err_out.append("button must be left, middle or right"); return false; }
        let kind = if key == "press" { STEP_PRESS } else { STEP_RELEASE };
        sc.steps.push(ScriptStep { kind: kind, text_span: StrSpan { start: 0, len: 0 }, a: button, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }

    var parts: StrSpan[>..] = [];
    split_comma(val, parts, 0);

    if str_eq(key, "pad") {
        let name = val[0..parts[0].len];
        let button = gamepad_button_index(name);
        let axis = gamepad_axis_index(name);
        var tag: i64 = 0;
        var index: i64 = 0;
        var value: f64 = 1.0;
        if parts.len == 2 {
            let v, ok = parse_f64_simple(val[parts[1].start..val.len]);
            if !ok || !is_finite_f32(v as! f32) { err_out.append("invalid pad value"); return false; }
            value = v;
        }
        if parts.len == 1 && str_eq(name, "connect") { tag = EV_GAMEPAD_CONNECTED; }
        else if parts.len == 1 && str_eq(name, "disconnect") { tag = EV_GAMEPAD_DISCONNECTED; }
        else if parts.len <= 2 && button >= 0 && value >= 0.0 && value <= 1.0 {
            tag = EV_GAMEPAD_BUTTON;
            index = button;
        } else if parts.len == 2 && axis >= 0 && value >= -1.0 && value <= 1.0 {
            tag = EV_GAMEPAD_AXIS;
            index = axis;
        } else { err_out.append("invalid pad step"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_PAD, text_span: StrSpan { start: 0, len: 0 },
            a: index as f64, b: value, c: 0.0, d: 0.0, count: tag });
        return true;
    }
    if str_eq(key, "touch") || str_eq(key, "lift") {
        let id, ok = parse_uint(val[0..parts[0].len]);
        let lift = str_eq(key, "lift");
        if !ok || (lift && parts.len != 1) || (!lift && parts.len != 3) {
            err_out.append("expected touch=ID,X,Y or lift=ID"); return false;
        }
        var x: f64 = 0.0;
        var y: f64 = 0.0;
        if !lift {
            let tx, okx = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
            let ty, oky = parse_f64_simple(val[parts[2].start..val.len]);
            if !okx || !oky { err_out.append("invalid touch coordinates"); return false; }
            x = tx;
            y = ty;
        }
        let kind = if lift { STEP_LIFT } else { STEP_TOUCH };
        sc.steps.push(ScriptStep { kind: kind, text_span: StrSpan { start: 0, len: 0 },
            a: x, b: y, c: 0.0, d: 0.0, count: 0, touch_id: id });
        return true;
    }
    if str_eq(key, "move") || str_eq(key, "click") || str_eq(key, "motion") {
        if parts.len != 2 { err_out.append("expected X,Y"); return false; }
        let x, okx = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y, oky = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        if !okx || !oky { err_out.append("invalid X,Y"); return false; }
        let k = if str_eq(key, "move") { STEP_MOVE } else if str_eq(key, "motion") { STEP_MOTION } else { STEP_CLICK };
        sc.steps.push(ScriptStep { kind: k, text_span: StrSpan { start: 0, len: 0 }, a: x, b: y, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "glide") {
        if parts.len != 3 { err_out.append("expected glide=X,Y,FRAMES"); return false; }
        let x, okx = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y, oky = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        let n, okn = parse_i64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
        if !okx || !oky || !okn || !is_finite_f32(x as! f32) || !is_finite_f32(y as! f32) ||
           n < 1 || n > 4294967295 {
            err_out.append("glide takes finite coordinates and a positive whole frame count"); return false;
        }
        sc.steps.push(ScriptStep { kind: STEP_GLIDE, text_span: StrSpan { start: 0, len: 0 }, a: x, b: y, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if str_eq(key, "drag") {
        if parts.len != 4 { err_out.append("expected drag=X1,Y1,X2,Y2"); return false; }
        let x1, ok1 = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y1, ok2 = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        let x2, ok3 = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
        let y2, ok4 = parse_f64_simple(val[parts[3].start..parts[3].start + parts[3].len]);
        if !ok1 || !ok2 || !ok3 || !ok4 { err_out.append("invalid drag coords"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_DRAG, text_span: StrSpan { start: 0, len: 0 },
            a: x1, b: y1, c: x2, d: y2, count: DRAG_FRAMES });
        return true;
    }
    if key == "wheel" {
        if parts.len != 1 && parts.len != 3 { err_out.append("wheel takes DELTA[,X,Y]"); return false; }
        let dl, okd = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        if !okd { err_out.append("invalid wheel delta"); return false; }
        var has_xy = 0;
        var wx = 0.0; var wy = 0.0;
        if parts.len == 3 {
            let x, okx = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
            let y, oky = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
            if !okx || !oky { err_out.append("invalid wheel coordinates"); return false; }
            wx = x; wy = y; has_xy = 1;
        }
        sc.steps.push(ScriptStep { kind: STEP_WHEEL, text_span: StrSpan { start: 0, len: 0 }, a: dl, b: wx, c: wy, d: 0.0, count: has_xy });
        return true;
    }
    if key == "console" {
        if parts.len > 2 { err_out.append("console takes CODE[,ARGUMENT]"); return false; }
        let code, okc = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        var arg_v = 0.0;
        if parts.len >= 2 {
            let av, oka = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
            if !oka { err_out.append("invalid console argument"); return false; }
            arg_v = av;
        }
        let lane = code as! f32;
        if !okc || !is_finite_f32(lane) || lane < 0.0 || floor(lane) != lane {
            err_out.append("console takes a nonnegative integer code"); return false;
        }
        sc.steps.push(ScriptStep { kind: STEP_CONSOLE, text_span: StrSpan { start: 0, len: 0 }, a: code, b: arg_v, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "ui") {
        if parts.len < 2 || parts.len > 3 { err_out.append("expected ui=ID,ACTION[,VALUE]"); return false; }
        let target = val[parts[0].start..parts[0].start + parts[0].len];
        let hex = starts_with(target,"0x") || starts_with(target,"0X");
        let node,okn = parse_uint(if hex { target[2..] } else { target },if hex { 16 } else { 10 });
        let nid = node as f64;
        let act = parse_ui_action(val[parts[1].start..parts[1].start + parts[1].len]);
        var uval = 0.0;
        if parts.len == 3 {
            let uv, oku = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
            if !oku || !is_finite_f32(uv as! f32) { err_out.append("invalid ui value"); return false; }
            uval = uv;
        }
        if act < 0.0 { err_out.append("invalid ui action"); return false; }
        if !okn || node < 1 || node > MAX_UI_ID as u64 { err_out.append("invalid ui node id"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_UI, text_span: StrSpan { start: 0, len: 0 }, a: nid, b: act, c: uval, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "game") {
        if parts.len > 4 || parts.len == 0 || parts[0].len == 0 {
            err_out.append("game takes EVENT and up to three values"); return false;
        }
        var lanes: f32[3] = [0.0; 3];
        for i in 1..parts.len {
            let part = parts[i];
            let v,ok = parse_f64_simple(val[part.start..part.start+part.len]);
            if !ok || !is_finite_f32(v as! f32) { err_out.append("game takes finite numbers"); return false; }
            lanes[i-1] = v as! f32;
        }
        let event = val[..parts[0].len];
        // Generated steps already have a project. CLI steps are parsed
        // before selecting one, so keep the name until declarations load.
        var tag: i64 = 0;
        var name = StrSpan { start: 0, len: 0 };
        if decl {
            tag = event_tag(decl,event,lanes[..parts.len-1],err_out);
            if tag < 0 { return false; }
        } else { name = sc_push_str(sc,event); }
        sc.steps.push(ScriptStep { kind: STEP_GAME, text_span: name,
            a: tag as f64, b: lanes[0], c: lanes[1], d: lanes[2], count: parts.len-1 });
        return true;
    }

    err_out.append("unknown script step ");
    err_out.append(tok);
    return false;
}

// Parses a whitespace-separated script string (supporting # comments per line).
fn script_parse(sc: ScriptBuilder&, text: const u8[:], err_out: u8[>..]&) -> bool {
    var i: i64 = 0;
    while i < text.len {
        let c = text[i];
        if c == '#' {
            while i < text.len && text[i] != '\n' { i += 1; }
            continue;
        }
        if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
            i += 1;
            continue;
        }
        let st = i;
        while i < text.len && text[i] != ' ' && text[i] != '\t' && text[i] != '\r' && text[i] != '\n' {
            i += 1;
        }
        if !script_add_token(sc,null,text[st..i], err_out) {
            return false;
        }
    }
    return true;
}

// Finish the step that was waiting for the host.
fn script_answered(sc: ScriptRunner&) {
    if sc.held != 0 { sc.held = 0; sc.pos += 1; }
}

// Drop finished steps before accepting a new request.
// Side actions belong to one frame. Without this, one left by the last step
// would run again on every later frame.
fn script_settle(sc: ScriptRunner&) {
    sc.has_shot = false;
    sc.overlay_shot = false;
    sc.overlay_line.clear();
    sc.shot_name.clear();
    sc.advancing = false;
    sc.has_report = false;
    sc.report_path.clear();
    sc.has_save = false;
    sc.save_path.clear();
    sc.has_load = false;
    sc.load_path.clear();
    sc.rewind_frames = -1;
    sc.replay_seconds = 0.0;
    sc.shot_kind = STEP_SHOT;
    sc.film_every = 0;
    sc.film_name.clear();
    sc.film_cut = false;
    sc.has_scene = false;
    sc.ask_line.clear();
}

fn script_clear(sc: ScriptRunner&) {
    script_settle(sc);
    sc.text.clear();
    sc.steps.clear();
    sc.pos = 0;
    sc.sub_frame = 0;
    sc.held = 0;
}

fn script_done(sc: const ScriptRunner&) -> bool {
    return sc.quit_hit || (sc.pos >= sc.steps.len && sc.release_tag == 0);
}

// Advances the script by one frame, appending generated GameEvents into `events`.
fn script_tick(sc: ScriptRunner&, vp_width: i64, events: EventRecord[>..]&) {
    script_settle(sc);

    // A queued release precedes the next step on the same tick.
    if sc.release_tag == EV_KEY_UP {
        events.push(ev_make(EV_KEY_UP, sc.release_code, 0.0, 0.0, 0.0));
    } else if sc.release_tag == EV_POINTER_UP {
        events.push(ev_make(EV_POINTER_UP, 0.0, sc.cur_x, sc.cur_y, 0.0));
    }
    sc.release_tag = 0;
    if sc.quit_hit || sc.pos >= sc.steps.len || sc.held != 0 { return; }
    let scale = (vp_width as f32) / PAGE_WIDTH;

    let step = sc.steps[sc.pos];
    if step.kind == STEP_PAD {
        pad_update(sc.gamepad, step.count, step.a as! i64, step.b as! f32, events);
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_TOUCH || step.kind == STEP_LIFT {
        if step.kind == STEP_LIFT {
            // Script lifts have no coordinates. End at the last known point.
            for slot in MAX_TOUCHES {
                let pt = sc.touches.points[slot];
                if pt.active && pt.id == step.touch_id {
                    touch_input(sc.touches,pt.id,TOUCH_PHASE_END,pt.x,pt.y,events);
                    break;
                }
            }
        } else {
            touch_input(sc.touches,step.touch_id,TOUCH_PHASE_START,
                        (step.a as! f32)*scale,(step.b as! f32)*scale,events);
        }
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_WAIT || step.kind == STEP_ADVANCE {
        if step.kind == STEP_ADVANCE {
            set_paused(sc,true);
            sc.advancing = step.count > 0;
        }
        if step.count <= 0 {
            sc.pos += 1;
            sc.sub_frame = 0;
            return;
        }
        sc.sub_frame += 1;
        if sc.sub_frame >= step.count {
            sc.pos += 1;
            sc.sub_frame = 0;
        }
        return;
    }
    if step.kind == STEP_DOWN || step.kind == STEP_KEY || step.kind == STEP_UP {
        let tag = if step.kind == STEP_UP { EV_KEY_UP } else { EV_KEY_DOWN };
        events.push(ev_make(tag, step.a as! f32, 0.0, 0.0, 0.0));
        if tag == EV_KEY_DOWN && printable(step.b as! f32) {
            events.push(ev_make(EV_TEXT_INPUT, step.b as! f32, 0.0, 0.0, 0.0));
        }
        if step.kind == STEP_KEY {
            sc.release_tag = EV_KEY_UP;
            sc.release_code = step.a as! f32;
        }
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_COMPOSE || step.kind == STEP_COMMIT {
        var chars: f32[>..] = [];
        utf8_to_codepoints(sc_str(sc, step.text_span), chars);
        let composing = step.kind == STEP_COMPOSE;
        if composing {
            var n: i64 = 0;
            for cp in chars { if printable(cp) { n += 1; } }
            let cursor = if step.count < 0 || step.count > n { n } else { step.count };
            events.push(ev_make(EV_COMPOSITION, n as f32, cursor as f32, 0.0, 0.0));
        } else if sc.composing {
            events.push(ev_make(EV_COMPOSITION, 0.0, 0.0, 0.0, 0.0));
        }
        sc.composing = composing && chars.len > 0;
        let flag: f32 = if composing { 1.0 } else { 0.0 };
        for cp in chars {
            if printable(cp) { events.push(ev_make(EV_TEXT_INPUT, cp, flag, 0.0, 0.0)); }
        }
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_MOTION {
        events.push(ev_make(EV_MOUSE_MOTION, 0.0, step.a as! f32, step.b as! f32, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_TUNE {
        events.push(ev_make(EV_TUNE, step.a as! f32, step.b as! f32, 0.0, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_MOVE || step.kind == STEP_CLICK || step.kind == STEP_DRAG {
        let x = (step.a as! f32) * scale;
        let y = (step.b as! f32) * scale;
        if sc.sub_frame == 0 {
            sc.cur_x = x;
            sc.cur_y = y;
            events.push(ev_make(EV_POINTER_MOVE, 0.0, x, y, 0.0));
            if step.kind != STEP_MOVE {
                events.push(ev_make(EV_POINTER_DOWN, 0.0, x, y, 0.0));
                if step.kind == STEP_DRAG { sc.sub_frame = 1; return; }
                sc.release_tag = EV_POINTER_UP;
            }
        } else {
            let t = (sc.sub_frame as f32) / (step.count as f32);
            sc.cur_x = (step.c as! f32) * scale;
            sc.cur_y = (step.d as! f32) * scale;
            events.push(ev_make(EV_POINTER_MOVE, 0.0, x + (sc.cur_x - x) * t, y + (sc.cur_y - y) * t, 0.0));
            if sc.sub_frame < step.count { sc.sub_frame += 1; return; }
            sc.release_tag = EV_POINTER_UP;
            sc.sub_frame = 0;
        }
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_GLIDE {
        if sc.sub_frame == 0 {
            sc.glide_x0 = sc.cur_x;
            sc.glide_y0 = sc.cur_y;
        }
        sc.sub_frame += 1;
        let t = (sc.sub_frame as f32) / (step.count as f32);
        let smooth: f32 = t * t * (3.0 - 2.0 * t);
        let tx = (step.a as! f32) * scale;
        let ty = (step.b as! f32) * scale;
        sc.cur_x = sc.glide_x0 * (1.0 - smooth) + tx * smooth;
        sc.cur_y = sc.glide_y0 * (1.0 - smooth) + ty * smooth;
        if sc.sub_frame >= step.count {
            sc.cur_x = tx;
            sc.cur_y = ty;
            sc.sub_frame = 0;
            sc.pos += 1;
        }
        events.push(ev_make(EV_POINTER_MOVE, 0.0, sc.cur_x, sc.cur_y, 0.0));
        return;
    }
    if step.kind == STEP_PRESS {
        events.push(ev_make(EV_POINTER_DOWN, step.a as! f32, sc.cur_x, sc.cur_y, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_RELEASE {
        events.push(ev_make(EV_POINTER_UP, step.a as! f32, sc.cur_x, sc.cur_y, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_WHEEL {
        if step.count != 0 {
            sc.cur_x = (step.b as! f32) * scale;
            sc.cur_y = (step.c as! f32) * scale;
        }
        events.push(ev_make(EV_WHEEL, 0.0, sc.cur_x, sc.cur_y, step.a as! f32));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_OVERLAY {
        for c in sc_str(sc,step.text_span) { sc.overlay_line.push(if c == ',' { ' ' } else { c }); }
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_SHOT {
        sc.has_shot = true;
        sc.overlay_shot = step.a != 0.0;
        sc.shot_name.append(sc_str(sc, step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_REGION || step.kind == STEP_POINT {
        sc.has_shot = true;
        sc.shot_kind = step.kind;
        sc.shot_area = [step.a as! f32,step.b as! f32,step.c as! f32,step.d as! f32];
        sc.shot_name.append(sc_str(sc,step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_FILM {
        sc.film_every = step.count;
        sc.film_name.append(sc_str(sc,step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_CUT { sc.film_cut = true; sc.pos += 1; return; }
    if step.kind == STEP_SCENE { sc.has_scene = true; sc.pos += 1; return; }
    if step.kind == STEP_ASK { sc.ask_line.append(sc_str(sc,step.text_span)); sc.pos += 1; return; }
    if step.kind == STEP_AWAIT_BUILD || step.kind == STEP_MARK { sc.held = step.kind; return; }
    if step.kind == STEP_REPORT {
        sc.has_report = true;
        sc.report_path.append(sc_str(sc, step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_SAVE {
        sc.has_save = true;
        sc.save_path.append(sc_str(sc, step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_LOAD {
        sc.has_load = true;
        sc.load_path.append(sc_str(sc, step.text_span));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_REPLAY {
        sc.replay_seconds = step.a;
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_REWIND {
        sc.rewind_frames = step.count;
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_PAUSE {
        set_paused(sc,true);
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_RESUME {
        set_paused(sc,false);
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_CONSOLE {
        events.push(ev_make(EV_CONSOLE, step.a as! f32, step.b as! f32, 0.0, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_UI {
        events.push(ev_make(EV_UI_ACTION, step.b as! f32, step.a as! f32, step.c as! f32, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_GAME {
        events.push(ev_make(EV_GAME, step.a as! f32, step.b as! f32, step.c as! f32, step.d as! f32));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_QUIT {
        sc.quit_hit = true;
        sc.pos += 1;
    }
}
