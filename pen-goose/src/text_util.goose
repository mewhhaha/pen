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
