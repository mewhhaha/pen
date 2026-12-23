// Optional, packet-local development metadata. A malformed or ambiguous
// block must never attribute a fault to a different object or source file.
import std;
import json;
import json_parse;
import text_util;
import packets;

fn origin_keys(node: json::Node?, keys: const u8[:][:]) -> bool {
    if !node || !json_is_obj(node) { return false; }
    var seen: u32 = 0;
    var child = node.first;
    while child {
        var bit: u32 = 0;
        for key,i in keys {
            if child.key == key { bit = (1 as u32) << i; break; }
        }
        if bit == 0 || (seen & bit) != 0 { return false; }
        seen |= bit;
        child .= child.next;
    }
    return true;
}

fn origin_number(node: json::Node?, key: const u8[:]) -> i64 {
    let n,ok = json::as_i64(json::member(node,key));
    return if ok && n >= 0 && n <= 4294967295 { n } else { -1 };
}

fn origin_present(node: json::Node?) -> bool {
    if !node { return false; }
    match node.val {
        Null => { return false; },
        _ => { return true; },
    }
    return false;
}

fn origin_label(node: json::Node?, key: const u8[:], out: u8[>..]&) -> bool {
    let field = json::member(node,key);
    if !origin_present(field) { return true; }
    let text,ok = json::as_string(field);
    if !ok || text.len == 0 || text.len > MAX_PROVENANCE_TEXT { return false; }
    format(out," ",key," ");
    json::format_string(out,text);
    return true;
}

fn read_packet_origin(values: const f32[:], end: i64, lane: i64, out: u8[>..]&) -> bool {
    if values.len == 0 || values.len > MAX_PROVENANCE_LANES { return false; }
    var raw: u8[>..] = [];
    for value in values {
        if !(value >= 0.0 && value <= 255.0) || ((value as! u8) as f32) != value { return false; }
        raw.push(value as! u8);
    }
    if !valid_utf8_bytes(raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,error = parse_json(raw,nodes,decoded);
    let top: const u8[:][2] = ["version","entries"];
    let keys: const u8[:][5] = ["first","end","object","system","source"];
    let span: const u8[:][3] = ["file","start","end"];
    if error.len != 0 || !origin_keys(root,top) || origin_number(root,"version") != 1 { return false; }
    let entries = json::member(root,"entries");
    if !entries || !json_is_arr(entries) { return false; }
    var count: i64 = 0;
    var previous: i64 = 0;
    var entry = entries.first;
    var message: u8[>..] = [];
    var labels: u8[>..] = [];
    while entry {
        count += 1;
        if count > MAX_PROVENANCE_ENTRIES || !origin_keys(entry,keys) { return false; }
        let first = origin_number(entry,"first");
        let last = origin_number(entry,"end");
        if first < previous || last <= first || last > end { return false; }
        previous = last;
        labels.clear();
        if !origin_label(entry,"object",labels) || !origin_label(entry,"system",labels) { return false; }
        let source = json::member(entry,"source");
        if origin_present(source) {
            if !origin_keys(source,span) { return false; }
            let file,ok = json::as_string(json::member(source,"file"));
            let start = origin_number(source,"start");
            let stop = origin_number(source,"end");
            if !ok || file.len == 0 || file.len > MAX_PROVENANCE_TEXT || start < 0 || stop < start { return false; }
            labels.append(" source ");
            json::format_string(labels,file);
            format(labels,":",start,"..",stop," (UTF-8 bytes)");
        }
        if labels.len == 0 { return false; }
        if lane >= first && lane < last { format(message,"; application provenance:",labels); }
        entry .= entry.next;
    }
    out.append(message);
    return true;
}
