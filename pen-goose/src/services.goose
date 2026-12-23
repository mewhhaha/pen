// Live session services. Answers enter the next input frame and are replayed as data.
import std;
import os;
import json;
import json_parse;
import math_ext;
import protocol;
import text_util;
import packets;
import assets;
import noise;
import report_queue;
import locale;
import display;
import window_wire;
import binary;
import guest;

// =========================================================================
// Actions & Bindings (`service::INPUT`)
// =========================================================================


struct ActionBinding {
    source: i64,
    code: u32,
    scale: f32,
}

fn binding_read(vals: const f32[:], off: i64) -> ActionBinding, bool {
    var b = ActionBinding { source: 0, code: 0, scale: 0.0 };
    if off + 3 > vals.len { return b, false; }
    let src, ok0 = whole_nonneg(vals[off]);
    let code, ok1 = whole_nonneg(vals[off + 1]);
    let sc = vals[off + 2];
    if !ok0 || !ok1 || src > 3 || !is_finite_f32(sc) { return b, false; }
    if src == INPUT_SOURCE_PAD_BUTTON && code >= GAMEPAD_BUTTON_COUNT { return b, false; }
    if src == INPUT_SOURCE_PAD_AXIS && code >= GAMEPAD_AXIS_COUNT { return b, false; }
    b.source = src;
    b.code = code as! u32;
    b.scale = sc;
    return b, true;
}

// =========================================================================
// Locale & Captions entries
// =========================================================================

struct CaptionDef {
    sound_start: i64,
    sound_len: i64,
    text_start: i64,
    text_len: i64,
    seconds: f64,
}

struct CaptionShowing {
    text_start: i64,
    text_len: i64,
    until: f64,
}

// =========================================================================
// Canonical HostServices (`root struct`)
// =========================================================================

struct StoredBindings {
    name_start: i64,
    name_len: i64,
    start: i64,
    count: i64,
}

root struct HostServices {
    reports_dir: u8[>..] = [],
    clipboard: bool = false,
    urls: bool = false,
    display: bool = false,
    display_dirty: bool = false,
    display_choice: WindowChoice = WindowChoice {},
    steam: bool = false,
    workshop_scene: u8[>..] = [],
    workshop_pending: i64 = 0,
    device_epoch: u32 = 0,
    clipboard_waiting: i64 = 0,
    calls: i64 = 0,
    log_enabled: bool = false,

    // Platform
    os_name: u8[>..] = [],
    locale_tag: u8[>..] = [],
    has_locale_tag: bool = false,
    device_name: u8[>..] = [],
    handheld: bool = false,

    // EnginePreferences
    pref_color_filter: i64 = 0,
    pref_filter_strength: f32 = 1.0,
    pref_text_scale: f32 = 1.0,
    pref_reduced_motion: bool = false,
    replay_preferences: bool = true,
    game_preferences: f32[>..] = [],
    graphics_preset: EventRecord[>..] = [],
    // Opt-in pair of game preferences. The following input-only index
    // reports the number of supported switches, even on a fresh profile.
    ray_base: i64 = -1, ray_count: i64 = 0,
    ray_values: f32[2] = [0.0,0.0],
    engine_dirty: bool = false,
    simulate: i64 = -1,
    actions_dirty: bool = false,
    displaced: StoredBindings[>..] = [],

    // Actions (service::INPUT)
    act_declared: bool[>..] = [],
    act_kind: i64[>..] = [],
    act_name_start: i64[>..] = [],
    act_name_len: i64[>..] = [],
    act_name_pool: u8[>..] = [],
    act_def_start: i64[>..] = [],
    act_def_len: i64[>..] = [],
    act_has_custom: bool[>..] = [],
    act_cust_start: i64[>..] = [],
    act_cust_len: i64[>..] = [],
    act_sent: f32[>..] = [],
    act_external: f32[>..] = [],
    act_bindings: ActionBinding[>..] = [],
    held_keys: u32[>..] = [],
    held_buttons: u32[>..] = [],
    pad_buttons: f32[>..] = [],
    pad_axes: f32[>..] = [],
    has_capture: bool = false,
    cap_req: u32 = 0,
    cap_action: i64 = 0,
    cap_slot: i64 = 0,

    // Locale (service::LOCALE)
    has_locales: bool = false,
    active_locale: u8[>..] = [],
    normalized_locale: u8[>..] = [],
    loc_entries: LocaleEntry[>..] = [],
    loc_pool: u8[>..] = [],

    // Captions (service::CAPTIONS)
    has_captions: bool = false,
    cap_defs: CaptionDef[>..] = [],
    cap_pool: u8[>..] = [],
    cap_showing: CaptionShowing[>..] = [],
    cap_voice_ids: u32[>..] = [],
    cap_voice_clips: u32[>..] = [],
    cap_clock_s: f64 = 0.0,

    // Queued canonical answer events for next live frame
    pending_answers: EventRecord[>..] = [],
}

fn services_load_captions(svcs: HostServices&, path: const u8[:]) {
    var raw: u8[>..] = [];
    if !read_file(path, raw) { return; }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = parse_json(raw, doc, dec);
    if perr.len > 0 || !root || !json_is_obj(root) { return; }
    var cur = root.first;
    while cur {
        let k = cur.key;
        var txt: u8[>..] = [];
        var secs: f64 = 3.0;
        var ok = false;
        let sv, is_s = json::as_string(cur);
        if is_s {
            txt.append(sv);
            ok = true;
        } else if json_is_obj(cur) {
            let tv = json::member(cur, "text");
            if tv {
                let ts, tok = json::as_string(tv);
                if tok {
                    txt.append(ts);
                    ok = true;
                    let secn = json::member(cur, "seconds");
                    if secn {
                        let s, sok = json::as_f64(secn);
                        if sok && s > 0.0 { secs = s; }
                    }
                }
            }
        }
        if ok {
            let ss = svcs.cap_pool.len;
            svcs.cap_pool.append(k);
            let ts = svcs.cap_pool.len;
            svcs.cap_pool.append(txt);
            svcs.cap_defs.push(CaptionDef {
                sound_start: ss, sound_len: k.len,
                text_start: ts, text_len: txt.len,
                seconds: secs,
            });
        }
        cur .= cur.next;
    }
    svcs.has_captions = svcs.cap_defs.len > 0;
}

