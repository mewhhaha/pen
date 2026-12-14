// The tools guest and remote client share the checkout's presets. Only
// the language adapter knows how to read overrides from a game snapshot.
import std;
import os;
import json;
import math_ext;
import protocol;
import packets;
import tunables;
import debug_state;
import reload;
import ink_restore;

struct PresetValue {
    key: StrSpan,
    value: f32,
}

struct TunePreset {
    name: StrSpan,
    first: i64,
    count: i64,
}

root struct TuneLibrary {
    bytes: u8[>..] = [],
    presets: TunePreset[>..] = [],
    values: PresetValue[>..] = [],
}

fn preset_text(lib: const TuneLibrary&, key: StrSpan) -> const u8[:] {
    return lib.bytes[key.start..key.start+key.len];
}

fn preset_key(lib: TuneLibrary&, name: const u8[:]) -> StrSpan {
    let at = lib.bytes.len;
    lib.bytes.append(name);
    return StrSpan { at,name.len };
}

// each_member returns the spelling between the quotes, including escapes.
fn preset_decode_key(lib: TuneLibrary&, r: json::Reader&, raw: u8[:]) -> StrSpan {
    let at = lib.bytes.len;
    let _,ok = json::decode_string(raw,0,raw.len,lib.bytes);
    if !ok { json::fail(r,"invalid preset key"); }
    return StrSpan { at,lib.bytes.len-at };
}

fn preset_add(lib: TuneLibrary&, name: StrSpan, first: i64) {
    let bytes = lib.bytes[..];
    let entries = lib.values[first..];
    sort(entries) { a,b => compare(bytes[a.key.start..a.key.start+a.key.len],bytes[b.key.start..b.key.start+b.key.len]) < 0 };
    let item = TunePreset { name,first,entries.len };
    for &old in lib.presets {
        if bytes[old.name.start..old.name.start+old.name.len] == bytes[name.start..name.start+name.len] {
            old = item;
            return;
        }
    }
    lib.presets.push(item);
}

fn preset_sort(lib: TuneLibrary&) {
    let bytes = lib.bytes[..];
    sort(lib.presets) { a,b => compare(bytes[a.name.start..a.name.start+a.name.len],bytes[b.name.start..b.name.start+b.name.len]) < 0 };
}

fn preset_read(r: json::Reader&, lib: TuneLibrary&, name: StrSpan) {
    let first = lib.values.len;
    json::each_member(r) {
        let key = preset_decode_key(lib,r,it);
        let value = json::read_number(r) as! f32;
        if !is_finite_f32(value) { json::fail(r,"non-finite preset value"); }
        var index = lib.values.len;
        for i in first..lib.values.len {
            if preset_text(lib,lib.values[i].key) == preset_text(lib,key) { index = i; break; }
        }
        if index < lib.values.len { lib.values[index].value = value; }
        else { lib.values.push(PresetValue { key,value }); }
    }
    preset_add(lib,name,first);
}

fn preset_open(lib: TuneLibrary&, path: const u8[:]) -> bool {
    if !file_exists(path) { return !is_dir(path); }
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false; }
    var r = json::reader(raw);
    var found = false;
    var about = false;
    var scratch: u8[>..] = [];
    json::each_member(r) {
        if it == "about" && !about {
            let _ = json::read_string(r,scratch);
            about = true;
        } else if it == "presets" && !found {
            found = true;
            json::each_member(r) {
                let name = preset_decode_key(lib,r,it);
                preset_read(r,lib,name);
            }
        } else { json::fail(r,"unexpected preset field"); }
    }
    if !found || !json::finish(r) { return false; }
    preset_sort(lib);
    return true;
}

fn preset_write(lib: TuneLibrary&, path: const u8[:]) -> bool {
    preset_sort(lib);
    var out: u8[>..] = [];
    out.append("{\n  \"about\": \"Named sets of live-tunable values (README, \\\"Tunables\\\"): the dev tools' Tunables panel saves the game's values as a preset (/preset save NAME) and tunes the game to one (/preset NAME). Each maps tunable names (src/tunables.json) to values.\",\n  \"presets\": {");
    for preset,i in lib.presets {
        if i > 0 { out.push(','); }
        out.append("\n    ");
        json::format_string(out,lib.bytes[preset.name.start..preset.name.start+preset.name.len]);
        out.append(": {");
        for entry,j in lib.values[preset.first..preset.first+preset.count] {
            if j > 0 { out.push(','); }
            out.append("\n      ");
            json::format_string(out,lib.bytes[entry.key.start..entry.key.start+entry.key.len]);
            out.append(": ");
            let decimal = lane_decimal(entry.value);
            out.append(decimal);
            if floor(entry.value) == entry.value { out.append(".0"); }
        }
        if preset.count != 0 { out.append("\n    "); }
        out.push('}');
    }
    out.append("\n  }\n}\n");
    return write_file_atomic(path,out);
}

fn preset_apply(t: const Tunables&, lib: const TuneLibrary&, name: const u8[:],
                queued: EventRecord[>..]&, reply: f32[>..]&, log: u8[>..]&) -> i64 {
    for preset in lib.presets {
        if preset_text(lib,preset.name) != name { continue; }
        if queued.len+preset.count > MAX_EVENTS { return SERVICE_STATUS_FAILED; }
        // Validate the entire set before changing the next input.
        var events: EventRecord[>..] = [];
        for entry in lib.values[preset.first..preset.first+preset.count] {
            let key = preset_text(lib,entry.key);
            var found = false;
            for item in t.items {
                if tunable_name(t,item) != key { continue; }
                let value = max(item.low,min(item.high,entry.value));
                events.push(ev_make(EV_TUNE,item.id as f32,value,0.0,0.0));
                found = true;
                break;
            }
            if !found {
                format(log,"preset: no tunable ",key,"; src/tunables.json declares them");
                return SERVICE_STATUS_FAILED;
            }
        }
        queued.append(events);
        reply[2] = events.len as f32;
        format(log,"preset ",name,": tuned ",events.len," values");
        return SERVICE_STATUS_OK;
    }
    format(log,"preset: there is no preset ",name);
    return SERVICE_STATUS_FAILED;
}

