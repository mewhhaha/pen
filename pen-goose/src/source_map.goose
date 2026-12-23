// Source Map revision 3. Wasm byte offsets are columns of generated line 0.
// Keep encoded maps with the module and expand them only for diagnostics.
import std;
import json;
import json_parse;
import base64;
import text_util;
import protocol;

const VLQ_DIGITS: const u8[:] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn source_vlq(text: const u8[:], cursor: i64&) -> i64, bool {
    var shift: i64 = 0;
    var value: i64 = 0;
    while cursor < text.len && shift < 32 {
        let c = text[cursor];
        cursor += 1;
        var digit: i64 = 0;
        if c >= 'A' && c <= 'Z' { digit = c as i64 - 65; }
        else if c >= 'a' && c <= 'z' { digit = c as i64 - 71; }
        else if c >= '0' && c <= '9' { digit = c as i64 + 4; }
        else if c == '+' { digit = 62; }
        else if c == '/' { digit = 63; }
        else { return 0,false; }
        value |= (digit&31)<<shift;
        if digit < 32 {
            if (value&1) != 0 { return -(value>>1),true; }
            return value>>1,true;
        }
        shift += 5;
    }
    return 0,false;
}

fn source_map_bytes(url: const u8[:], raw: u8[>..]&) -> bool {
    // External URLs belong to browser development tools. Never fetch them.
    if !starts_with(url,"data:application/json;") { return false; }
    let comma = find(url,",");
    if comma < 7 || url[comma-7..comma] != ";base64" { return false; }
    let data = url[comma+1..];
    if data.len%4 == 0 { return base64::decode(raw,data); }
    // Some tools omit the final padding.
    var padded: u8[>..] = [];
    padded.append(data);
    while padded.len%4 != 0 { padded.push('='); }
    return base64::decode(raw,padded);
}

struct SourceSegment {
    offset: u32,
    order: u32,
    file: u32,
    line: u32,
    column: u32,
}

root struct SourceMap {
    files: StrSpan[>..] = [],
    names: u8[>..] = [],
    prefix: i64 = 0,
    segments: SourceSegment[>..] = [],
}

fn source_segments(text: const u8[:], locations: SourceMap&) -> bool {
    var position: i64[4] = [0;4];
    var cursor: i64 = 0;
    var ordered = true;
    while cursor < text.len && text[cursor] != ';' {
        if text[cursor] == ',' { cursor += 1; continue; }
        var fields: i64 = 0;
        while cursor < text.len && text[cursor] != ',' && text[cursor] != ';' {
            let delta,ok = source_vlq(text,cursor);
            if !ok || fields == 5 { return false; }
            // The optional fifth field indexes the source's identifiers.
            // Backtraces take the function name from the Wasm module.
            if fields < 4 {
                position[fields] += delta;
                if position[fields] < 0 || position[fields] > 4294967295 { return false; }
            }
            if fields == 0 && delta < 0 { ordered = false; }
            fields += 1;
        }
        if fields != 1 && (fields < 4 || position[1] >= locations.files.len) { return false; }
        let file: u32 = if fields == 1 { 0xffffffff } else { position[1] as! u32 };
        locations.segments.push(SourceSegment {position[0] as! u32, locations.segments.len as! u32,
                                             file, position[2] as! u32,position[3] as! u32});
    }
    if !ordered {
        sort(locations.segments) { a,b => a.offset < b.offset || (a.offset == b.offset && a.order < b.order) };
    }
    return true;
}

fn read_source_map(raw: u8[:], locations: SourceMap&) -> bool {
    if !valid_utf8_bytes(raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if !root || err.len != 0 { return false; }
    let version,number = json::as_i64(json::member(root,"version"));
    if !number || version != 3 { return false; }
    let files = json::member(root,"sources");
    if !files || !json_is_arr(files) { return false; }
    let prefix,has_prefix = json::as_string(json::member(root,"sourceRoot"));
    if has_prefix && prefix.len != 0 {
        var end = prefix.len;
        while end > 0 && prefix[end-1] == '/' { end -= 1; }
        locations.names.append(prefix[..end]);
        locations.names.push('/');
        locations.prefix = end+1;
    }
    var item .= files.first;
    while item {
        let file,ok = json::as_string(item);
        let start = locations.names.len;
        if ok { locations.names.append(file); }
        locations.files.push(StrSpan {start,locations.names.len-start});
        item .= item.next;
    }
    let text,mapped = json::as_string(json::member(root,"mappings"));
    return mapped && source_segments(text,locations);
}

fn source_line(out: u8[>..]&, locations: const SourceMap&, offset: i64) {
    var lo: i64 = 0;
    var hi = locations.segments.len;
    while lo < hi {
        let mid = (lo+hi)/2;
        if locations.segments[mid].offset as i64 <= offset { lo = mid+1; }
        else { hi = mid; }
    }
    if lo == 0 { return; }
    let row = locations.segments[lo-1];
    if row.file == 0xffffffff { return; }
    let file = locations.files[row.file as i64];
    out.append("\n                at ");
    out.append(locations.names[..locations.prefix]);
    out.append(locations.names[file.start..file.start+file.len]);
    format(out,":",row.line as i64+1,":",row.column as i64+1);
}
