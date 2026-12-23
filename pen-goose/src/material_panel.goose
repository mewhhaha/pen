// The editor can repair files that the renderer rejects. Read only the
// panel's fields here. The renderer reports its own loading result.
import std;
import json;
import json_parse;
import os;
import protocol;
import packets;
import tunables;
import text_util;
import math_ext;

struct MaterialPanel {
    numbers: f32[8] = [1.0,1.0,1.0,1.0,0.0,0.0,0.0,0.0],
    present: bool[2] = [false;2],
    seen: bool[4] = [false;4],
    first: i64 = -1,
    last: i64 = -1,
    count: i64 = 0,
}

fn panel_field(r: json::Reader&, key: const u8[:], panel: MaterialPanel&, field: i64,
               shader: u8[>..]&, texture: u8[>..]&) {
    panel.count += 1;
    let names: const u8[:][4] = ["color","instanceParameters","shader","texture"];
    var name: u8[>..] = [];
    let _,ok = json::decode_string(key,0,key.len,name);
    if !ok { json::fail(r,"invalid key"); return; }
    var id: i64 = -1;
    for s,i in names { if s == name[..] { id = i; break; } }
    if id < 0 { json::skip(r); return; }
    if panel.seen[id] { json::fail(r,"duplicate material property"); return; }
    panel.seen[id] = true;
    var decoded: u8[>..] = [];
    if id == 2 { shader.append(json::read_string(r,decoded)); return; }
    if json::peek(r) == 'n' {
        if field >= 0 && field/4 == id { panel.first = r.pos; panel.last = r.pos+4; }
        json::word(r,"null"); return;
    }
    if id == 3 { texture.append(json::read_string(r,decoded)); return; }
    if field >= 0 && field/4 != id { json::skip(r); return; }
    panel.present[id] = true;
    var n: i64 = 0;
    json::each_element(r) {
        let start = r.pos;
        let v = json::read_number(r);
        if n < 4 {
            let at = id*4+n;
            panel.numbers[at] = v as! f32;
            if !is_finite_f32(panel.numbers[at]) { json::fail(r,"invalid material number"); }
            if at == field { panel.first = start; panel.last = r.pos; }
        }
        n += 1;
    }
    if n != 4 { json::fail(r,"expected four material numbers"); }
}

fn panel_codes(text: const u8[:], reply: f32[>..]&) {
    let at = reply.len;
    reply.push(0.0);
    utf8_to_codepoints(text,reply);
    reply[at] = (reply.len-at-1) as f32;
}

fn panel_edit(path: const u8[:], field: i64, value: f32, reply: f32[>..]&) -> bool {
    if field >= 8 || !is_finite_f32(value) { return false; }
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false; }
    var panel = MaterialPanel {};
    var shader: u8[>..] = [];
    var texture: u8[>..] = [];
    var r = json::reader(raw);
    json::each_member(r) { k => panel_field(r,k,panel,field,shader,texture); }
    if !json::finish(r) { return false; }
    if field < 0 {
        reply.append(panel.numbers[..]);
        for flag in panel.present { reply.push(if flag { 1.0 } else { 0.0 }); }
        panel_codes(shader,reply);
        panel_codes(texture,reply);
        return reply.len <= MAX_SERVICE_DATA+4;
    }
    var out: u8[>..] = [];
    if panel.present[field/4] {
        // Preserve the spelling, spacing and order of every other token.
        out.append(raw[..panel.first]);
        out.append(lane_decimal(value));
        out.append(raw[panel.last..]);
    } else {
        // Insert an absent vector (or replace null), then pretty-print
        // in source order using the host's f32 -> JSON number conversion.
        var body: u8[>..] = [];
        if panel.first < 0 {
            var end = raw.len;
            while end > 0 && raw[end-1] != '}' { end -= 1; }
            if end == 0 { return false; }
            body.append(raw[..end-1]);
            if panel.count > 0 { body.push(','); }
            json::format_key(body,if field < 4 { "color" } else { "instanceParameters" });
            panel.last = end-1;
        } else { body.append(raw[..panel.first]); }
        panel.numbers[field] = value;
        body.push('[');
        for i in 4 {
            if i > 0 { body.push(','); }
            json::format_number(body,panel.numbers[field/4*4+i] as f64);
        }
        body.push(']');
        body.append(raw[panel.last..]);
        var doc: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let root,_ = parse_json(body,doc,decoded);
        if !root || !write_json_value(root,out,0,true) { return false; }
        out.push('\n');
    }
    return write_file_atomic(path,out);
}
