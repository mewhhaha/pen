// Binaryen 133 uses the first source position as its "no location" value.
// Bias source lines during optimization and undo the bias afterwards.
// Only the first mapped segment changes because later lines are relative.
import std;
import json;
import json_parse;
import text_util;
import source_map;

fn shift_mapping(text: const u8[:], delta: i64, out: u8[>..]&) -> bool {
    if contains(text,';') { return false; }
    var cursor: i64 = 0;
    while cursor < text.len {
        var fields: i64 = 0;
        var start: i64 = 0;
        var end: i64 = 0;
        var line: i64 = 0;
        while cursor < text.len && text[cursor] != ',' {
            let at = cursor;
            let value,ok = source_vlq(text,cursor);
            if !ok { return false; }
            if fields == 2 {
                start = at;
                end = cursor;
                line = value+delta;
            }
            fields += 1;
        }
        if fields >= 4 {
            if line < 0 { return false; }
            out.append(text[..start]);
            var n = line<<1;
            while n >= 32 { out.push(VLQ_DIGITS[32+(n&31)]); n >>= 5; }
            out.push(VLQ_DIGITS[n]);
            out.append(text[end..]);
            return true;
        }
        cursor += 1;
    }
    out.append(text);
    return true;
}

fn shift_map(raw: u8[:], delta: i64, out: u8[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if !root || err.len != 0 || !json_is_obj(root) { return false; }
    let mapping,ok = json::as_string(json::member(root,"mappings"));
    var shifted: u8[>..] = [];
    if !ok || !shift_mapping(mapping,delta,shifted) { return false; }
    out.push('{');
    var item .= root.first;
    while item {
        json::format_key(out,item.key);
        if item.key == "mappings" { json::format_string(out,shifted); }
        else if !write_json_value(item,out,1,false) { return false; }
        item .= item.next;
        if item { out.push(','); }
    }
    out.push('}');
    return true;
}
