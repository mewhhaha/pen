// A readable view of a game's scene, so that a map can be edited outside
// the game. The game keeps its own numeric scene codec. The checkout's
// src/assets/scene.json names the lanes that codec writes, in order:
//
//   "x"                                       a number
//   {"name": "at", "lanes": 3}                a short vector
//   {"name": "kind", "values": ["a", "b"]}    a number shown as a word
//   {"constant": 17742}                       a lane that never changes
//   {"count": "props"}                        how many rows, characters or numbers
//   {"rows": "props", "fields": [...]}        that many records
//   {"list": "faces"}, {"text": "message"}    that many numbers or characters
//
// Any item can add "when": {"name": "version", "min": 3}. A second "rows"
// item with the same name continues the same records. Scenes in Ink's own
// format need no description.
import std;
import os;
import json;
import json_parse;
import assets;
import protocol;
import packets;
import math_ext;
import text_util;
import saves;

const INK_SCENE_MAGIC: f32 = 5679.0;
const INK_SCENE: const u8[:] =
    "{\"fields\":[{\"constant\":5679},\"schema\",{\"count\":\"sections\"},{\"rows\":\"sections\",\"fields\":[\"key\",\"version\",\"width\",{\"count\":\"values\"},{\"list\":\"values\"}]}]}";
const SCENE_DEPTH: i64 = 8;

struct SceneValue { name: const u8[:], value: f64 }
struct SceneRow { group: i64, row: i64, at: i64 }

// Names read so far, innermost last.
// `trail` collects the rows around a failure, innermost first.
struct SceneTrail { name: const u8[:], row: i64 }
root struct SceneNames {
    values: SceneValue[>..] = [],
    count: i64 = 0,
    error: u8[>..] = [],
    trail: SceneTrail[>..] = [],
}

fn scene_bind(s: SceneNames&, name: const u8[:], value: f64) {
    let v = SceneValue { name: name, value: value };
    if s.count < s.values.len { s.values[s.count] = v; } else { s.values.push(v); }
    s.count += 1;
}

fn scene_fail(s: SceneNames&, name: const u8[:], what: const u8[:]) -> bool {
    if s.error.len == 0 { format(s.error,if name.len > 0 { name } else { "scene" },": ",what); }
    return false;
}

fn scene_value(s: const SceneNames&, name: const u8[:]) -> f64, bool {
    for i in s.count {
        let v = s.values[s.count-1-i];
        if v.name == name { return v.value, true; }
    }
    return 0.0, false;
}

fn scene_member(item: json::Node&, key: const u8[:]) -> const u8[:] {
    let text,_ = json::as_string(json::member(item,key));
    return text;
}

fn scene_when(s: SceneNames&, item: json::Node&) -> bool {
    let rule = json::member(item,"when");
    if !rule { return true; }
    let name = scene_member(rule,"name");
    let v,known = scene_value(s,name);
    if !known { return scene_fail(s,name,"\"when\" needs an earlier number"); }
    let least,has_least = json::as_f64(json::member(rule,"min"));
    let same,has_same = json::as_f64(json::member(rule,"equals"));
    return (!has_least || v >= least) && (!has_same || v == same);
}

fn scene_word(choices: json::Node?, v: f32) -> const u8[:] {
    let index,whole = whole_nonneg(v);
    guard choices else { return ""; }
    if !whole { return ""; }
    var choice: json::Node? = choices.first;
    var at: i64 = 0;
    while choice {
        if at == index { let word,_ = json::as_string(choice); return word; }
        at += 1;
        choice .= choice.next;
    }
    return "";
}

fn scene_number(out: u8[>..]&, v: f32) {
    if abs(v) <= 16777216.0 && floor(v) == v { format(out,v as! i64); }
    else { format(out,v); }
}

fn scene_key(out: u8[>..]&, first: bool, name: const u8[:], top: bool) {
    if !first { out.push(','); }
    if top { out.append("\n  "); } else if !first { out.push(' '); }
    json::format_string(out,name);
    out.append(": ");
}