// Native players set the same OS and architecture string for reports
// and platform queries. A standalone Linux ELF needs no launcher.
fn platform_os() -> const u8[:] {
    var system: u8[>..] = [];
    if env("PEN_REPORT_SYSTEM",system) {
        if starts_with(system,"windows ") { return "windows"; }
        if starts_with(system,"macos ") { return "macos"; }
    }
    return "linux";
}

fn services_init(svcs: HostServices&, assets_dir: const u8[:], browser: bool) {
    svcs.calls = 0;
    svcs.replay_preferences = true;
    var env_log: u8[>..] = [];
    svcs.log_enabled = env("PEN_SERVICES_LOG", env_log);

    svcs.os_name.clear();
    svcs.os_name.append(if browser { "web" } else { platform_os() });
    var deck: u8[>..] = [];
    svcs.handheld = env("SteamDeck", deck) && str_eq(deck, "1");
    if browser { svcs.device_name.append("browser"); }
    else if svcs.handheld { svcs.device_name.append("Steam Deck"); }
    else { svcs.device_name.append("desktop"); }

    // PLATFORM reports the system locale. PEN_LOCALE only selects translations.
    let names: const u8[:][3] = ["LC_ALL", "LC_MESSAGES", "LANG"];
    var system: u8[>..] = [];
    for key in names {
        if env(key, system) && system.len > 0 { break; }
    }
    for ch in system {
        if ch == '.' || ch == '@' { break; }
        if ch == '_' { svcs.locale_tag.push('-'); }
        else if ch == '-' || (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') ||
                (ch >= '0' && ch <= '9') { svcs.locale_tag.push(ch); }
        else { svcs.locale_tag.clear(); break; }
    }
    if str_eq(svcs.locale_tag, "C") || str_eq(svcs.locale_tag, "POSIX") {
        svcs.locale_tag.clear();
    }
    svcs.has_locale_tag = svcs.locale_tag.len > 0;

    // Initialize actions slots
    svcs.act_declared.resize(MAX_ACTIONS, false);
    svcs.act_kind.resize(MAX_ACTIONS, 0);
    svcs.act_name_start.resize(MAX_ACTIONS, 0);
    svcs.act_name_len.resize(MAX_ACTIONS, 0);
    svcs.act_def_start.resize(MAX_ACTIONS, 0);
    svcs.act_def_len.resize(MAX_ACTIONS, 0);
    svcs.act_has_custom.resize(MAX_ACTIONS, false);
    svcs.act_cust_start.resize(MAX_ACTIONS, 0);
    svcs.act_cust_len.resize(MAX_ACTIONS, 0);
    svcs.act_sent.resize(MAX_ACTIONS, 0.0);
    svcs.act_external.resize(MAX_ACTIONS, 0.0);
    svcs.pad_buttons.resize(MAX_GAMEPADS * GAMEPAD_BUTTON_COUNT, 0.0);
    svcs.pad_axes.resize(MAX_GAMEPADS * GAMEPAD_AXIS_COUNT, 0.0);

    services_reload_text(svcs,assets_dir);
}

fn services_reload_text(svcs: HostServices&, assets_dir: const u8[:]) {
    svcs.active_locale.clear();
    svcs.normalized_locale.clear();
    svcs.loc_pool.clear();
    svcs.loc_entries.clear();
    svcs.has_captions = false;
    svcs.cap_defs.clear();
    svcs.cap_pool.clear();
    svcs.cap_showing.clear();
    svcs.cap_voice_ids.clear();
    svcs.cap_voice_clips.clear();
    // Load optional string tables beside assets_dir (<parent>/text.json + locales/<tag>.json)
    let parent = path_dir(assets_dir);
    if parent.len > 0 {
        var requested: u8[>..] = [];
        if !env("PEN_LOCALE",requested) || requested.len == 0 { requested.append(svcs.locale_tag); }
        svcs.has_locales = load_locale(parent,requested,svcs.active_locale,svcs.normalized_locale,
                                      svcs.loc_pool,svcs.loc_entries);
    }

    // Load optional captions.json inside assets_dir
    var cap_path: u8[>..] = [];
    path_join(assets_dir, "captions.json", cap_path);
    if file_exists(cap_path) {
        services_load_captions(svcs, cap_path);
    }
}

fn services_forget(svcs: HostServices&) {
    svcs.replay_preferences = true;
    svcs.pending_answers.clear();
    svcs.device_epoch += 1;
    svcs.clipboard_waiting = 0;
    svcs.cap_voice_ids.clear();
    svcs.cap_voice_clips.clear();
}

fn services_take_preferences(svcs: HostServices&, out: EventRecord[>..]&) {
    if svcs.replay_preferences {
        if svcs.game_preferences.len == 0 { out.append(svcs.graphics_preset); }
        for value, i in svcs.game_preferences {
            if svcs.ray_base >= 0 && i >= svcs.ray_base && i <= svcs.ray_base+2 { continue; }
            out.push(ev_make(EV_PREFERENCE, i as f32, value, 0.0, 0.0));
        }
        if svcs.ray_base >= 0 {
            for value, i in svcs.ray_values {
                out.push(ev_make(EV_PREFERENCE,(svcs.ray_base+i) as f32,value,0.0,0.0));
            }
            out.push(ev_make(EV_PREFERENCE,(svcs.ray_base+2) as f32,svcs.ray_count as f32,0.0,0.0));
        }
        let values: f32[4] = [svcs.pref_color_filter as f32, svcs.pref_filter_strength,
                              svcs.pref_text_scale, if svcs.pref_reduced_motion { 1.0 } else { 0.0 }];
        for i in 4 {
            out.push(ev_make(EV_PREFERENCE, (ENGINE_PREFERENCES + i) as f32, values[i], 0.0, 0.0));
        }
        svcs.replay_preferences = false;
    }
}

fn services_take_answers(svcs: HostServices&, out: EventRecord[>..]&) {
    out.append(svcs.pending_answers);
    svcs.pending_answers.clear();
}

// =========================================================================
// Actions live input mapping (`Actions::map`)
// =========================================================================

fn held_set(list: u32[>..]&, code: u32, down: bool) {
    var i: i64 = 0;
    while i < list.len {
        if list[i] == code {
            list[i] = list[list.len - 1];
            list.resize(list.len - 1, 0);
        } else {
            i += 1;
        }
    }
    if down {
        list.push(code);
    }
}

fn held_contains(list: const u32[:], code: u32) -> bool {
    for v in list {
        if v == code { return true; }
    }
    return false;
}

fn action_read_binding(svcs: const HostServices&, b: ActionBinding) -> f32 {
    if b.source == INPUT_SOURCE_KEY {
        return if held_contains(svcs.held_keys, b.code) { 1.0 } else { 0.0 };
    }
    if b.source == INPUT_SOURCE_MOUSE {
        return if held_contains(svcs.held_buttons, b.code) { 1.0 } else { 0.0 };
    }
    if b.source == INPUT_SOURCE_PAD_BUTTON {
        var best: f32 = 0.0;
        let idx = b.code as i64;
        if idx >= 0 && idx < GAMEPAD_BUTTON_COUNT {
            for p in MAX_GAMEPADS {
                let v = svcs.pad_buttons[p * GAMEPAD_BUTTON_COUNT + idx];
                if v > best { best = v; }
            }
        }
        return best;
    }
    if b.source == INPUT_SOURCE_PAD_AXIS {
        var best: f32 = 0.0;
        let idx = b.code as i64;
        if idx >= 0 && idx < GAMEPAD_AXIS_COUNT {
            for p in MAX_GAMEPADS {
                let v = svcs.pad_axes[p * GAMEPAD_AXIS_COUNT + idx];
                let av = if v < 0.0 { -v } else { v };
                let ab = if best < 0.0 { -best } else { best };
                if av > ab { best = v; }
            }
        }
        return best;
    }
    return 0.0;
}

fn action_eval(svcs: const HostServices&, idx: i64) -> f32 {
    if idx < 0 || idx >= MAX_ACTIONS || !svcs.act_declared[idx] { return 0.0; }
    let bs = if svcs.act_has_custom[idx] { svcs.act_cust_start[idx] } else { svcs.act_def_start[idx] };
    let bl = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { svcs.act_def_len[idx] };
    if svcs.act_kind[idx] == 0 {
        if svcs.act_external[idx] >= 0.5 { return 1.0; }
        for k in bl {
            let b = svcs.act_bindings[bs + k];
            if action_read_binding(svcs, b) * b.scale >= 0.5 {
                return 1.0;
            }
        }
        return 0.0;
    }
    var sum: f32 = 0.0;
    for k in bl {
        let b = svcs.act_bindings[bs + k];
        sum += action_read_binding(svcs, b) * b.scale;
    }
    sum += svcs.act_external[idx];
    if sum < -1.0 { sum = -1.0; }
    if sum > 1.0 { sum = 1.0; }
    return sum;
}

fn action_bind_slot(svcs: HostServices&, idx: i64, slot: i64, b: ActionBinding) -> bool {
    if idx < 0 || idx >= MAX_ACTIONS || !svcs.act_declared[idx] { return false; }
    let old_s = if svcs.act_has_custom[idx] { svcs.act_cust_start[idx] } else { svcs.act_def_start[idx] };
    let old_l = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { svcs.act_def_len[idx] };
    if slot < 0 || slot > old_l || slot >= MAX_ACTION_BINDINGS { return false; }
    let new_s = svcs.act_bindings.len;
    for k in old_l {
        if k == slot { svcs.act_bindings.push(b); }
        else { svcs.act_bindings.push(svcs.act_bindings[old_s + k]); }
    }
    if slot == old_l {
        svcs.act_bindings.push(b);
    }
    svcs.act_has_custom[idx] = true;
    svcs.act_cust_start[idx] = new_s;
    svcs.act_cust_len[idx] = svcs.act_bindings.len - new_s;
    svcs.actions_dirty = true;
    return true;
}

fn actions_map_events(svcs: HostServices&, events: EventRecord[>..]&) {
    if events.len == 0 { return; }
    var any_declared = false;
    for i in MAX_ACTIONS {
        if svcs.act_declared[i] { any_declared = true; break; }
    }
    var out: EventRecord[>..] = [];
    // External readings enter before keyboard/gamepad changes and combine
    // with local bindings. Only send the resulting transitions to the guest.
    if svcs.steam {
        for ev in events {
            if ev.a != EV_ACTION || ev.d != INPUT_DEVICE_STEAM { continue; }
            let idx,ok = whole_nonneg(ev.b);
            if !ok || idx >= MAX_ACTIONS || !svcs.act_declared[idx] || !is_finite_f32(ev.c) { continue; }
            if svcs.act_external[idx] == ev.c { continue; }
            svcs.act_external[idx] = ev.c;
            let value = action_eval(svcs,idx);
            if svcs.act_sent[idx] != value {
                svcs.act_sent[idx] = value;
                out.push(ev_make(EV_ACTION,ev.b,value,ev.d,0.0));
            }
        }
    }
    for ev in events {
        let tag = ev.a as i64;
        if svcs.steam && tag == EV_ACTION && ev.d == INPUT_DEVICE_STEAM { continue; }
        // Handle pending rebind capture
        if svcs.has_capture {
            var got_cap = false;
            var cancelled = false;
            var cap_b = ActionBinding { source: 0, code: 0, scale: 1.0 };
            if tag == EV_KEY_DOWN {
                let kc = ev.b as! u32;
                if kc == (KEY_ESCAPE as! u32) { // Escape
                    cancelled = true;
                    got_cap = true;
                } else {
                    cap_b = ActionBinding { source: INPUT_SOURCE_KEY, code: kc, scale: 1.0 };
                    got_cap = true;
                }
            } else if tag == EV_POINTER_DOWN {
                cap_b = ActionBinding { source: INPUT_SOURCE_MOUSE, code: ev.b as! u32, scale: 1.0 };
                got_cap = true;
            } else if tag == EV_GAMEPAD_BUTTON && ev.e == 1.0 {
                cap_b = ActionBinding { source: INPUT_SOURCE_PAD_BUTTON, code: ev.b as! u32, scale: 1.0 };
                got_cap = true;
            } else if tag == EV_GAMEPAD_AXIS && (ev.d >= 0.5 || ev.d <= -0.5) {
                let sgn: f32 = if ev.d < 0.0 { -1.0 } else { 1.0 };
                cap_b = ActionBinding { source: INPUT_SOURCE_PAD_AXIS, code: ev.b as! u32, scale: sgn };
                got_cap = true;
            }
            if got_cap {
                svcs.has_capture = false;
                var empty_v: f32[>..] = [];
                if !cancelled && action_bind_slot(svcs, svcs.cap_action, svcs.cap_slot, cap_b) {
                    var bv: f32[>..] = [];
                    bv.push(cap_b.source as f32);
                    bv.push(cap_b.code as f32);
                    bv.push(cap_b.scale);
                    push_service_answer_events(svcs.cap_req, SERVICE_STATUS_OK, svcs.cap_slot as f32, bv, svcs.pending_answers);
                } else {
                    push_service_answer_events(svcs.cap_req, SERVICE_STATUS_FAILED, 0.0, empty_v, svcs.pending_answers);
                }
                out.push(ev);
                continue;
            }
        }

        // Update held state
        var dev: i64 = -1;
        if tag == EV_KEY_DOWN {
            held_set(svcs.held_keys, ev.b as! u32, true);
            dev = INPUT_DEVICE_KEYBOARD;
        } else if tag == EV_KEY_UP {
            held_set(svcs.held_keys, ev.b as! u32, false);
            dev = INPUT_DEVICE_KEYBOARD;
        } else if tag == EV_POINTER_DOWN {
            held_set(svcs.held_buttons, ev.b as! u32, true);
            dev = INPUT_DEVICE_KEYBOARD;
        } else if tag == EV_POINTER_UP {
            held_set(svcs.held_buttons, ev.b as! u32, false);
            dev = INPUT_DEVICE_KEYBOARD;
        } else if tag == EV_GAMEPAD_BUTTON {
            let btn = ev.b as i64;
            let pidx = ev.c as i64;
            if btn >= 0 && btn < GAMEPAD_BUTTON_COUNT && pidx >= 0 && pidx < MAX_GAMEPADS {
                svcs.pad_buttons[pidx * GAMEPAD_BUTTON_COUNT + btn] = ev.d;
                dev = INPUT_DEVICE_GAMEPAD;
            }
        } else if tag == EV_GAMEPAD_AXIS {
            let ax = ev.b as i64;
            let pidx = ev.c as i64;
            if ax >= 0 && ax < GAMEPAD_AXIS_COUNT && pidx >= 0 && pidx < MAX_GAMEPADS {
                svcs.pad_axes[pidx * GAMEPAD_AXIS_COUNT + ax] = ev.d;
                dev = INPUT_DEVICE_GAMEPAD;
            }
        } else if tag == EV_FOCUS_LOST {
            svcs.held_keys.clear();
            svcs.held_buttons.clear();
            dev = INPUT_DEVICE_KEYBOARD;
        }
        out.push(ev);
        if any_declared && dev >= 0 {
            for idx in MAX_ACTIONS {
                if svcs.act_declared[idx] {
                    let nv = action_eval(svcs, idx);
                    if nv != svcs.act_sent[idx] {
                        svcs.act_sent[idx] = nv;
                        out.push(ev_make(EV_ACTION, idx as f32, nv, dev as f32, 0.0));
                    }
                }
            }
        }
    }
    events.clear();
    for ev in out { events.push(ev); }
}

// =========================================================================
// Captions per-frame update
// =========================================================================

fn captions_show_def(svcs: HostServices&, def_idx: i64) {
    let cd = svcs.cap_defs[def_idx];
    let until = svcs.cap_clock_s + cd.seconds;
    let txt = svcs.cap_pool[cd.text_start..cd.text_start + cd.text_len];
    for i in svcs.cap_showing.len {
        let sh = svcs.cap_showing[i];
        if str_eq(svcs.cap_pool[sh.text_start..sh.text_start + sh.text_len], txt) {
            var newest = sh;
            if until > newest.until { newest.until = until; }
            for j in i + 1..svcs.cap_showing.len {
                svcs.cap_showing[j - 1] = svcs.cap_showing[j];
            }
            svcs.cap_showing[svcs.cap_showing.len - 1] = newest;
            return;
        }
    }
    let ts = cd.text_start;
    svcs.cap_showing.push(CaptionShowing { text_start: ts, text_len: txt.len, until: until });
}

fn active_captions(svcs: const HostServices&,active_txt: u8[>..]&) -> i64 {
    var cnt: i64 = 0;
    var i = svcs.cap_showing.len - 1;
    while i >= 0 {
        let sh = svcs.cap_showing[i];
        if sh.until > svcs.cap_clock_s {
            if cnt > 0 { active_txt.push('\n'); }
            active_txt.append(svcs.cap_pool[sh.text_start..sh.text_start + sh.text_len]);
            cnt += 1;
        }
        i -= 1;
    }
    return cnt;
}

fn captions_find_sound(svcs: const HostServices&, cat: const Catalog&, clip: i64) -> i64 {
    if clip < 0 || clip >= cat.sounds.len { return -1; }
    let key = catalog_str(cat, cat.sounds[clip]);
    for i in svcs.cap_defs.len {
        let cd = svcs.cap_defs[i];
        if str_eq(svcs.cap_pool[cd.sound_start..cd.sound_start + cd.sound_len], key) {
            return i;
        }
    }
    return -1;
}

fn services_rendered(
    svcs: HostServices&,
    pkt: const f32[:],
    lay: const PacketLayout&,
    cat: const Catalog&,
    dt: f64,
) {
    svcs.cap_clock_s += dt;
    if !svcs.has_captions || !lay.valid { return; }
    for si in lay.sounds_count {
        let base = lay.sounds_start + si * SOUND_FLOATS;
        let clip = pkt[base + LANE_SOUND_CLIP] as i64;
        let di = captions_find_sound(svcs, cat, clip);
        if di >= 0 { captions_show_def(svcs, di); }
    }
    var next_ids: u32[>..] = [];
    var next_clips: u32[>..] = [];
    for vi in lay.voices_count {
        let base = lay.voices_start + vi * VOICE_FLOATS;
        let vid = pkt[base + LANE_VOICE_ID] as! u32;
        let vclip = pkt[base + LANE_VOICE_CLIP] as! u32;
        var prev_clip: i64 = -1;
        for oi in svcs.cap_voice_ids.len {
            if svcs.cap_voice_ids[oi] == vid {
                prev_clip = svcs.cap_voice_clips[oi] as i64;
                break;
            }
        }
        if prev_clip != (vclip as i64) {
            let di = captions_find_sound(svcs, cat, vclip as i64);
            if di >= 0 { captions_show_def(svcs, di); }
        }
        next_ids.push(vid);
        next_clips.push(vclip);
    }
    svcs.cap_voice_ids.clear();
    svcs.cap_voice_clips.clear();
    for k in next_ids.len {
        svcs.cap_voice_ids.push(next_ids[k]);
        svcs.cap_voice_clips.push(next_clips[k]);
    }
    // Prune expired captions
    var kept: CaptionShowing[>..] = [];
    for sh in svcs.cap_showing {
        if sh.until > svcs.cap_clock_s { kept.push(sh); }
    }
    svcs.cap_showing.clear();
    for sh in kept { svcs.cap_showing.push(sh); }
}

// =========================================================================
// Canonical Service Request Answering (`Services::answer`)
// =========================================================================

fn set_engine_preference(s: HostServices&, p: i64, v: f32) -> f32, bool {
    if !is_finite_f32(v) { return 0.0, false; }
    if p == ENGINE_PREFERENCE_COLOR_FILTER {
        let kind, ok = whole_nonneg(v);
        if !ok || kind >= COLOR_FILTER_COUNT { return 0.0, false; }
        s.pref_color_filter = kind;
        return v, true;
    }
    if p == ENGINE_PREFERENCE_FILTER_STRENGTH {
        s.pref_filter_strength = clamp_f32(v, 0.0, 1.0);
        return s.pref_filter_strength, true;
    }
    if p == ENGINE_PREFERENCE_TEXT_SCALE {
        s.pref_text_scale = clamp_f32(v, 1.0, 2.0);
        return s.pref_text_scale, true;
    }
    if p == ENGINE_PREFERENCE_REDUCED_MOTION {
        s.pref_reduced_motion = v >= 0.5;
        return if s.pref_reduced_motion { 1.0 } else { 0.0 }, true;
    }
    return 0.0, false;
}

// Bindings follow the action name across reordering. A displaced action
// may be declared later in the same frame at another index.
fn action_redeclare(s: HostServices&, idx: i64, name: const u8[:]) {
    s.actions_dirty = true;
    let old = s.act_name_start[idx];
    if s.act_declared[idx] && str_eq(s.act_name_pool[old..old+s.act_name_len[idx]], name) { return; }
    if s.act_has_custom[idx] {
        s.displaced.push(StoredBindings {
            name_start: old, name_len: s.act_name_len[idx],
            start: s.act_cust_start[idx], count: s.act_cust_len[idx],
        });
    }
    s.act_has_custom[idx] = false;
    for i in MAX_ACTIONS {
        let k = s.act_name_start[i];
        if s.act_declared[i] && str_eq(s.act_name_pool[k..k+s.act_name_len[i]], name) {
            s.act_has_custom[idx] = s.act_has_custom[i];
            s.act_cust_start[idx] = s.act_cust_start[i];
            s.act_cust_len[idx] = s.act_cust_len[i];
            return;
        }
    }
    for entry, i in s.displaced {
        let k = entry.name_start;
        if str_eq(s.act_name_pool[k..k+entry.name_len], name) {
            s.act_has_custom[idx] = true;
            s.act_cust_start[idx] = entry.start;
            s.act_cust_len[idx] = entry.count;
            s.displaced[i].name_len = 0;
            return;
        }
    }
}

// Only live, opted-in desktop sessions issue device requests. Replay already
// carries the answer and any pasted code points in the recorded events.
// Match the session's web address policy. The limit is UTF-8 bytes,
// while controls and Unicode whitespace are tested on scalar values.
fn openable_url(vals: const f32[:], address: u8[>..]&) -> bool {
    if vals.len > WINDOW_URL_BYTES { return false; }
    codepoints_to_utf8(vals,address);
    if address.len > WINDOW_URL_BYTES || !((address.len >= 7 && address[..7] == "http://") ||
                                           (address.len >= 8 && address[..8] == "https://")) { return false; }
    for value in vals {
        let c,ok = whole_nonneg(value);
        if !ok { continue; } // Converted to the replacement character.
        if c <= 32 || c == 34 || (c >= 127 && c <= 160) || c == 0x1680 ||
           (c >= 0x2000 && c <= 0x200a) || c == 0x2028 || c == 0x2029 ||
           c == 0x202f || c == 0x205f || c == 0x3000 { return false; }
    }
    return true;
}

fn workshop_poll(s: HostServices&) -> bool {
    send_word(WINDOW_WORKSHOP_POLL);
    var bytes: u8[>..] = [];
    if !read_exact(bytes,4) { return false; }
    let count = binary::u32le(bytes,0) as i64;
    if count > s.workshop_pending { return false; }
    for i in count {
        if !read_exact(bytes,20) { return false; }
        let epoch = binary::u32le(bytes,0);
        let id = binary::u32le(bytes,4);
        let status = binary::u32le(bytes,8) as i64;
        let legal = binary::u32le(bytes,12) as f32;
        let n = binary::u32le(bytes,16) as i64;
        if n > 20 || !read_exact(bytes,n) { return false; }
        if epoch == s.device_epoch {
            var values: f32[>..] = [];
            utf8_to_codepoints(bytes,values);
            push_service_answer_events(id,status,legal,values,s.pending_answers);
        }
    }
    s.workshop_pending -= count;
    return true;
}

fn workshop_install(path: const u8[:], scene: const u8[:]) -> bool {
    var state: f32[>..] = [];
    var error: u8[>..] = [];
    let _,valid = decode_save_file(scene,state,error);
    return valid && ensure_directory(path_dir(path)) && write_file_atomic(path,scene);
}

fn steam_answer(s: HostServices&, req: ServiceReqEntry, values: const f32[:], out: f32[>..]&) -> i64,f32 {
    if !s.steam { return SERVICE_STATUS_UNAVAILABLE,0.0; }
    let op = req.operation;
    let a = req.a;
    var bytes: u8[>..] = [];
    binary::write_u32le(bytes,WINDOW_STEAM);
    binary::write_u32le(bytes,op as u32);
    binary::write_u32le(bytes,binary::bits_of_f32(a));
    binary::write_u32le(bytes,values.len as u32);
    for v in values { binary::write_u32le(bytes,binary::bits_of_f32(v)); }
    if op >= STEAM_OP_WORKSHOP_PUBLISH && op <= STEAM_OP_WORKSHOP_USE {
        var scene: u8[>..] = [];
        if op == STEAM_OP_WORKSHOP_PUBLISH {
            if !read_file(s.workshop_scene,scene) || scene.len > WORKSHOP_SCENE_LIMIT { scene.clear(); }
        }
        binary::write_u32le(bytes,s.device_epoch);
        binary::write_u32le(bytes,req.request_id);
        binary::write_u32le(bytes,binary::bits_of_f32(req.b));
        binary::write_u32le(bytes,scene.len as u32);
        bytes.append(scene);
    }
    write_stdout(bytes);
    flush_stdout();
    if !read_exact(bytes,12) { return SERVICE_STATUS_FAILED,0.0; }
    let status = binary::u32le(bytes,0) as i64;
    let value = binary::f32_of_bits(binary::u32le(bytes,4));
    let n = binary::u32le(bytes,8) as i64;
    if n > MAX_SERVICE_DATA || !read_exact(bytes,n) { return SERVICE_STATUS_FAILED,0.0; }
    utf8_to_codepoints(bytes,out);
    if op == STEAM_OP_WORKSHOP_USE {
        if !read_exact(bytes,4) { return SERVICE_STATUS_FAILED,0.0; }
        let size = binary::u32le(bytes,0) as i64;
        if size > WORKSHOP_SCENE_LIMIT || !read_exact(bytes,size) ||
           (status == SERVICE_STATUS_OK && !workshop_install(s.workshop_scene,bytes)) {
            out.clear();
            return SERVICE_STATUS_FAILED,0.0;
        }
    }
    return status,value;
}

fn url_answer(enabled: bool, op: i64, vals: const f32[:]) -> i64 {
    if !enabled { return SERVICE_STATUS_UNAVAILABLE; }
    if op != URL_OP_OPEN { return SERVICE_STATUS_UNKNOWN; }
    var bytes: u8[>..] = [];
    if !openable_url(vals,bytes) { return SERVICE_STATUS_FAILED; }
    send_word(WINDOW_URL);
    send_word(bytes.len as u32);
    write_stdout(bytes);
    flush_stdout();
    if !read_exact(bytes,4) || binary::u32le(bytes,0) == 0 { return SERVICE_STATUS_UNAVAILABLE; }
    return SERVICE_STATUS_OK;
}

fn clipboard_answer(enabled: bool, op: i64, vals: const f32[:], out: f32[>..]&) -> i64 {
    if op != CLIPBOARD_OP_COPY && op != CLIPBOARD_OP_PASTE { return SERVICE_STATUS_UNKNOWN; }
    if !enabled { return SERVICE_STATUS_UNAVAILABLE; }
    var bytes: u8[>..] = [];
    if op == CLIPBOARD_OP_COPY {
        codepoints_to_utf8(vals,bytes);
        if contains(bytes,0) || bytes.len > WINDOW_CLIPBOARD_BYTES { return SERVICE_STATUS_FAILED; }
        send_word(WINDOW_COPY);
        send_word(bytes.len as u32);
        write_stdout(bytes);
        flush_stdout();
    } else { send_word(WINDOW_PASTE); }
    if !read_exact(bytes,4) { return SERVICE_STATUS_FAILED; }
    let n = binary::u32le(bytes,0) as i64;
    if n > WINDOW_CLIPBOARD_BYTES { return SERVICE_STATUS_FAILED; }
    if op == CLIPBOARD_OP_PASTE {
        if !read_exact(bytes,n) { return SERVICE_STATUS_FAILED; }
        utf8_to_codepoints(bytes,out);
    }
    return SERVICE_STATUS_OK;
}

// Keep the device exchange synchronous. The reply is queued in the same
// order as other services and only appears as input on the next live tick.
fn window_display(apply: bool, choice: WindowChoice, out: f32[>..]&) -> i64,f32 {
    var bytes: u8[>..] = [];
    if apply {
        binary::write_u32le(bytes,WINDOW_DISPLAY_APPLY);
        binary::write_u32le(bytes,choice.mode);
        binary::write_u32le(bytes,choice.width);
        binary::write_u32le(bytes,choice.height);
        write_stdout(bytes);
        flush_stdout();
    } else { send_word(WINDOW_DISPLAY_QUERY); }
    if !read_exact(bytes,12) { return SERVICE_STATUS_FAILED,0.0; }
    let status = binary::u32le(bytes,0) as i64;
    let mode = binary::u32le(bytes,4);
    let count = binary::u32le(bytes,8) as i64;
    if count > MAX_SERVICE_DATA/3 || !read_exact(bytes,count*12) { return SERVICE_STATUS_FAILED,0.0; }
    if status != SERVICE_STATUS_OK { return status,0.0; }
    if mode > 2 || (apply && count != 0) || (!apply && count < 2) { return SERVICE_STATUS_FAILED,0.0; }
    for i in count*3 { out.push(binary::u32le(bytes,i*4) as f32); }
    return SERVICE_STATUS_OK,mode as f32;
}

fn display_answer(svcs: HostServices&, req: ServiceReqEntry, out: f32[>..]&) -> i64,f32 {
    if req.operation == PLATFORM_OP_DISPLAY_QUERY { return window_display(false,WindowChoice {},out); }
    let mode,okm = whole_nonneg(req.a);
    let width,okw = whole_nonneg(req.b);
    let height,okh = whole_nonneg(req.c);
    if !okm || !okw || !okh || mode > 2 { return SERVICE_STATUS_FAILED,0.0; }
    let choice = WindowChoice {mode: mode as u32, width: width as u32, height: height as u32};
    let status,value = window_display(true,choice,out);
    if status == SERVICE_STATUS_OK {
        svcs.display_choice = choice;
        svcs.display_dirty = true;
    }
    return status,value;
}

fn services_answer_one(
    svcs: HostServices&,
    req: ServiceReqEntry,
    vals: const f32[:],
    cat: const Catalog&,
) {
    var ans_vals: f32[>..] = [];
    var status = SERVICE_STATUS_UNKNOWN;
    var val: f32 = 0.0;

    if req.service == SERVICE_CLIPBOARD {
        status = clipboard_answer(svcs.clipboard,req.operation,vals,ans_vals);
        if status == SERVICE_STATUS_OK && req.operation == CLIPBOARD_OP_COPY { val = vals.len as f32; }
    } else if req.service == SERVICE_REPORTS {
        status,val = report_answer(svcs.reports_dir,req.operation,req.a);
    } else if req.service == SERVICE_URL {
        status = url_answer(svcs.urls,req.operation,vals);
        if status == SERVICE_STATUS_OK { val = 1.0; }
    } else if req.service == SERVICE_STEAM {
        status,val = steam_answer(svcs,req,vals,ans_vals);
        if status == WORKSHOP_DEFERRED { svcs.workshop_pending += 1; return; }
    } else if req.service == SERVICE_NOISE {
        status = noise_answer(req, vals, ans_vals);
        val = ans_vals.len as f32;
    } else if req.service == SERVICE_PLATFORM {
        if req.operation == PLATFORM_OP_OS {
            status = SERVICE_STATUS_OK;
            utf8_to_codepoints(svcs.os_name, ans_vals);
        } else if req.operation == PLATFORM_OP_LOCALE {
            if svcs.has_locale_tag {
                status = SERVICE_STATUS_OK;
                utf8_to_codepoints(svcs.locale_tag, ans_vals);
            } else {
                status = SERVICE_STATUS_UNAVAILABLE;
            }
        } else if req.operation == PLATFORM_OP_DEVICE {
            status = SERVICE_STATUS_OK;
            val = if svcs.handheld { 1.0 } else { 0.0 };
            utf8_to_codepoints(svcs.device_name, ans_vals);
        } else if svcs.display && (req.operation == PLATFORM_OP_DISPLAY_QUERY || req.operation == PLATFORM_OP_DISPLAY_APPLY) {
            status,val = display_answer(svcs,req,ans_vals);
        }
    } else if req.service == SERVICE_PREFERENCES {
        if req.operation == PREFERENCES_OP_SET {
            let p, okp = whole_nonneg(req.a);
            let v = req.b;
            let kept, ok = set_engine_preference(svcs, if okp { p } else { -1 }, v);
            if ok {
                svcs.engine_dirty = true;
                status = SERVICE_STATUS_OK;
                val = kept;
            } else { status = SERVICE_STATUS_FAILED; }
        }
    } else if req.service == SERVICE_INPUT {
        let idx, oki = whole_nonneg(req.a);
        let slot, oks = whole_nonneg(req.b);
        if req.operation == INPUT_OP_RESET && oki && idx == MAX_ACTIONS {
            for k in MAX_ACTIONS { svcs.act_has_custom[k] = false; }
            svcs.displaced.clear();
            svcs.actions_dirty = true;
            status = SERVICE_STATUS_OK;
        } else if !oki || idx >= MAX_ACTIONS {
            status = SERVICE_STATUS_FAILED;
        } else if req.operation == INPUT_OP_DECLARE {
            let kind, okk = whole_nonneg(req.b);
            let nlen, okn = whole_nonneg(req.c);
            if !okk || kind > 1 || !okn || nlen == 0 || nlen > vals.len || ((vals.len - nlen) % 3) != 0 {
                status = SERVICE_STATUS_FAILED;
            } else {
                let nb = (vals.len - nlen) / 3;
                if nb > MAX_ACTION_BINDINGS {
                    status = SERVICE_STATUS_FAILED;
                } else {
                    var ok_all = true;
                    let def_s = svcs.act_bindings.len;
                    for bi in nb {
                        let b, bok = binding_read(vals, nlen + bi * 3);
                        if !bok { ok_all = false; break; }
                        svcs.act_bindings.push(b);
                    }
                    if !ok_all {
                        svcs.act_bindings.resize(def_s, ActionBinding { source: 0, code: 0, scale: 0.0 });
                        status = SERVICE_STATUS_FAILED;
                    } else {
                        var nm: u8[>..] = [];
                        codepoints_to_utf8(vals[0..nlen], nm);
                        if svcs.steam {
                            send_word(WINDOW_STEAM_BIND);
                            send_word(idx as u32);
                            send_word(kind as u32);
                            send_word(nm.len as u32);
                            write_stdout(nm);
                            flush_stdout();
                        }
                        action_redeclare(svcs, idx, nm);
                        let ns = svcs.act_name_pool.len;
                        svcs.act_name_pool.append(nm);
                        svcs.act_declared[idx] = true;
                        svcs.act_kind[idx] = kind;
                        svcs.act_name_start[idx] = ns;
                        svcs.act_name_len[idx] = nm.len;
                        svcs.act_def_start[idx] = def_s;
                        svcs.act_def_len[idx] = nb;
                        let cnt = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { nb };
                        status = SERVICE_STATUS_OK;
                        val = cnt as f32;
                    }
                }
            }
        } else if !svcs.act_declared[idx] {
            status = SERVICE_STATUS_FAILED;
        } else if req.operation == INPUT_OP_CAPTURE {
            let cur_l = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { svcs.act_def_len[idx] };
            if !oks || slot > cur_l || slot >= MAX_ACTION_BINDINGS {
                status = SERVICE_STATUS_FAILED;
            } else {
                if svcs.has_capture {
                    var ev0: f32[>..] = [];
                    push_service_answer_events(svcs.cap_req, SERVICE_STATUS_FAILED, 0.0, ev0, svcs.pending_answers);
                }
                svcs.has_capture = true;
                svcs.cap_req = req.request_id;
                svcs.cap_action = idx;
                svcs.cap_slot = slot;
                return; // Answered later on next input event!
            }
        } else if req.operation == INPUT_OP_CANCEL {
            if svcs.has_capture {
                var ev0: f32[>..] = [];
                push_service_answer_events(svcs.cap_req, SERVICE_STATUS_FAILED, 0.0, ev0, svcs.pending_answers);
                svcs.has_capture = false;
            }
            status = SERVICE_STATUS_OK;
        } else if req.operation == INPUT_OP_BIND {
            let b, bok = binding_read(vals, 0);
            if oks && bok && vals.len == 3 && action_bind_slot(svcs, idx, slot, b) {
                status = SERVICE_STATUS_OK;
                val = slot as f32;
                ans_vals.push(b.source as f32);
                ans_vals.push(b.code as f32);
                ans_vals.push(b.scale);
            } else { status = SERVICE_STATUS_FAILED; }
        } else if req.operation == INPUT_OP_UNBIND {
            let old_s = if svcs.act_has_custom[idx] { svcs.act_cust_start[idx] } else { svcs.act_def_start[idx] };
            let old_l = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { svcs.act_def_len[idx] };
            if !oks || slot >= old_l {
                status = SERVICE_STATUS_FAILED;
            } else {
                let new_s = svcs.act_bindings.len;
                for k in old_l {
                    if k != slot { svcs.act_bindings.push(svcs.act_bindings[old_s + k]); }
                }
                svcs.act_has_custom[idx] = true;
                svcs.act_cust_start[idx] = new_s;
                svcs.act_cust_len[idx] = svcs.act_bindings.len - new_s;
                svcs.actions_dirty = true;
                status = SERVICE_STATUS_OK;
            }
        } else if req.operation == INPUT_OP_RESET {
            svcs.act_has_custom[idx] = false;
            svcs.actions_dirty = true;
            status = SERVICE_STATUS_OK;
        } else if req.operation == INPUT_OP_BINDINGS {
            let bs = if svcs.act_has_custom[idx] { svcs.act_cust_start[idx] } else { svcs.act_def_start[idx] };
            let bl = if svcs.act_has_custom[idx] { svcs.act_cust_len[idx] } else { svcs.act_def_len[idx] };
            for k in bl {
                let b = svcs.act_bindings[bs + k];
                ans_vals.push(b.source as f32);
                ans_vals.push(b.code as f32);
                ans_vals.push(b.scale);
            }
            status = SERVICE_STATUS_OK;
            val = bl as f32;
        }
    } else if req.service == SERVICE_LOCALE && svcs.has_locales {
        if req.operation == LOCALE_OP_LANGUAGE {
            status = SERVICE_STATUS_OK;
            val = if is_rtl_language(svcs.normalized_locale) { 1.0 } else { 0.0 };
            utf8_to_codepoints(svcs.active_locale,ans_vals);
        } else if req.operation == LOCALE_OP_PLURAL {
            status = SERVICE_STATUS_OK;
            var number: u8[>..] = [];
            val = locale_count(svcs.normalized_locale,req.a as f64,number) as f32;
        } else if req.operation == LOCALE_OP_TEXT {
            var key: u8[>..] = [];
            codepoints_to_utf8(vals,key);
            let found = locate_text(svcs.loc_pool,svcs.loc_entries,key);
            if found < 0 {
                status = SERVICE_STATUS_UNAVAILABLE;
            } else {
                status = SERVICE_STATUS_OK;
                var text: u8[>..] = [];
                locale_text(svcs.loc_pool,svcs.loc_entries[found],svcs.normalized_locale,req.a as f64,req.b == 1.0,text);
                if locale_display(text,ans_vals) { val = 1.0; }
            }
        }
    } else if req.service == SERVICE_CAPTIONS {
        if req.operation == CAPTIONS_OP_TEXT {
            let clip, okc = whole_nonneg(req.a);
            let di = if okc { captions_find_sound(svcs, cat, clip) } else { -1 };
            if di >= 0 {
                let cd = svcs.cap_defs[di];
                status = SERVICE_STATUS_OK;
                val = cd.seconds as f32;
                utf8_to_codepoints(svcs.cap_pool[cd.text_start..cd.text_start + cd.text_len], ans_vals);
            } else {
                status = SERVICE_STATUS_UNAVAILABLE;
            }
        } else if req.operation == CAPTIONS_OP_ACTIVE {
            var active_txt: u8[>..] = [];
            let cnt = active_captions(svcs,active_txt);
            status = SERVICE_STATUS_OK;
            val = cnt as f32;
            utf8_to_codepoints(active_txt, ans_vals);
        }
    }

    if svcs.log_enabled {
        write_stderr(str("service=", req.service, " op=", req.operation, " request=", req.request_id, " status=", status,"\n"));
    }
    push_service_answer_events(req.request_id, status, val, ans_vals, svcs.pending_answers);
}

fn services_answer_frame<Page>(
    svcs: HostServices&,
    pkt: const f32[:],
    lay: const PacketLayout&,
    cat: const Catalog&,
) {
    if !lay.valid || lay.services_count <= 0 { return; }
    var cur = lay.services_start;
    for _ in lay.services_count {
        let r = service_request(pkt, cur);
        cur = r.vals_start + r.vals_len;
        // Pre-dispatch partition: service::KERNEL never enters generic Services::answer.
        if r.service == SERVICE_KERNEL { continue; }
        svcs.calls += 1;
        let values = pkt[r.vals_start..cur];
        if (r.service == SERVICE_URL || r.service == SERVICE_CLIPBOARD) &&
           Page(svcs,r.service,r.operation,r.request_id,values) { continue; }
        services_answer_one(svcs,r,values,cat);
    }
}
