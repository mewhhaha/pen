import std;
import json;

fn str_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

fn json_is_arr(n: const json::Node&) -> bool {
    match n.val {
        Arr => { return true; },
        _ => { return false; },
    }
    return false;
}

fn json_is_obj(n: const json::Node&) -> bool {
    match n.val {
        Obj => { return true; },
        _ => { return false; },
    }
    return false;
}

fn safe_relative(path: const u8[:]) -> bool {
    if path.len == 0 || path.len > 4096 { return false; }
    var start: i64 = 0;
    for i in path.len+1 {
        if i == path.len || path[i] == '/' {
            if i == start || path[start..i] == "." || path[start..i] == ".." { return false; }
            start = i+1;
        } else if path[i] < 32 || path[i] == '\\' || path[i] == ':' { return false; }
    }
    return true;
}

fn raw_field(text: const u8[:], key: const u8[:]) -> const u8[:] {
    var r = json::reader(text);
    var first: i64 = 0;
    var last: i64 = 0;
    json::each_member(r) {
        let begin = r.pos;
        json::skip(r);
        // each_member exposes the original spelling, while the manifest
        // tree used for selection has already decoded escaped keys.
        var equal = it == key;
        if contains(it,'\\') {
            var bytes: u8[>..] = [];
            let name,ok = json::decode_string(it,0,it.len,bytes);
            equal = ok && name == key;
        }
        if equal { first = begin; last = r.pos; }
    }
    if first == last { return "{}"; }
    return text[first..last];
}

fn ascii_lower_byte(b: u8) -> u8 {
    if b >= 'A' && b <= 'Z' { return b + 32; }
    return b;
}

fn str_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]) { return false; }
    }
    return true;
}

// A shot owns its own PNG and the matching golden and difference previews.
fn visual_component(name: const u8[:]) -> bool {
    return name.len <= 240 && safe_relative(name) && !contains(name,'/');
}

fn visual_file(name: const u8[:]) -> bool {
    return name.len > 4 && visual_component(name) && ends_with(name,".png") &&
           !ends_with(name,".golden.png") && !ends_with(name,".diff.png");
}

fn json_line(out: u8[>..]&, depth: i64) {
    out.push('\n');
    for _ in depth { out.append("  "); }
}

// Preserve object order for both compact pipeline hashes and checkout edits.
recursive fn write_json_value(node: json::Node?, out: u8[>..]&, depth: i64, pretty: bool) -> bool {
    if depth > 128 { return false; }
    if !node { out.append("null"); return true; }
    var obj = false;
    match node.val {
        Null => { out.append("null"); return true; },
        Bool v => { json::format_bool(out,v.v); return true; },
        Int v => { json::format_int(out,v.v); return true; },
        Num v => { json::format_number(out,v.v); return true; },
        Str v => { json::format_string(out,v.s); return true; },
        Arr => {},
        Obj => { obj = true; },
    }
    out.push(if obj { '{' } else { '[' });
    var child .= node.first;
    while child {
        if pretty { json_line(out,depth+1); }
        if obj {
            json::format_key(out,child.key);
            if pretty { out.push(' '); }
        }
        if !write_json_value(child,out,depth+1,pretty) { return false; }
        child .= child.next;
        if child { out.push(','); }
    }
    if pretty && node.first { json_line(out,depth); }
    out.push(if obj { '}' } else { ']' });
    return true;
}

fn valid_utf8_bytes(mem: const u8[:]) -> bool {
    // Reject malformed byte sequences, retaining literal U+FFFD.
    var pos: i64 = 0;
    var valid = true;
    each_utf8(mem) {
        if it == 0xfffd && (pos+3 > mem.len || mem[pos] != 0xef || mem[pos+1] != 0xbf || mem[pos+2] != 0xbd) {
            valid = false;
        }
        pos += if it < 128 { 1 } else if it < 2048 { 2 } else if it < 65536 { 3 } else { 4 };
    }
    return valid;
}