// Walk one record. With `write` false this only finds its end and, at the
// top level, where each row starts, so continued rows can be joined.
recursive fn scene_describe(s: SceneNames&, fields: json::Node&, lanes: const f32[:], pos: i64&, write: bool,
                  first: bool&, depth: i64, rows: SceneRow[>..]&, out: u8[>..]&) -> bool {
    var next: json::Node? = fields.first;
    var group: i64 = -1;
    while next {
        let item: json::Node& = next;
        next .= item.next;
        group += 1;
        let plain,is_plain = json::as_string(item);
        if !is_plain && !scene_when(s,item) {
            if s.error.len > 0 { return false; }
            continue;
        }
        let counted = if is_plain { "" } else { scene_member(item,"count") };
        let named = if is_plain { plain } else { scene_member(item,"name") };
        let fixed = if is_plain { null } else { json::member(item,"constant") };
        if is_plain || counted.len > 0 || named.len > 0 || fixed {
            let size,sized = json::as_i64(json::member(item,"lanes"));
            let width = if sized { size } else { 1 };
            if width < 1 || width > 64 || pos+width > lanes.len { return scene_fail(s,named,"the scene ends too early"); }
            let v = lanes[pos];
            if fixed {
                let expected,_ = json::as_f64(fixed);
                if v as f64 != expected { return scene_fail(s,"","this is not the described scene format"); }
            } else {
                scene_bind(s,if counted.len > 0 { counted } else { named },v as f64);
                if named.len > 0 && write {
                    scene_key(out,first,named,depth == 0);
                    first = false;
                    if sized {
                        out.push('[');
                        for i in width { if i > 0 { out.append(", "); } scene_number(out,lanes[pos+i]); }
                        out.push(']');
                    } else {
                        let word = scene_word(if is_plain { null } else { json::member(item,"values") },v);
                        if word.len > 0 { json::format_string(out,word); } else { scene_number(out,v); }
                    }
                }
            }
            pos += width;
            continue;
        }
        let table = scene_member(item,"rows");
        let list = scene_member(item,"list");
        let text = scene_member(item,"text");
        let name = if table.len > 0 { table } else if list.len > 0 { list } else { text };
        let amount,known = scene_value(s,name);
        let count,whole = whole_nonneg(amount as! f32);
        if name.len == 0 { return scene_fail(s,"","unknown item in scene.json"); }
        if !known || !whole { return scene_fail(s,name,"needs a \"count\" before it"); }
        if table.len == 0 {
            if pos+count > lanes.len { return scene_fail(s,name,"the scene ends too early"); }
            if write {
                scene_key(out,first,name,depth == 0);
                first = false;
                if text.len > 0 {
                    var bytes: u8[>..] = [];
                    codepoints_to_utf8(lanes[pos..pos+count],bytes);
                    json::format_string(out,bytes);
                } else {
                    out.push('[');
                    for i in count { if i > 0 { out.append(", "); } scene_number(out,lanes[pos+i]); }
                    out.push(']');
                }
            }
            pos += count;
            continue;
        }
        let inner = json::member(item,"fields");
        if !inner || depth >= SCENE_DEPTH { return scene_fail(s,name,"rows need \"fields\""); }
        // Later groups of the same name were written with the first one.
        var continued = false;
        if depth == 0 {
            var before: json::Node? = fields.first;
            for _ in group {
                guard before else { break; }
                if scene_member(before,"rows") == name { continued = true; }
                before .= before.next;
            }
        }
        let shown = write && !continued;
        if shown {
            scene_key(out,first,name,depth == 0);
            first = false;
            out.push('[');
        }
        for row in count {
            let mark = s.count;
            if depth == 0 && !write { rows.push(SceneRow { group: group, row: row, at: pos }); }
            var opening = true;
            if shown {
                if row > 0 { out.push(','); }
                if depth == 0 { out.append("\n    "); } else if row > 0 { out.push(' '); }
                out.push('{');
            }
            if !scene_describe(s,inner,lanes,pos,shown,opening,depth+1,rows,out) { return false; }
            s.count = mark;
            if shown && depth == 0 {
                var more: json::Node? = item.next;
                var later = group;
                while more {
                    later += 1;
                    let extra = json::member(more,"fields");
                    if scene_member(more,"rows") == name && extra {
                        for r in rows {
                            if r.group != later || r.row != row { continue; }
                            var at = r.at;
                            if !scene_describe(s,extra,lanes,at,true,opening,depth+1,rows,out) { return false; }
                            s.count = mark;
                        }
                    }
                    more .= more.next;
                }
            }
            if shown { out.push('}'); }
        }
        if shown {
            if depth == 0 && count > 0 { out.append("\n  "); }
            out.push(']');
        }
    }
    return true;
}

