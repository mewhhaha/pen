// Scripted input parser and frame stepper (matching crates/pen/src/script.rs).
// Supports: wait, key, down, up, type, move, glide, click, press, release,
// drag, wheel, shot, save, load, pause, resume, step, rewind, console, tune, ui, game, quit.
import std;
import protocol;
import text_util;
import packets;

const PAGE_WIDTH: f64 = 960.0;

const STEP_WAIT: i64 = 1;
const STEP_KEY: i64 = 2;
const STEP_DOWN: i64 = 3;
const STEP_UP: i64 = 4;
const STEP_TYPE: i64 = 5;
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

struct ScriptStep {
    kind: i64,
    text_span: StrSpan,
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    count: i64,
}

root struct ScriptRunner {
    text: u8[>..] = [],
    steps: ScriptStep[>..] = [],
    pos: i64 = 0,
    sub_frame: i64 = 0,
    cur_x: f64 = 0.0,
    cur_y: f64 = 0.0,
    glide_x0: f64 = 0.0,
    glide_y0: f64 = 0.0,
    paused: bool = false,
    quit_hit: bool = false,
    // Per-frame side actions produced by script_tick
    shot_name: u8[>..] = [],
    has_shot: bool = false,
    save_path: u8[>..] = [],
    has_save: bool = false,
    load_path: u8[>..] = [],
    has_load: bool = false,
    rewind_frames: i64 = 0,
}

fn sc_push_str(sc: ScriptRunner&, s: const u8[:]) -> StrSpan {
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
    if str_eq(s, "left") || str_eq(s, "0") { return 0.0; }
    if str_eq(s, "middle") || str_eq(s, "1") { return 1.0; }
    if str_eq(s, "right") || str_eq(s, "2") { return 2.0; }
    return 0.0;
}

fn parse_ui_action(s: const u8[:]) -> f64 {
    if str_eq(s, "focus") { return 0.0; }
    if str_eq(s, "blur") { return 1.0; }
    if str_eq(s, "activate") { return 2.0; }
    if str_eq(s, "increment") { return 3.0; }
    if str_eq(s, "decrement") { return 4.0; }
    if str_eq(s, "set_value") { return 5.0; }
    if str_eq(s, "expand") { return 6.0; }
    if str_eq(s, "collapse") { return 7.0; }
    let v, ok = parse_f64_simple(s);
    if ok { return v; }
    return 0.0;
}

