// Names are checkout metadata. The host exchanges only tags and f32
// lanes. Each language plugin owns the spellings in its generated code.
import std;
import os;
import json;
import json_parse;
import packets;
import protocol;
import text_util;
import math_ext;

const FIELD_FLOAT: i64 = 0;
const FIELD_INTEGER: i64 = 1;
const FIELD_FLAG: i64 = 2;

struct ProtocolField { name: StrSpan, kind: i64 }
struct Declaration { name: StrSpan, tag: i64, event: bool, first: i64, width: i64 }
root struct Declarations {
    names: u8[>..] = [],
    items: Declaration[>..] = [],
    fields: ProtocolField[>..] = [],
}

fn declaration_name(d: const Declarations&, s: StrSpan) -> const u8[:] {
    return d.names[s.start..s.start+s.len];
}

fn register_name(d: Declarations&, name: const u8[:]) -> StrSpan {
    let span = StrSpan { start: d.names.len, len: name.len };
    d.names.append(name);
    return span;
}

fn read_declaration(d: Declarations&, entry: json::Node&, event: bool, err: u8[>..]&) -> bool {
    let tag,ok = json::as_i64(json::member(entry,"tag"));
    if !ok || tag < 1 || tag > MAX_EXTENSION_TAG || entry.key.len == 0 {
        format(err,"invalid protocol name or tag for ",entry.key); return false;
    }
    for old in d.items {
        if (old.tag == tag && old.event == event) || declaration_name(d,old.name) == entry.key {
            format(err,"duplicate protocol name or tag for ",entry.key); return false;
        }
    }
    var key = entry.first;
    while key {
        if key.key != "tag" && key.key != "doc" && key.key != "fields" {
            format(err,"unknown key ",entry.key,".",key.key); return false;
        }
        key .= key.next;
    }
    let first = d.fields.len;
    let fields = json::member(entry,"fields");
    if fields {
        match fields.val {
            Null => {},
            Obj => {},
            _ => { format(err,entry.key,".fields must be an object"); return false; },
        }
        var cur = fields.first;
        while cur {
            let value,valid = json::as_string(cur);
            var kind = FIELD_FLOAT;
            if value == "flag" { kind = FIELD_FLAG; }
            else if value == "integer" { kind = FIELD_INTEGER; }
            else if !valid || value != "f32" {
                format(err,entry.key,".",cur.key," must be f32, integer or flag"); return false;
            }
            let name = register_name(d,cur.key);
            d.fields.push(ProtocolField { name: name, kind: kind });
            cur .= cur.next;
        }
    }
    let width = d.fields.len-first;
    if (event && width > 3) || (!event && width == 0) {
        format(err,"invalid field count for ",entry.key); return false;
    }
    let name = register_name(d,entry.key);
    d.items.push(Declaration { name: name, tag: tag, event: event, first: first, width: width });
    return true;
}

fn read_declarations(d: Declarations&, dir: const u8[:], err: u8[>..]&) -> bool {
    let path = str(dir,"/pen.json");
    if !file_exists(path) { return true; }
    var raw: u8[>..] = [];
    if !read_file(path,raw) { format(err,"cannot read ",path); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,msg = parse_json(raw,nodes,decoded);
    if !root { format(err,path,": ",msg); return false; }
    let declared = json::member(root,"protocol");
    guard declared else { return true; }
    match declared.val {
        Null => { return true; },
        Obj => {},
        _ => { err.append("protocol must be an object"); return false; },
    }
    var group = declared.first;
    while group {
        if group.key != "events" && group.key != "sections" {
            format(err,"unknown protocol key ",group.key); return false;
        }
        match group.val {
            Null => {},
            Obj => {},
            _ => { format(err,"protocol.",group.key," must be an object"); return false; },
        }
        var entry = group.first;
        while entry {
            if !read_declaration(d,entry,group.key == "events",err) { return false; }
            entry .= entry.next;
        }
        group .= group.next;
    }
    return true;
}

fn field_holds(kind: i64, x: f32) -> bool {
    if kind == FIELD_FLAG { return x == 0.0 || x == 1.0; }
    if kind == FIELD_INTEGER { return x >= 0.0 && x <= 16777215.0 && (x as! i64) as f32 == x; }
    return is_finite_f32(x);
}

fn event_tag(d: const Declarations&, name: const u8[:], values: const f32[:], err: u8[>..]&) -> i64 {
    let n,numeric = parse_int(name);
    if numeric && n >= 0 && n <= 4294967295 { return n; }
    for item in d.items {
        if !item.event || !str_eq_ci(name,declaration_name(d,item.name)) { continue; }
        if item.width != values.len { format(err,name," takes ",item.width," values"); return -1; }
        for i in item.width {
            let field = d.fields[item.first+i];
            if !field_holds(field.kind,values[i]) {
                format(err,"invalid value for ",name,".",declaration_name(d,field.name)); return -1;
            }
        }
        return item.tag;
    }
    format(err,"pen.json declares no event ",name);
    return -1;
}

fn describe_section(d: const Declarations&, item: const Declaration&, values: const f32[:], out: u8[>..]&) -> bool {
    if values.len%item.width != 0 { return false; }
    for i in values.len {
        if !field_holds(d.fields[item.first+i%item.width].kind,values[i]) { return false; }
    }
    out.append("{\"section\":");
    json::format_string(out,declaration_name(d,item.name));
    out.append(",\"records\":[");
    for i in values.len/item.width {
        if i > 0 { out.push(','); }
        out.push('{');
        for j in item.width {
            if j > 0 { out.push(','); }
            let field = d.fields[item.first+j];
            json::format_string(out,declaration_name(d,field.name));
            out.push(':');
            let x = values[i*item.width+j];
            if field.kind == FIELD_FLAG {
                if x == 0.0 { out.append("false"); } else { out.append("true"); }
            } else if field.kind == FIELD_INTEGER { format(out,x as! i64); }
            else { format(out,x as f64); }
        }
        out.push('}');
    }
    out.append("]}");
    return true;
}

fn write_sections(dir: const u8[:], frame: i64, packet: const f32[:], lay: const PacketLayout&, d: const Declarations&) -> bool {
    if lay.extensions_count == 0 { return true; }
    var out: u8[>..] = [];
    format(out,"{\"frame\":",frame,",\"sections\":[");
    var first = true;
    var at = lay.extras_end+2;
    while at < packet.len {
        let tag = packet[at] as! i64;
        let width = packet[at+1] as! i64;
        let lanes = packet[at+2..at+2+width];
        at += 2+width;
        if tag == PROVENANCE_TAG { continue; }
        if !first { out.push(','); }
        first = false;
        var typed = false;
        for item in d.items {
            if !item.event && item.tag == tag {
                typed = describe_section(d,item,lanes,out);
                break;
            }
        }
        if typed { continue; }
        format(out,"{\"tag\":",tag,",\"values\":[");
        for j in lanes.len {
            if j > 0 { out.push(','); }
            if is_finite_f32(lanes[j]) { format(out,lanes[j] as f64); }
            else { out.append("null"); }
        }
        out.append("]}");
    }
    out.append("]}\n");
    return append_file(str(dir,"/extensions.jsonl"),out);
}