fn scene_place(s: SceneNames&, name: const u8[:], row: i64) -> bool {
    s.trail.push(SceneTrail { name: name, row: row });
    return false;
}

fn scene_length(n: json::Node?) -> i64 {
    guard n else { return -1; }
    match n.val {
        Arr a => { return a.count; },
        Str v => {
            var letters: f32[>..] = [];
            utf8_to_codepoints(v.s,letters);
            return letters.len;
        },
        _ => { return -1; },
    }
}

fn scene_push(s: SceneNames&, name: const u8[:], n: json::Node?, choices: json::Node?, lanes: f32[>..]&) -> bool {
    let word,named = json::as_string(n);
    if named && choices {
        var at: i64 = 0;
        var choice: json::Node? = choices.first;
        while choice {
            let known,_ = json::as_string(choice);
            if known == word { lanes.push(at as f32); return true; }
            at += 1;
            choice .= choice.next;
        }
        return scene_fail(s,name,str("does not know \"",word,"\""));
    }
    let v,ok = json::as_f64(n);
    if !ok || !is_finite_f32(v as! f32) { return scene_fail(s,name,if n { "needs a number" } else { "is missing" }); }
    lanes.push(v as! f32);
    return true;
}

// A misspelled field would otherwise lose an edit without a word.
fn scene_known(s: SceneNames&, fields: json::Node&, all: json::Node&, table: const u8[:], value: json::Node&) -> bool {
    var member: json::Node? = value.first;
    while member {
        var found = false;
        var group: json::Node? = if table.len > 0 { all.first } else { fields };
        while group {
            var item: json::Node? = null;
            if table.len == 0 { item .= group.first; }
            else if scene_member(group,"rows") == table {
                let inner = json::member(group,"fields");
                if inner { item .= inner.first; }
            }
            while item {
                let plain,is_plain = json::as_string(item);
                if is_plain { found = found || plain == member.key; }
                else {
                    for kind in ["name","rows","list","text"] { found = found || scene_member(item,kind) == member.key; }
                }
                item .= item.next;
            }
            if table.len == 0 { break; }
            group .= group.next;
        }
        if !found { return scene_fail(s,member.key,"is not part of this scene"); }
        member .= member.next;
    }
    return true;
}