fn script_add_token(sc: ScriptRunner&, tok: const u8[:], err_out: u8[>..]&) -> bool {
    if tok.len == 0 { return true; }
    if str_eq(tok, "quit") {
        sc.steps.push(ScriptStep { kind: STEP_QUIT, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(tok, "pause") {
        sc.steps.push(ScriptStep { kind: STEP_PAUSE, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(tok, "resume") {
        sc.steps.push(ScriptStep { kind: STEP_RESUME, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }

    var eq: i64 = -1;
    for i in tok.len {
        if tok[i] == '=' { eq = i; break; }
    }
    if eq < 0 {
        err_out.append("unknown script step: ");
        err_out.append(tok);
        return false;
    }
    let key = tok[0..eq];
    let val = tok[eq + 1..tok.len];

    if str_eq(key, "wait") {
        let n, ok = parse_i64_simple(val);
        if !ok || n < 0 { err_out.append("invalid wait=N"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_WAIT, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if str_eq(key, "key") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_KEY, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "down") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_DOWN, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "up") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_UP, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "type") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_TYPE, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "shot") || str_eq(key, "overlay-shot") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_SHOT, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "save") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_SAVE, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "load") {
        let sp = sc_push_str(sc, val);
        sc.steps.push(ScriptStep { kind: STEP_LOAD, text_span: sp, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "rewind") {
        let n, ok = parse_i64_simple(val);
        if !ok || n < 0 { err_out.append("invalid rewind=N"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_REWIND, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if str_eq(key, "press") {
        sc.steps.push(ScriptStep { kind: STEP_PRESS, text_span: StrSpan { start: 0, len: 0 }, a: parse_button(val), b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "release") {
        sc.steps.push(ScriptStep { kind: STEP_RELEASE, text_span: StrSpan { start: 0, len: 0 }, a: parse_button(val), b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }

    var parts: StrSpan[>..] = [];
    split_comma(val, parts, 0);

    if str_eq(key, "move") || str_eq(key, "click") {
        if parts.len < 2 { err_out.append("expected X,Y"); return false; }
        let x, okx = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y, oky = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        if !okx || !oky { err_out.append("invalid X,Y"); return false; }
        let k = if str_eq(key, "move") { STEP_MOVE } else { STEP_CLICK };
        sc.steps.push(ScriptStep { kind: k, text_span: StrSpan { start: 0, len: 0 }, a: x, b: y, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "glide") {
        if parts.len < 3 { err_out.append("expected glide=X,Y,FRAMES"); return false; }
        let x, okx = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y, oky = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        let n, okn = parse_i64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
        if !okx || !oky || !okn || n < 1 { err_out.append("invalid glide=X,Y,FRAMES"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_GLIDE, text_span: StrSpan { start: 0, len: 0 }, a: x, b: y, c: 0.0, d: 0.0, count: n });
        return true;
    }
    if str_eq(key, "drag") {
        if parts.len < 4 { err_out.append("expected drag=X1,Y1,X2,Y2"); return false; }
        let x1, ok1 = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let y1, ok2 = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
        let x2, ok3 = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
        let y2, ok4 = parse_f64_simple(val[parts[3].start..parts[3].start + parts[3].len]);
        if !ok1 || !ok2 || !ok3 || !ok4 { err_out.append("invalid drag coords"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_MOVE, text_span: StrSpan { start: 0, len: 0 }, a: x1, b: y1, c: 0.0, d: 0.0, count: 0 });
        sc.steps.push(ScriptStep { kind: STEP_PRESS, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        sc.steps.push(ScriptStep { kind: STEP_GLIDE, text_span: StrSpan { start: 0, len: 0 }, a: x2, b: y2, c: 0.0, d: 0.0, count: 8 });
        sc.steps.push(ScriptStep { kind: STEP_RELEASE, text_span: StrSpan { start: 0, len: 0 }, a: 0.0, b: 0.0, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "wheel") {
        let dl, okd = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        if !okd { err_out.append("invalid wheel delta"); return false; }
        var has_xy = 0;
        var wx = 0.0; var wy = 0.0;
        if parts.len >= 3 {
            let x, okx = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
            let y, oky = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
            if okx && oky { wx = x; wy = y; has_xy = 1; }
        }
        sc.steps.push(ScriptStep { kind: STEP_WHEEL, text_span: StrSpan { start: 0, len: 0 }, a: dl, b: wx, c: wy, d: 0.0, count: has_xy });
        return true;
    }
    if str_eq(key, "console") {
        let code, okc = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        var arg_v = 0.0;
        if parts.len >= 2 {
            let av, oka = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]);
            if oka { arg_v = av; }
        }
        if !okc { err_out.append("invalid console step"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_CONSOLE, text_span: StrSpan { start: 0, len: 0 }, a: code, b: arg_v, c: 0.0, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "ui") {
        if parts.len < 2 { err_out.append("expected ui=ID,ACTION[,VALUE]"); return false; }
        let nid, okn = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        let act = parse_ui_action(val[parts[1].start..parts[1].start + parts[1].len]);
        var uval = 0.0;
        if parts.len >= 3 {
            let uv, oku = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]);
            if oku { uval = uv; }
        }
        if !okn { err_out.append("invalid ui node id"); return false; }
        sc.steps.push(ScriptStep { kind: STEP_UI, text_span: StrSpan { start: 0, len: 0 }, a: nid, b: act, c: uval, d: 0.0, count: 0 });
        return true;
    }
    if str_eq(key, "game") {
        let tag, okt = parse_f64_simple(val[parts[0].start..parts[0].start + parts[0].len]);
        if !okt { err_out.append("invalid game=TAG"); return false; }
        var ga = 0.0; var gb = 0.0; var gc = 0.0;
        if parts.len >= 2 { let v, ok = parse_f64_simple(val[parts[1].start..parts[1].start + parts[1].len]); if ok { ga = v; } }
        if parts.len >= 3 { let v, ok = parse_f64_simple(val[parts[2].start..parts[2].start + parts[2].len]); if ok { gb = v; } }
        if parts.len >= 4 { let v, ok = parse_f64_simple(val[parts[3].start..parts[3].start + parts[3].len]); if ok { gc = v; } }
        sc.steps.push(ScriptStep { kind: STEP_GAME, text_span: StrSpan { start: 0, len: 0 }, a: tag, b: ga, c: gb, d: gc, count: 0 });
        return true;
    }

    err_out.append("unsupported script step: ");
    err_out.append(tok);
    return false;
}

// Parses a whitespace-separated script string (supporting # comments per line).
fn script_parse(sc: ScriptRunner&, text: const u8[:], err_out: u8[>..]&) -> bool {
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
        if !script_add_token(sc, text[st..i], err_out) {
            return false;
        }
    }
    return true;
}

fn script_done(sc: const ScriptRunner&) -> bool {
    return sc.quit_hit || sc.pos >= sc.steps.len;
}

// Advances the script by one frame, appending generated GameEvents into `events`.
fn script_tick(sc: ScriptRunner&, vp_width: i64, events: EventRecord[>..]&) {
    sc.has_shot = false;
    sc.shot_name.clear();
    sc.has_save = false;
    sc.save_path.clear();
    sc.has_load = false;
    sc.load_path.clear();
    sc.rewind_frames = 0;

    if sc.quit_hit || sc.pos >= sc.steps.len { return; }
    let scale = (vp_width as f64) / PAGE_WIDTH;

    let step = sc.steps[sc.pos];
    if step.kind == STEP_WAIT {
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
    if step.kind == STEP_DOWN {
        let code = key_code(sc_str(sc, step.text_span));
        events.push(ev_make(EV_KEY_DOWN, code, 0.0, 0.0, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_UP {
        let code = key_code(sc_str(sc, step.text_span));
        events.push(ev_make(EV_KEY_UP, code, 0.0, 0.0, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_KEY {
        let ks = sc_str(sc, step.text_span);
        let code = key_code(ks);
        if sc.sub_frame == 0 {
            events.push(ev_make(EV_KEY_DOWN, code, 0.0, 0.0, 0.0));
            if ks.len == 1 && ks[0] >= 32 && ks[0] < 127 {
                events.push(ev_make(EV_TEXT_INPUT, (ks[0] as i64) as f32, 0.0, 0.0, 0.0));
            }
            sc.sub_frame = 1;
        } else {
            events.push(ev_make(EV_KEY_UP, code, 0.0, 0.0, 0.0));
            sc.sub_frame = 0;
            sc.pos += 1;
        }
        return;
    }
    if step.kind == STEP_TYPE {
        let ts = sc_str(sc, step.text_span);
        if sc.sub_frame < ts.len {
            let ch = ts[sc.sub_frame];
            let s1 = ts[sc.sub_frame..sc.sub_frame + 1];
            let code = key_code(s1);
            events.push(ev_make(EV_KEY_DOWN, code, 0.0, 0.0, 0.0));
            events.push(ev_make(EV_TEXT_INPUT, (ch as i64) as f32, 0.0, 0.0, 0.0));
            events.push(ev_make(EV_KEY_UP, code, 0.0, 0.0, 0.0));
            sc.sub_frame += 1;
        }
        if sc.sub_frame >= ts.len {
            sc.sub_frame = 0;
            sc.pos += 1;
        }
        return;
    }
    if step.kind == STEP_MOVE {
        sc.cur_x = step.a * scale;
        sc.cur_y = step.b * scale;
        events.push(ev_make(EV_POINTER_MOVE, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_GLIDE {
        if sc.sub_frame == 0 {
            sc.glide_x0 = sc.cur_x;
            sc.glide_y0 = sc.cur_y;
        }
        sc.sub_frame += 1;
        let t = (sc.sub_frame as f64) / (step.count as f64);
        let smooth = t * t * (3.0 - 2.0 * t);
        let tx = step.a * scale;
        let ty = step.b * scale;
        sc.cur_x = sc.glide_x0 + (tx - sc.glide_x0) * smooth;
        sc.cur_y = sc.glide_y0 + (ty - sc.glide_y0) * smooth;
        events.push(ev_make(EV_POINTER_MOVE, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
        if sc.sub_frame >= step.count {
            sc.sub_frame = 0;
            sc.pos += 1;
        }
        return;
    }
    if step.kind == STEP_CLICK {
        sc.cur_x = step.a * scale;
        sc.cur_y = step.b * scale;
        if sc.sub_frame == 0 {
            events.push(ev_make(EV_POINTER_MOVE, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
            events.push(ev_make(EV_POINTER_DOWN, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
            sc.sub_frame = 1;
        } else {
            events.push(ev_make(EV_POINTER_UP, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
            sc.sub_frame = 0;
            sc.pos += 1;
        }
        return;
    }
    if step.kind == STEP_PRESS {
        events.push(ev_make(EV_POINTER_DOWN, step.a as! f32, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_RELEASE {
        events.push(ev_make(EV_POINTER_UP, step.a as! f32, sc.cur_x as! f32, sc.cur_y as! f32, 0.0));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_WHEEL {
        if step.count != 0 {
            sc.cur_x = step.b * scale;
            sc.cur_y = step.c * scale;
        }
        events.push(ev_make(EV_WHEEL, 0.0, sc.cur_x as! f32, sc.cur_y as! f32, step.a as! f32));
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_SHOT {
        sc.has_shot = true;
        sc.shot_name.append(sc_str(sc, step.text_span));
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
    if step.kind == STEP_REWIND {
        sc.rewind_frames = step.count;
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_PAUSE {
        sc.paused = true;
        sc.pos += 1;
        return;
    }
    if step.kind == STEP_RESUME {
        sc.paused = false;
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
