// The same JSON files as Pen's native session. Only accepted live frames
// may change them. Recorded input already contains preference events.
import std;
import engine;
import game_identity;
import os;
import json;
import json_parse;
import math_ext;
import text_util;
import packets;
import assets;
import services;
import window_wire;
import script;

fn data_directory(out: u8[>..]&) {
    let family = platform_os();
    if family == "windows" {
        if !env("APPDATA",out) || out.len == 0 { out.append("."); }
        for i in out.len { if out[i] == 92 { out[i] = '/'; } }
        return;
    }
    if family == "macos" {
        if !env("HOME",out) || out.len == 0 { out.append("."); }
        else { out.append("/Library/Application Support"); }
        return;
    }
    if !env("XDG_DATA_HOME", out) || out.len == 0 || out[0] != '/' {
        out.clear();
        if !env("HOME", out) || out.len == 0 { out.append("."); }
        out.append("/.local/share");
    }
}

fn settings_directory(dir: const u8[:], checkout: bool, out: u8[>..]&) {
    var name: u8[>..] = [];
    var raw: u8[>..] = [];
    let bundled = !checkout && read_file(str(dir,"/game.json"),raw);
    if bundled || read_file(str(dir,"/pen.json"),raw) {
        var doc: json::Node[>..] = [];
        var dec: u8[>..] = [];
        let root,err = parse_json(raw,doc,dec);
        if err.len == 0 && root {
            var game .= json::member(root,"game");
            if bundled { game .= root; }
            let _ = read_game_name(game,name);
        }
    }
    // Resolve "." before choosing a fallback. Never import a shared
    // quicksave here, as it may belong to a different checkout.
    if name.len == 0 { default_game_name(dir,name); }
    data_directory(out);
    out.push('/');
    out.append(name);
}

fn filter_name(i: i64) -> const u8[:] {
    if i == COLOR_FILTER_PROTANOPIA { return "protanopia"; }
    if i == COLOR_FILTER_DEUTERANOPIA { return "deuteranopia"; }
    if i == COLOR_FILTER_TRITANOPIA { return "tritanopia"; }
    if i == COLOR_FILTER_ACHROMATOPSIA { return "achromatopsia"; }
    return "none";
}

fn preference_text(text: const u8[:]) -> f32, bool {
    let v = trim(text);
    if str_eq_ci(v, "on") || str_eq_ci(v, "yes") || str_eq_ci(v, "true") { return 1.0, true; }
    if str_eq_ci(v, "off") || str_eq_ci(v, "no") || str_eq_ci(v, "false") { return 0.0, true; }
    for i in COLOR_FILTER_COUNT { if str_eq_ci(v, filter_name(i)) { return i as f32, true; } }
    let number, ok = parse_f64_simple(v);
    return number as! f32, ok;
}

fn settings_environment(s: HostServices&) {
    var raw: u8[>..] = [];
    if env("PEN_COLOR_FILTER", raw) && raw.len > 0 {
        var end = raw.len;
        for c, i in raw { if c == ':' { end = i; break; } }
        let sim = end >= 9 && raw[0..9] == "simulate-";
        let name = raw[if sim { 9 } else { 0 }..end];
        for i in COLOR_FILTER_COUNT {
            if str_eq(name, filter_name(i)) {
                if sim { s.simulate = i; }
                else {
                    s.pref_color_filter = i;
                    s.pref_filter_strength = 1.0;
                    if end < raw.len {
                        let amount, ok = preference_text(raw[end+1..raw.len]);
                        if ok { let _, _ = set_engine_preference(s, ENGINE_PREFERENCE_FILTER_STRENGTH, amount); }
                    }
                }
            }
        }
    }
    let names: const u8[:][2] = ["PEN_TEXT_SCALE", "PEN_REDUCED_MOTION"];
    for key, i in names {
        raw.clear();
        if env(key, raw) {
            let v, ok = preference_text(raw);
            if ok { let _, _ = set_engine_preference(s, ENGINE_PREFERENCE_TEXT_SCALE + i, v); }
        }
    }
}

