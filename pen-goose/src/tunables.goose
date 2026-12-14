// Tunable ids travel in a single exactly representable f32 lane.
// Retain the source positions of default values for formatting-safe edits.
import std;
import json;
import math_ext;

fn tunable_id(name: const u8[:]) -> u32 {
    var hash: u32 = 0x811c9dc5;
    for b in name { hash = ((hash ^ (b as u32)) as u64 * 16777619) as! u32; }
    return (hash ^ (hash >> 24)) & 0x00ffffff;
}

struct Tunable {
    id: u32 = 0,
    start: i64 = 0,
    end: i64 = 0,
    key: i64 = 0,
    len: i64 = 0,
    low: f32 = 0.0,
    high: f32 = 0.0,
    value: f32 = 0.0,
    requested: bool = false,
    next: f32 = 0.0,
}

root struct Tunables {
    names: u8[>..] = [],
    items: Tunable[>..] = [],
}

fn tunable_name(t: const Tunables&, item: const Tunable&) -> const u8[:] {
    return t.names[item.key..item.key+item.len];
}

fn valid_tunable(name: const u8[:]) -> bool {
    var first = true;
    for b in name {
        let lower = b >= 'a' && b <= 'z';
        if first && !lower { return false; }
        if !lower && b != '.' && b != '_' && (b < '0' || b > '9') { return false; }
        first = b == '.';
    }
    return !first;
}

fn same_identifier(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for ch,i in a {
        if ch != b[i] && !((ch == '.' || ch == '_') && (b[i] == '.' || b[i] == '_')) { return false; }
    }
    return true;
}

fn read_tunable(r: json::Reader&, t: Tunables&) {
    var item = Tunable { key: t.names.len };
    var fields: u32 = 0;
    var scratch: u8[>..] = [];
    json::each_member(r) {
        var flag: u32 = 0;
        if it == "name" {
            flag = 1;
            let name = json::read_string(r,scratch);
            t.names.append(name);
            item.len = name.len;
            item.id = tunable_id(name);
        } else if it == "doc" {
            flag = 16;
            let _ = json::read_string(r,scratch);
        } else {
            let _ = json::peek(r);
            let start = r.pos;
            let value = json::read_number(r) as! f32;
            if !is_finite_f32(value) { json::fail(r,"non-finite tunable"); }
            if it == "min" { flag = 2; item.low = value; }
            else if it == "max" { flag = 4; item.high = value; }
            else if it == "default" {
                flag = 8; item.start = start; item.end = r.pos; item.value = value;
            } else if it == "step" && value > 0.0 { flag = 32; }
        }
        if flag == 0 || (flag&fields) != 0 { json::fail(r,"invalid tunable field"); }
        fields |= flag;
    }
    let name = tunable_name(t,item);
    if (fields&15) != 15 || !valid_tunable(name) || item.low >= item.high ||
       item.value < item.low || item.value > item.high {
        json::fail(r,"invalid tunable name, range or default");
        return;
    }
    for old in t.items {
        if old.id == item.id || same_identifier(name,tunable_name(t,old)) {
            json::fail(r,"ambiguous tunable name"); return;
        }
    }
    t.items.push(item);
}

fn read_tunables(raw: const u8[:], t: Tunables&) -> bool {
    var r = json::reader(raw);
    var found = false;
    json::each_member(r) {
        if it == "tunables" {
            if found { json::fail(r,"duplicate tunables"); }
            found = true;
            json::each_element(r) { read_tunable(r,t); }
        } else { json::skip(r); }
    }
    return found && json::finish(r);
}

fn tune_request(r: json::Reader&, t: Tunables&) {
    var id: i64 = -1;
    var value: f32 = 0.0;
    var size: i64 = 0;
    json::each_element(r) {
        if size == 0 { id = json::read_int(r); }
        else { value = json::read_number(r) as! f32; }
        size += 1;
    }
    if size != 2 || !is_finite_f32(value) { json::fail(r,"expected [id, value]"); return; }
    for &item in t.items {
        if item.id as i64 != id { continue; }
        if item.requested || value < item.low || value > item.high {
            json::fail(r,"duplicate or out of range tunable"); return;
        }
        item.requested = true;
        item.next = value;
        return;
    }
    json::fail(r,"unknown tunable");
}

// Keep the shortest fractional precision which round-trips the guest lane.
fn lane_decimal(value: f32) -> u8[>..] {
    var text: u8[>..] = [];
    for d in 47 {
        text.clear();
        format_flt(text,value as f64,d);
        var r = json::reader(text);
        if (json::read_number(r) as! f32) == value { break; }
    }
    return text;
}

fn bake_tunables(raw: const u8[:], body: const u8[:], out: u8[>..]&, changes: u8[>..]&) -> bool {
    var t = Tunables {};
    if !read_tunables(raw,t) { changes.append("invalid tunables.json"); return false; }
    var r = json::reader(body);
    json::each_element(r) { tune_request(r,t); }
    if !json::finish(r) { changes.append(r.error); return false; }
    bake_defaults(raw,t,out,changes);
    return true;
}

fn bake_defaults(raw: const u8[:], t: const Tunables&, out: u8[>..]&, changes: u8[>..]&) {
    var copied: i64 = 0;
    for item in t.items {
        if !item.requested || item.value == item.next { continue; }
        let number = lane_decimal(item.next);
        out.append(raw[copied..item.start]);
        out.append(number);
        if copied > 0 { changes.push('\n'); }
        copied = item.end;
        format(changes,tunable_name(t,item),": ",lane_decimal(item.value)," -> ",number);
    }
    if copied == 0 { changes.append("nothing to bake: each value is its default already"); }
    else { out.append(raw[copied..]); }
}
