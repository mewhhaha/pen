// Live session services. Answers enter the next input frame and are replayed as data.
import std;
import os;
import json;
import math_ext;
import protocol;
import text_util;
import packets;
import assets;
import noise;

// =========================================================================
// Helper: ASCII / case / string utilities
// =========================================================================

fn ascii_lower_byte(b: u8) -> u8 {
    if b >= 'A' && b <= 'Z' { return b + 32; }
    return b;
}

fn str_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]) { return false; }
    }
    return true;
}

fn normalize_locale_tag(src: const u8[:], out: u8[>..]&) {
    out.clear();
    for b in src {
        if b == '.' || b == '@' { break; }
        if b == '_' { out.push('-'); }
        else if b == '-' || (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') ||
                (b >= '0' && b <= '9') { out.push(ascii_lower_byte(b)); }
        else { out.clear(); return; }
    }
}

fn fmt_count_str(count: f64, out: u8[>..]&) {
    out.clear();
    var c = count;
    if c < 0.0 {
        out.push('-');
        c = -c;
    }
    // Up to 3 decimal places, trailing zeros dropped (matching pen-runtime::locale::plural).
    let scaled = (c * 1000.0 + 0.5) as i64;
    let whole_part = scaled / 1000;
    var frac_part = scaled % 1000;
    format(out, whole_part);
    if frac_part > 0 {
        out.push('.');
        let d0 = frac_part / 100;
        let d1 = (frac_part / 10) % 10;
        let d2 = frac_part % 10;
        out.push(('0' + d0) as! u8);
        if d1 != 0 || d2 != 0 {
            out.push(('0' + d1) as! u8);
            if d2 != 0 {
                out.push(('0' + d2) as! u8);
            }
        }
    }
}

fn is_rtl_language(tag: const u8[:]) -> bool {
    var norm: u8[>..] = [];
    normalize_locale_tag(tag, norm);
    var end = norm.len;
    for i in norm.len {
        if norm[i] == '-' { end = i; break; }
    }
    let lang = norm[0..end];
    return str_eq(lang, "ar") || str_eq(lang, "he") || str_eq(lang, "iw") ||
           str_eq(lang, "fa") || str_eq(lang, "ur") || str_eq(lang, "ps") ||
           str_eq(lang, "yi") || str_eq(lang, "dv") || str_eq(lang, "sd") ||
           str_eq(lang, "ug") || str_eq(lang, "ckb");
}

// CLDR cardinal plural category for BCP 47 tag & count (matching pen-runtime::locale::plural).
fn locale_plural_category(tag: const u8[:], count: f64) -> i64 {
    var norm: u8[>..] = [];
    normalize_locale_tag(tag, norm);
    var dash: i64 = norm.len;
    for i in norm.len {
        if norm[i] == '-' { dash = i; break; }
    }
    let lang = norm[0..dash];

    let ac = if count < 0.0 { -count } else { count };
    let scaled = (ac * 1000.0 + 0.5) as i64;
    let i_val = scaled / 1000;
    let f_raw = scaled % 1000;
    let has_frac = f_raw != 0;
    let mod10 = i_val % 10;
    let mod100 = i_val % 100;

    // Root (always OTHER): ja, zh, ko, th, vi, id, ms, etc.
    if str_eq(lang, "ja") || str_eq(lang, "zh") || str_eq(lang, "ko") ||
       str_eq(lang, "th") || str_eq(lang, "vi") || str_eq(lang, "id") || str_eq(lang, "ms") {
        return PLURAL_CATEGORY_OTHER;
    }
    // English-family: i == 1 && v == 0
    if str_eq(lang, "en") || str_eq(lang, "de") || str_eq(lang, "nl") ||
       str_eq(lang, "sv") || str_eq(lang, "fi") || str_eq(lang, "et") ||
       str_eq(lang, "ur") || str_eq(lang, "yi") || str_eq(lang, "sw") ||
       str_eq(lang, "gl") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Single: n == 1
    if str_eq(lang, "nb") || str_eq(lang, "no") || str_eq(lang, "nn") ||
       str_eq(lang, "bg") || str_eq(lang, "el") || str_eq(lang, "hu") ||
       str_eq(lang, "tr") || str_eq(lang, "af") || str_eq(lang, "eu") ||
       str_eq(lang, "sq") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        return PLURAL_CATEGORY_OTHER;
    }
    // French / Brazilian Portuguese
    if str_eq(lang, "fr") || (str_eq(lang, "pt") && !str_eq(norm, "pt-pt")) {
        if i_val == 0 || i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && i_val != 0 && (i_val % 1000000) == 0 { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Spanish / Italian / Catalan / pt-PT
    if str_eq(lang, "es") || str_eq(lang, "it") || str_eq(lang, "ca") || str_eq(norm, "pt-pt") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && i_val != 0 && (i_val % 1000000) == 0 { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Russian / Ukrainian / Belarusian
    if str_eq(lang, "ru") || str_eq(lang, "uk") || str_eq(lang, "be") {
        if !has_frac && mod10 == 1 && mod100 != 11 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && mod10 >= 2 && mod10 <= 4 && !(mod100 >= 12 && mod100 <= 14) { return PLURAL_CATEGORY_FEW; }
        if !has_frac && (mod10 == 0 || (mod10 >= 5 && mod10 <= 9) || (mod100 >= 11 && mod100 <= 14)) { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Polish
    if str_eq(lang, "pl") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && mod10 >= 2 && mod10 <= 4 && !(mod100 >= 12 && mod100 <= 14) { return PLURAL_CATEGORY_FEW; }
        if !has_frac && ((i_val != 1 && mod10 <= 1) || (mod10 >= 5 && mod10 <= 9) || (mod100 >= 12 && mod100 <= 14)) { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Czech / Slovak
    if str_eq(lang, "cs") || str_eq(lang, "sk") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && i_val >= 2 && i_val <= 4 { return PLURAL_CATEGORY_FEW; }
        if has_frac { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Arabic
    if str_eq(lang, "ar") {
        if !has_frac && i_val == 0 { return PLURAL_CATEGORY_ZERO; }
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && i_val == 2 { return PLURAL_CATEGORY_TWO; }
        if !has_frac && mod100 >= 3 && mod100 <= 10 { return PLURAL_CATEGORY_FEW; }
        if !has_frac && mod100 >= 11 && mod100 <= 99 { return PLURAL_CATEGORY_MANY; }
        return PLURAL_CATEGORY_OTHER;
    }
    // Hebrew
    if str_eq(lang, "he") || str_eq(lang, "iw") {
        if !has_frac && i_val == 1 { return PLURAL_CATEGORY_ONE; }
        if !has_frac && i_val == 2 { return PLURAL_CATEGORY_TWO; }
        return PLURAL_CATEGORY_OTHER;
    }
    return PLURAL_CATEGORY_OTHER;
}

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

struct LocaleEntry {
    key_start: i64,
    key_len: i64,
    is_plural: bool,
    // Plain text or plural forms [zero, one, two, few, many, other]
    text_start: i64,
    text_len: i64,
    p_start: i64[6],
    p_len: i64[6],
}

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
    active_rtl: bool = false,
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

fn services_load_locale_table(svcs: HostServices&, path: const u8[:], overlay: bool) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path, raw) { return false; }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(raw, doc, dec);
    if perr.len > 0 || !root || !json_is_obj(root) { return false; }
    var cur = root.first;
    while cur {
        let k = cur.key;
        var existing: i64 = -1;
        if overlay {
            for ei in svcs.loc_entries.len {
                let e = svcs.loc_entries[ei];
                if str_eq(svcs.loc_pool[e.key_start..e.key_start + e.key_len], k) {
                    existing = ei;
                    break;
                }
            }
        }
        var entry = LocaleEntry {
            key_start: 0, key_len: 0, is_plural: false,
            text_start: 0, text_len: 0,
            p_start: [0; 6], p_len: [0; 6],
        };
        if existing >= 0 {
            entry.key_start = svcs.loc_entries[existing].key_start;
            entry.key_len = svcs.loc_entries[existing].key_len;
        } else {
            entry.key_start = svcs.loc_pool.len;
            svcs.loc_pool.append(k);
            entry.key_len = k.len;
        }
        let sv, is_s = json::as_string(cur);
        if is_s {
            entry.is_plural = false;
            entry.text_start = svcs.loc_pool.len;
            svcs.loc_pool.append(sv);
            entry.text_len = sv.len;
            if existing >= 0 { svcs.loc_entries[existing] = entry; }
            else { svcs.loc_entries.push(entry); }
        } else if json_is_obj(cur) {
            entry.is_plural = true;
            let pnames: const u8[:][6] = ["zero", "one", "two", "few", "many", "other"];
            for pi in 6 {
                let pv = json::member(cur, pnames[pi]);
                if pv {
                    let ps, pok = json::as_string(pv);
                    if pok {
                        entry.p_start[pi] = svcs.loc_pool.len;
                        svcs.loc_pool.append(ps);
                        entry.p_len[pi] = ps.len;
                    }
                }
            }
            if existing >= 0 { svcs.loc_entries[existing] = entry; }
            else { svcs.loc_entries.push(entry); }
        }
        cur .= cur.next;
    }
    return true;
}

fn services_load_captions(svcs: HostServices&, path: const u8[:]) {
    var raw: u8[>..] = [];
    if !read_file(path, raw) { return; }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(raw, doc, dec);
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

fn services_init(svcs: HostServices&, assets_dir: const u8[:], browser: bool) {
    svcs.calls = 0;
    svcs.replay_preferences = true;
    var env_log: u8[>..] = [];
    svcs.log_enabled = env("PEN_SERVICES_LOG", env_log);

    svcs.os_name.clear();
    svcs.os_name.append(if browser { "web" } else { "linux" });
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
    svcs.pad_buttons.resize(MAX_GAMEPADS * GAMEPAD_BUTTON_COUNT, 0.0);
    svcs.pad_axes.resize(MAX_GAMEPADS * GAMEPAD_AXIS_COUNT, 0.0);

    // Load optional string tables beside assets_dir (<parent>/text.json + locales/<tag>.json)
    let parent = path_dir(assets_dir);
    if parent.len > 0 {
        var text_path: u8[>..] = [];
        path_join(parent, "text.json", text_path);
        if file_exists(text_path) && services_load_locale_table(svcs, text_path, false) {
            svcs.has_locales = true;
            svcs.active_locale.clear();
            svcs.active_locale.append("en");
            var requested: u8[>..] = [];
            if !env("PEN_LOCALE", requested) || requested.len == 0 { requested.append(svcs.locale_tag); }
            if requested.len > 0 {
                var want: u8[>..] = [];
                normalize_locale_tag(requested, want);
                var loc_dir: u8[>..] = [];
                path_join(parent, "locales", loc_dir);
                var cur_len = want.len;
                while cur_len > 0 {
                    var fname: u8[>..] = [];
                    fname.append(want[0..cur_len]);
                    fname.append(".json");
                    var tpath: u8[>..] = [];
                    path_join(loc_dir, fname, tpath);
                    if file_exists(tpath) && services_load_locale_table(svcs, tpath, true) {
                        svcs.active_locale.clear();
                        svcs.active_locale.append(want[0..cur_len]);
                        break;
                    }
                    var next_len: i64 = 0;
                    var j = cur_len - 1;
                    while j > 0 {
                        if want[j] == '-' { next_len = j; break; }
                        j -= 1;
                    }
                    cur_len = next_len;
                }
            }
            svcs.active_rtl = is_rtl_language(svcs.active_locale);
        }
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
    svcs.cap_voice_ids.clear();
    svcs.cap_voice_clips.clear();
}

fn services_take_answers(svcs: HostServices&, out: EventRecord[>..]&) {
    if svcs.replay_preferences {
        for value, i in svcs.game_preferences {
            out.push(ev_make(EV_PREFERENCE, i as f32, value, 0.0, 0.0));
        }
        let values: f32[4] = [svcs.pref_color_filter as f32, svcs.pref_filter_strength,
                              svcs.pref_text_scale, if svcs.pref_reduced_motion { 1.0 } else { 0.0 }];
        for i in 4 {
            out.push(ev_make(EV_PREFERENCE, (ENGINE_PREFERENCES + i) as f32, values[i], 0.0, 0.0));
        }
        svcs.replay_preferences = false;
    }
    for ev in svcs.pending_answers {
        out.push(ev);
    }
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
    for ev in events {
        let tag = ev.a as i64;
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

fn services_answer_one(
    svcs: HostServices&,
    req: ServiceReqEntry,
    vals: const f32[:],
    cat: const Catalog&,
) {
    var ans_vals: f32[>..] = [];
    var status = SERVICE_STATUS_UNKNOWN;
    var val: f32 = 0.0;

    if req.service == SERVICE_STEAM || req.service == SERVICE_CLIPBOARD ||
       req.service == SERVICE_URL || req.service == SERVICE_REPORTS {
        status = SERVICE_STATUS_UNAVAILABLE;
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
        let rtl_f: f32 = if svcs.active_rtl { 1.0 } else { 0.0 };
        if req.operation == LOCALE_OP_LANGUAGE {
            status = SERVICE_STATUS_OK;
            val = rtl_f;
            utf8_to_codepoints(svcs.active_locale, ans_vals);
        } else if req.operation == LOCALE_OP_PLURAL {
            status = SERVICE_STATUS_OK;
            val = locale_plural_category(svcs.active_locale, req.a as f64) as f32;
        } else if req.operation == LOCALE_OP_TEXT {
            var key_u8: u8[>..] = [];
            codepoints_to_utf8(vals, key_u8);
            var found: i64 = -1;
            for ei in svcs.loc_entries.len {
                let e = svcs.loc_entries[ei];
                if str_eq(svcs.loc_pool[e.key_start..e.key_start + e.key_len], key_u8) {
                    found = ei;
                    break;
                }
            }
            if found < 0 {
                status = SERVICE_STATUS_UNAVAILABLE;
            } else {
                let e = svcs.loc_entries[found];
                let has_cnt = req.b == 1.0;
                var raw_s: i64 = e.text_start;
                var raw_l: i64 = e.text_len;
                if e.is_plural {
                    let cat_id = if has_cnt { locale_plural_category(svcs.active_locale, req.a as f64) } else { PLURAL_CATEGORY_OTHER };
                    if cat_id >= 0 && cat_id < 6 && e.p_len[cat_id] > 0 {
                        raw_s = e.p_start[cat_id];
                        raw_l = e.p_len[cat_id];
                    } else {
                        raw_s = e.p_start[PLURAL_CATEGORY_OTHER];
                        raw_l = e.p_len[PLURAL_CATEGORY_OTHER];
                    }
                }
                let tmpl = svcs.loc_pool[raw_s..raw_s + raw_l];
                var formatted: u8[>..] = [];
                if has_cnt {
                    var cnt_s: u8[>..] = [];
                    fmt_count_str(req.a as f64, cnt_s);
                    var i: i64 = 0;
                    while i < tmpl.len {
                        if i + 7 <= tmpl.len && str_eq(tmpl[i..i + 7], "{count}") {
                            formatted.append(cnt_s);
                            i += 7;
                        } else {
                            formatted.push(tmpl[i]);
                            i += 1;
                        }
                    }
                } else {
                    formatted.append(tmpl);
                }
                status = SERVICE_STATUS_OK;
                val = rtl_f;
                utf8_to_codepoints(formatted, ans_vals);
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

fn services_answer_frame(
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
        services_answer_one(svcs, r, pkt[r.vals_start..cur], cat);
    }
}