fn load_binding_list(s: HostServices&, node: json::Node?) -> bool {
    if !node || !json_is_arr(node) { return false; }
    let start = s.act_bindings.len;
    var cur = node.first;
    var values: f32[>..] = [];
    while cur {
        values.clear();
        if s.act_bindings.len - start >= MAX_ACTION_BINDINGS ||
           !json_read_f32_array(cur, values) || values.len != 3 { return false; }
        let b, ok = binding_read(values, 0);
        if !ok { return false; }
        s.act_bindings.push(b);
        cur .= cur.next;
    }
    return true;
}

fn load_action(s: HostServices&, entry: json::Node?) {
    let idx, valid = json::as_i64(json::member(entry, "index"));
    let name, named = json::as_string(json::member(entry, "name"));
    let kind, typed = json::as_string(json::member(entry, "kind"));
    if !valid || idx < 0 || idx >= MAX_ACTIONS || !named || name.len == 0 ||
       !typed || (kind != "button" && kind != "axis") { return; }
    let defaults = s.act_bindings.len;
    if !load_binding_list(s, json::member(entry, "defaults")) { return; }
    let custom = s.act_bindings.len;
    let bindings = json::member(entry, "bindings");
    if bindings && !load_binding_list(s, bindings) { return; }
    s.act_declared[idx] = true;
    s.act_kind[idx] = if kind == "button" { 0 } else { 1 };
    s.act_name_start[idx] = s.act_name_pool.len;
    s.act_name_len[idx] = name.len;
    s.act_name_pool.append(name);
    s.act_def_start[idx] = defaults;
    s.act_def_len[idx] = custom - defaults;
    s.act_has_custom[idx] = bindings != null;
    s.act_cust_start[idx] = custom;
    s.act_cust_len[idx] = s.act_bindings.len - custom;
}

extern fn page_setting_read(key: const u8[:], out: u8[:]) -> i32 = "pen_setting_read";
extern fn page_setting_write(key: const u8[:], data: const u8[:]) = "pen_setting_write";
extern fn page_reduce_motion() -> bool = "pen_reduce_motion";

// The browser keeps the three JSON values in the origin's localStorage.
fn setting_key(file: const u8[:]) -> u8[>..] {
    let key = str("pen.",file[..file.len-5]);
    return key;
}

// A stale choice (for example after unplugging a monitor) leaves the new
// window at its default size. Only an explicit game request writes it back.
fn restore_display(dir: const u8[:], s: HostServices&) {
    var path: u8[>..] = [];
    var raw: u8[>..] = [];
    path_join(dir,"display.json",path);
    if !read_file(path,raw) { return; }
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root,err = parse_json(raw,doc,dec);
    if err.len > 0 || !root || !json_is_arr(root) { return; }
    var field .= root.first;
    var values: u32[3] = [0;3];
    for i in 3 {
        if !field { return; }
        let value,ok = json::as_i64(field);
        if !ok || value < 0 || value > 16777215 { return; }
        values[i] = value as u32;
        field .= field.next;
    }
    if field || values[0] > 2 { return; }
    var ignored: f32[>..] = [];
    let choice = WindowChoice {mode: values[0], width: values[1], height: values[2]};
    let status,_ = window_display(true,choice,ignored);
    if status == SERVICE_STATUS_OK { s.display_choice = choice; }
}

fn load_settings(s: HostServices&, dir: const u8[:]) {
    const if WEB_GUEST { s.pref_reduced_motion = page_reduce_motion(); }
    let files: const u8[:][3] = ["preferences.json", "engine-preferences.json", "bindings.json"];
    for file, index in files {
        var path: u8[>..] = [];
        path_join(dir, file, path);
        var raw: u8[>..] = [];
        const if WEB_GUEST {
            let key = setting_key(file);
            let size = page_setting_read(key,raw) as i64;
            if size <= 0 { continue; }
            raw.resize(size,0);
            if page_setting_read(key,raw) != size { continue; }
        } else { if !read_file(path, raw) { continue; } }
        var doc: json::Node[>..] = [];
        var dec: u8[>..] = [];
        let root, err = parse_json(raw, doc, dec);
        if err.len > 0 || !root { continue; }
        if index == 0 {
            if !json_read_f32_array(root, s.game_preferences) || s.game_preferences.len > PREFERENCE_FLOATS {
                s.game_preferences.clear();
            }
            for v in s.game_preferences { if !is_finite_f32(v) { s.game_preferences.clear(); break; } }
        } else if index == 1 {
            const if WEB_GUEST {
                var values: f32[>..] = [];
                if json_read_f32_array(root,values) {
                    s.pref_reduced_motion = false;
                    for i in min(values.len,4) { let _, _ = set_engine_preference(s,i,values[i]); }
                }
                continue;
            }
            let names: const u8[:][4] = ["color_filter", "filter_strength", "text_scale", "reduced_motion"];
            for key, p in names {
                let field = json::member(root, key);
                let text, string = json::as_string(field);
                let number, numeric = json::as_f64(field);
                let flag, boolean = json::as_bool(field);
                var value: f32 = 0.0;
                if string {
                    let parsed, ok = preference_text(text);
                    if !ok { continue; }
                    value = parsed;
                } else if numeric { value = number as! f32; }
                else if boolean { value = if flag { 1.0 } else { 0.0 }; }
                else { continue; }
                let _, _ = set_engine_preference(s, p, value);
            }
        } else {
            let actions = json::member(root, "actions");
            if !actions || !json_is_arr(actions) { continue; }
            var cur = actions.first;
            while cur { load_action(s, cur); cur .= cur.next; }
        }
    }
    settings_environment(s);
}