// The reverse of scene_describe. Counts come from the lists themselves.
recursive fn scene_compose(s: SceneNames&, fields: json::Node&, value: json::Node&, lanes: f32[>..]&, depth: i64) -> bool {
    var next: json::Node? = fields.first;
    while next {
        let item: json::Node& = next;
        next .= item.next;
        let plain,is_plain = json::as_string(item);
        if is_plain {
            let n = json::member(value,plain);
            if !scene_push(s,plain,n,null,lanes) { return false; }
            scene_bind(s,plain,lanes[lanes.len-1] as f64);
            continue;
        }
        if !scene_when(s,item) {
            if s.error.len > 0 { return false; }
            continue;
        }
        let fixed = json::member(item,"constant");
        if fixed {
            let v,_ = json::as_f64(fixed);
            lanes.push(v as! f32);
            continue;
        }
        let counted = scene_member(item,"count");
        if counted.len > 0 {
            let count = scene_length(json::member(value,counted));
            if count < 0 { return scene_fail(s,counted,"needs a list"); }
            scene_bind(s,counted,count as f64);
            lanes.push(count as f32);
            continue;
        }
        let named = scene_member(item,"name");
        if named.len > 0 {
            let n = json::member(value,named);
            let size,sized = json::as_i64(json::member(item,"lanes"));
            let start = lanes.len;
            if sized {
                if !n || scene_length(n) != size || !n.first { return scene_fail(s,named,str("needs ",size," numbers")); }
                var part: json::Node? = n.first;
                while part {
                    if !scene_push(s,named,part,null,lanes) { return false; }
                    part .= part.next;
                }
            } else if !scene_push(s,named,n,json::member(item,"values"),lanes) { return false; }
            scene_bind(s,named,lanes[start] as f64);
            continue;
        }
        let text = scene_member(item,"text");
        if text.len > 0 {
            let words,ok = json::as_string(json::member(value,text));
            if !ok { return scene_fail(s,text,"needs text"); }
            utf8_to_codepoints(words,lanes);
            continue;
        }
        let list = scene_member(item,"list");
        let table = scene_member(item,"rows");
        let name = if list.len > 0 { list } else { table };
        let rows = json::member(value,name);
        if !rows || !json_is_arr(rows) { return scene_fail(s,name,"needs a list"); }
        let inner = json::member(item,"fields");
        if list.len == 0 && (!inner || depth >= SCENE_DEPTH) { return scene_fail(s,name,"rows need \"fields\""); }
        var entry: json::Node? = rows.first;
        var row: i64 = 0;
        while entry {
            if list.len > 0 {
                if !scene_push(s,name,entry,null,lanes) { return false; }
            } else if inner {
                let mark = s.count;
                if !scene_known(s,inner,fields,name,entry) ||
                   !scene_compose(s,inner,entry,lanes,depth+1) { return scene_place(s,name,row); }
                s.count = mark;
            }
            row += 1;
            entry .= entry.next;
        }
    }
    return true;
}

root struct SceneText {
    on: bool = false,
    path: u8[>..] = [],
    assets: u8[>..] = [],
    description: u8[>..] = [],
    // The file as last read or written here, and a candidate that must
    // stay the same for one more poll before it counts as saved.
    seen: u8[>..] = [],
    fresh: u8[>..] = [],
    poll_at: i64 = 0,
    error: u8[>..] = [],
    // Why the running scene is older than the file, if it is.
    refused: u8[>..] = [],
}

fn scene_text_open(t: SceneText&, assets_dir: const u8[:], path: const u8[:], wanted: bool) -> bool {
    t.path.append(path);
    t.assets.append(assets_dir);
    return scene_text_describe(t,wanted);
}

