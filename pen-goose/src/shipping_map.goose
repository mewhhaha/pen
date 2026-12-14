// Binaryen 133 uses the first source position as its "no location" value.
// Bias source lines during optimization and undo the bias afterwards.
// Only the first mapped segment changes because later lines are relative.
import std;
import json;
import text_util;

const VLQ_DIGITS: const u8[:] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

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
            var shift: i64 = 0;
            var value: i64 = 0;
            loop {
                if cursor == text.len || shift >= 60 { return false; }
                let digit = find(VLQ_DIGITS,text[cursor..cursor+1]);
                if digit < 0 { return false; }
                cursor += 1;
                value |= (digit&31)<<shift;
                if digit < 32 { break; }
                shift += 5;
            }
            if fields == 2 {
                start = at;
                end = cursor;
                line = (if (value&1) == 0 { value>>1 } else { -(value>>1) })+delta;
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
    let root,err = json::parse(raw,doc,decoded);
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