fn write_settings(dir: const u8[:], file: const u8[:], data: const u8[:]) -> bool {
    const if WEB_GUEST {
        page_setting_write(setting_key(file),data);
        return true;
    }
    var path: u8[>..] = [];
    path_join(dir, file, path);
    if ensure_directory(dir) && write_file_atomic(path, data) { return true; }
    write_stderr("error: could not save "); write_stderr(path); write_stderr("\n");
    return false;
}

fn format_bindings(out: u8[>..]&, list: const ActionBinding[:]) {
    out.push('[');
    for b, i in list {
        if i > 0 { out.push(','); }
        format(out, "[", b.source, ",", b.code, ",", b.scale, "]");
    }
    out.push(']');
}

fn keep_settings(s: HostServices&, dir: const u8[:], game: const f32[:]) -> bool {
    var data: u8[>..] = [];
    const if !WEB_GUEST {
        if s.display_dirty {
            let d = s.display_choice;
            let _ = write_settings(dir,"display.json",str("[",d.mode,",",d.width,",",d.height,"]"));
            s.display_dirty = false;
        }
    }
    if game.len > 0 && game != s.game_preferences[..] {
        data.push('[');
        for value, i in game {
            if i > 0 { data.push(','); }
            format(data, value);
        }
        data.push(']');
        if !write_settings(dir, "preferences.json", data) { return false; }
        s.game_preferences.clear();
        for v in game { s.game_preferences.push(v); }
    }
    if s.engine_dirty {
        data.clear();
        const if WEB_GUEST {
            format(data,"[",s.pref_color_filter,",",s.pref_filter_strength,",",s.pref_text_scale,",",
                   if s.pref_reduced_motion { 1 } else { 0 },"]");
        } else {
            format(data, "{\"color_filter\":\"", filter_name(s.pref_color_filter),
                   "\",\"filter_strength\":", s.pref_filter_strength, ",\"text_scale\":", s.pref_text_scale,
                   ",\"reduced_motion\":", s.pref_reduced_motion, "}\n");
        }
        if !write_settings(dir, "engine-preferences.json", data) { return false; }
        s.engine_dirty = false;
    }
    if s.actions_dirty {
        data.clear();
        data.append("{\"actions\":[");
        var first = true;
        for idx in MAX_ACTIONS {
            if !s.act_declared[idx] { continue; }
            if !first { data.push(','); }
            first = false;
            format(data, "{\"index\":", idx, ",\"name\":");
            let start = s.act_name_start[idx];
            json::format_string(data, s.act_name_pool[start..start + s.act_name_len[idx]]);
            let kind = if s.act_kind[idx] == 0 { "button" } else { "axis" };
            format(data, ",\"kind\":\"", kind, "\",\"defaults\":");
            let base = s.act_def_start[idx];
            format_bindings(data, s.act_bindings[base..base+s.act_def_len[idx]]);
            if s.act_has_custom[idx] {
                data.append(",\"bindings\":");
                let custom = s.act_cust_start[idx];
                format_bindings(data, s.act_bindings[custom..custom+s.act_cust_len[idx]]);
            }
            data.push('}');
        }
        data.append("]}\n");
        let _ = write_settings(dir, "bindings.json", data);
        s.actions_dirty = false;
    }
    return true;
}