// Rust trims Unicode white space. Count the original code points before
// trimming, so a long or multi-line name cannot slip through on save.
fn preset_space(c: f32) -> bool {
    return (c >= 9.0 && c <= 13.0) || c == 32.0 || c == 133.0 || c == 160.0 ||
           c == 5760.0 || (c >= 8192.0 && c <= 8202.0) || c == 8232.0 || c == 8233.0 ||
           c == 8239.0 || c == 8287.0 || c == 12288.0;
}

// Browser development gives the server a copied list of overrides.
// The checkout, its declarations and the atomic write stay on the server.
extern fn browser_bake(body: const u8[:]) -> bool = "pen_bake";
extern fn browser_baked(message: u8[:]) -> i32 = "pen_baked";

fn request_bake(game: LiveGame&, pending: bool&, log: u8[>..]&) -> i64 {
    if pending { return SERVICE_STATUS_UNAVAILABLE; }
    var state: f32[>..] = [];
    var overrides: f32[>..] = [];
    if !debug_snapshot(game,state) || !ink_tuned(game.adapter,state,overrides) {
        return SERVICE_STATUS_UNAVAILABLE;
    }
    if overrides.len == 0 {
        log.append("bake: nothing to bake, each value is its default");
        return SERVICE_STATUS_OK;
    }
    var body = str("[");
    for i in overrides.len/2 {
        if i > 0 { body.push(','); }
        format(body,"[",overrides[i*2] as i64,",",lane_decimal(overrides[i*2+1]),"]");
    }
    body.push(']');
    pending = browser_bake(body);
    return if pending { SERVICE_STATUS_OK } else { SERVICE_STATUS_UNAVAILABLE };
}

fn developer_tuning(project: const u8[:], op: i64, only: i64, values: const f32[:], game: LiveGame&,
                    queued: EventRecord[>..]&, reply: f32[>..]&, log: u8[>..]&) -> i64 {
    var lib = TuneLibrary {};
    let file = str(project,"/src/tunable_presets.json");
    if op != DEVTOOLS_OP_BAKE && !preset_open(lib,file) {
        log.append("presets: invalid tunable_presets.json");
        return SERVICE_STATUS_FAILED;
    }
    if op == DEVTOOLS_OP_PRESETS {
        for preset,i in lib.presets {
            if i > 0 { reply.push(10.0); }
            utf8_to_codepoints(preset_text(lib,preset.name),reply);
            if reply.len > MAX_SERVICE_DATA+4 { reply.resize(4,0.0); return SERVICE_STATUS_FAILED; }
        }
        return SERVICE_STATUS_OK;
    }
    var start: i64 = 0;
    var end = values.len;
    while start < end && preset_space(values[start]) { start += 1; }
    while end > start && preset_space(values[end-1]) { end -= 1; }
    var name: u8[>..] = [];
    codepoints_to_utf8(values[start..end],name);
    if op == DEVTOOLS_OP_PRESET_SAVE {
        if name.len == 0 || values.len > 64 { return SERVICE_STATUS_FAILED; }
        for c in values {
            if c < 32.0 || (c >= 127.0 && c < 160.0) { return SERVICE_STATUS_FAILED; }
        }
    }
    var t = Tunables {};
    let source = str(project,"/src/tunables.json");
    var raw: u8[>..] = [];
    if is_dir(source) || (file_exists(source) && (!read_file(source,raw) || !read_tunables(raw,t))) {
        log.append("invalid tunables.json");
        return SERVICE_STATUS_FAILED;
    }
    if op == DEVTOOLS_OP_PRESET_LOAD {
        if values.len == 0 { return SERVICE_STATUS_FAILED; }
        return preset_apply(t,lib,name,queued,reply,log);
    }
    var state: f32[>..] = [];
    var overrides: f32[>..] = [];
    if !debug_snapshot(game,state) || !ink_tuned(game.adapter,state,overrides) {
        return SERVICE_STATUS_UNAVAILABLE;
    }
    let first = lib.values.len;
    for &item in t.items {
        item.next = item.value;
        for j in overrides.len/2 {
            if overrides[2*j] != item.id as f32 { continue; }
            item.next = max(item.low,min(item.high,overrides[2*j+1]));
            item.requested = only == 0 || only == item.id as i64;
            break;
        }
        if op == DEVTOOLS_OP_PRESET_SAVE {
            let key = preset_key(lib,t.names[item.key..item.key+item.len]);
            lib.values.push(PresetValue {key,item.next});
        }
    }
    if op == DEVTOOLS_OP_BAKE {
        var out: u8[>..] = [];
        log.append("bake: ");
        bake_defaults(raw,t,out,log);
        if out.len > 0 && !write_file_atomic(source,out) {
            log.clear(); log.append("bake: could not write tunables.json");
            return SERVICE_STATUS_FAILED;
        }
        return SERVICE_STATUS_OK;
    }
    let key = preset_key(lib,name);
    preset_add(lib,key,first);
    if !preset_write(lib,file) { log.append("preset: could not save tunable_presets.json"); return SERVICE_STATUS_FAILED; }
    reply[2] = t.items.len as f32;
    format(log,"preset ",name,": saved in ",file);
    return SERVICE_STATUS_OK;
}