fn scene_text_describe(t: SceneText&, wanted: bool) -> bool {
    t.error.clear();
    t.description.clear();
    if !read_file(str(t.assets,"/scene.json"),t.description) {
        if !wanted && !file_exists(t.path) { return true; }
        t.description.clear();
        t.description.append(INK_SCENE);
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed,why = parse_json(t.description,doc,decoded);
    let fields = json::member(parsed,"fields");
    if !fields || !fields.first {
        format(t.error,"scene.json: ",if why.len > 0 { why[..] } else { "needs \"fields\"" });
        return false;
    }
    t.on = true;
    return true;
}

fn scene_report(names: const SceneNames&, error: u8[>..]&) {
    error.clear();
    for i in names.trail.len {
        let at = names.trail[names.trail.len-1-i];
        format(error,at.name,"[",at.row,"]: ");
    }
    error.append(names.error);
}

fn scene_text_parse(description: const u8[:], text: const u8[:], lanes: f32[>..]&, error: u8[>..]&) -> bool {
    error.clear();
    lanes.clear();
    var layout: json::Node[>..] = [];
    var words: u8[>..] = [];
    let root,flaw = parse_json(description,layout,words);
    let fields = json::member(root,"fields");
    guard fields else {
        format(error,"scene.json: ",if flaw.len > 0 { flaw[..] } else { "needs \"fields\"" });
        return false;
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let parsed,why = parse_json(text,doc,decoded);
    if !parsed {
        // Editors count lines, the parser counts bytes.
        let _,position,placed = split_once(why," at byte ");
        let at,ok = parse_int(position);
        if placed && ok {
            var line: i64 = 1;
            for c in text[..clamp(at,0,text.len)] { if c == '\n' { line += 1; } }
            format(error,"line ",line,": ");
        }
        error.append(why);
        return false;
    }
    var names = SceneNames {};
    let valid = scene_known(names,fields,fields,"",parsed) && scene_compose(names,fields,parsed,lanes,0);
    if !valid { scene_report(names,error); }
    return valid;
}

fn scene_text_format(description: const u8[:], lanes: const f32[:], out: u8[>..]&, error: u8[>..]&) -> bool {
    error.clear();
    var layout: json::Node[>..] = [];
    var words: u8[>..] = [];
    let root,flaw = parse_json(description,layout,words);
    let fields = json::member(root,"fields");
    guard fields else {
        format(error,"scene.json: ",if flaw.len > 0 { flaw[..] } else { "needs \"fields\"" });
        return false;
    }
    var rows: SceneRow[>..] = [];
    var pos: i64 = 0;
    var first = true;
    // Find the rows of every table before writing any of them.
    var found = SceneNames {};
    if !scene_describe(found,fields,lanes,pos,false,first,0,rows,out) { scene_report(found,error); return false; }
    if pos != lanes.len { format(error,"the description covers ",pos," of ",lanes.len," numbers"); return false; }
    pos = 0;
    first = true;
    var names = SceneNames {};
    out.clear();
    out.push('{');
    if !scene_describe(names,fields,lanes,pos,true,first,0,rows,out) { scene_report(names,error); return false; }
    out.append("\n}\n");
    // Never publish a file that would not load as the same scene.
    var back: f32[>..] = [];
    if !scene_text_parse(description,out,back,error) { return false; }
    if back.len != lanes.len { error.append("the text lost numbers"); return false; }
    for v,i in lanes { if back[i] != v { format(error,"the text changed number ",i); return false; } }
    return true;
}

fn scene_text_write(t: SceneText&, lanes: const f32[:]) -> bool {
    var out: u8[>..] = [];
    if !scene_text_format(t.description,lanes,out,t.error) { return false; }
    if (out[..] != t.seen[..] || !file_exists(t.path)) && !write_file_atomic(t.path,out) { t.error.append("cannot write the file"); return false; }
    t.seen.clear();
    t.seen.append(out);
    // The file and the game agree again.
    t.refused.clear();
    return true;
}

// The game's own description, or Ink's when it has none.
fn scene_description(t: const SceneText&, out: u8[>..]&) {
    out.clear();
    if !read_file(str(t.assets,"/scene.json"),out) { out.clear(); out.append(INK_SCENE); }
}

// True once for every save that changed the file or its description. The caller parses `seen`.
fn scene_text_changed(t: SceneText&) -> bool {
    if t.path.len == 0 { return false; }
    let now = clock_ns();
    if now < t.poll_at { return false; }
    t.poll_at = now+50000000;
    // `pen scene` can write the first text while the game is running.
    if !t.on {
        if !file_exists(t.path) { t.refused.clear(); return false; }
        if !scene_text_describe(t,true) { scene_text_refuse(t); return false; }
    }
    var text: u8[>..] = [];
    var description: u8[>..] = [];
    if !read_file(t.path,text) { return false; }
    scene_description(t,description);
    if text[..] == t.seen[..] && description[..] == t.description[..] { return false; }
    // Wait until both files stay the same, in case a save is halfway.
    let now_on_disk = str(description,"\0",text);
    if now_on_disk[..] != t.fresh[..] { t.fresh.clear(); t.fresh.append(now_on_disk); return false; }
    t.fresh.clear();
    t.description.clear();
    t.description.append(description);
    t.seen.clear();
    t.seen.append(text);
    return true;
}

fn scene_text_refuse(t: SceneText&) {
    t.refused.clear();
    format(t.refused,"main.scene.json: ",t.error);
}

// The game has seen the file as it is on disk now.
fn scene_text_settled(t: SceneText&) -> bool {
    var text: u8[>..] = [];
    if !t.on || !read_file(t.path,text) { return true; }
    var description: u8[>..] = [];
    scene_description(t,description);
    return text[..] == t.seen[..] && description[..] == t.description[..];
}
