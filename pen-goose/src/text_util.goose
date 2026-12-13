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
        if it == key { first = begin; last = r.pos; }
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
