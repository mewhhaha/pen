// Compare snapshots by bits. Only display Ink section labels when both
// builds opt in and both snapshots have complete, well-formed sections.
import std;
import binary;
import os;
import json;
import json_parse;
import ink_saved;
import ink_restore;
import protocol;
import packets;
import codegen;
import sha256;

fn label_lane(out: u8[>..]&, width: i64, lane: i64) {
    if width == 0 { format(out,"lane ",lane); return; }
    let stride = width+1;
    let offset = lane%stride;
    format(out,"entity ",lane/stride);
    if offset == 0 { out.append("'s flag"); }
    else { format(out," lane ",offset-1); }
}

fn difference_value(out: u8[>..]&, value: f32) {
    let v = str(value);
    if ends_with(v,".0") { out.append(v[..v.len-2]); }
    else { out.append(v); }
}

fn lane_difference(out: u8[>..]&, width: i64, was: const f32[:], now: const f32[:]) {
    var count: i64 = 0;
    for i in min(was.len,now.len) {
        if binary::bits_of_f32(was[i]) == binary::bits_of_f32(now[i]) { continue; }
        if count < 8 {
            if count > 0 { out.append("; "); }
            label_lane(out,width,i);
            out.append(": ");
            difference_value(out,was[i]);
            out.append(" -> ");
            difference_value(out,now[i]);
        }
        count += 1;
    }
    if count > 8 { format(out,"; and ",count-8," more"); }
    if was.len != now.len {
        if count > 0 { out.append("; "); }
        format(out,was.len," lanes, ",now.len," here");
    }
    out.push('\n');
}

fn find_section(sections: const SavedSection[:], key: i64) -> i64 {
    for section,i in sections { if section.key == key { return i; } }
    return -1;
}

fn state_difference(before: const StateAdapter&, after: const StateAdapter&,
                    was: const f32[:], now: const f32[:], out: u8[>..]&) {
    var a: SavedSection[>..] = [];
    var b: SavedSection[>..] = [];
    let start = out.len;
    if saved_sections(before,was,a) && saved_sections(after,now,b) {
        var reordered = false;
        for old,i in a {
            let at = find_section(b,old.key);
            if at < 0 { format(out,"section ",old.key,": only in the reference's\n"); continue; }
            if at != i { reordered = true; }
            let next = b[at];
            if old.version != next.version || old.width != next.width {
                format(out,"section ",old.key,": version ",old.version," width ",old.width,
                       " -> version ",next.version," width ",next.width,"\n");
                continue;
            }
            let left = was[old.start..old.start+old.len];
            let right = now[next.start..next.start+next.len];
            if bytes_of(left) != bytes_of(right) {
                format(out,"section ",old.key," (version ",old.version,"): ");
                lane_difference(out,old.width,left,right);
            }
        }
        for item in b {
            if find_section(a,item.key) < 0 { format(out,"section ",item.key,": only in this build's\n"); }
        }
        if out.len == start && reordered { out.append("sections in another order\n"); }
    }
    // A header or an adapter-specific gap can also differ.
    if out.len == start { lane_difference(out,0,was,now); }
}

// The schema is already embedded in the CLI for language bindings. Resolve
// names only once a packet differs, with the same widths as code generation.
fn label_field(fields: json::Node?, offset: i64, out: u8[>..]&) -> i64 {
    if !fields { return -1; }
    var field .= fields.first;
    var at: i64 = 0;
    while field {
        let n = field_width(field);
        if n <= 0 { return -1; }
        if at <= offset && offset < at+n {
            out.append(field.key);
            if n > 1 { format(out,"[",offset-at,"]"); }
        }
        at += n;
        field .= field.next;
    }
    return at;
}

fn section_extent(header: json::Node?, packet: const f32[:], section: const u8[:], records: bool) -> i64 {
    if !header { return -1; }
    var field .= header.first;
    var at: i64 = 0;
    while field && at < packet.len {
        let name,named = json::as_string(json::member(field,"section"));
        if named && name == section {
            let of,_ = json::as_string(json::member(field,"of"));
            if records == (of == "count") {
                let v,ok = whole_nonneg(packet[at]);
                return if ok { v } else { -1 };
            }
        }
        at += field_width(field);
        field .= field.next;
    }
    return -1;
}

fn packet_lane(packet: const f32[:], lane: i64, label: u8[>..]&) {
    var raw: u8[>..] = [];
    raw.append(embed_file("../../protocol/schema.json"));
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    let render = json::member(root,"render");
    let header = json::member(render,"header");
    if lane < PACKET_HEADER_FLOATS {
        let _ = label_field(header,lane,label);
        return;
    }
    let sections = json::member(render,"sections");
    if !sections { return; }
    var item .= sections.first;
    var at = PACKET_HEADER_FLOATS;
    while item {
        let key,_ = json::as_string(json::member(item,"name"));
        let kind,_ = json::as_string(json::member(item,"kind"));
        let fields = json::member(json::member(item,"record"),"fields");
        let records = kind == "records";
        let width = if records { label_field(fields,-1,label) } else { 1 };
        let count = if kind == "trailing" { packet.len-at } else { section_extent(header,packet,key,records) };
        if width < 1 || count < 0 { return; }
        let end = at+width*count;
        if lane < end {
            format(label,key,"[",(lane-at)/width,"]");
            if records {
                label.push('.');
                let _ = label_field(fields,(lane-at)%width,label);
            }
            return;
        }
        at = end;
        item .= item.next;
    }
}

fn packet_difference(was: const f32[:], now: const f32[:], before: u64, after: u64, out: u8[>..]&) {
    out.append("packet hash ");
    append_hex_u64(out,before);
    out.append(" -> ");
    append_hex_u64(out,after);
    out.push('\n');
    for i in min(was.len,now.len) {
        if binary::bits_of_f32(was[i]) == binary::bits_of_f32(now[i]) { continue; }
        var label: u8[>..] = [];
        packet_lane(was,i,label);
        if label.len > 0 { format(out,label," (lane ",i,")"); }
        else { format(out,"packet lane ",i); }
        format(out,": ",was[i]," -> ",now[i],"\n");
        break;
    }
    if was.len != now.len { format(out,was.len," packet lanes, ",now.len," here\n"); }
}
