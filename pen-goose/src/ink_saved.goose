// Optional Ink saved.json declarations. The session protocol and the
// GDEVSAVE container do not assume any particular state format.
import std;
import json;
import json_parse;
import os;
import protocol;
import packets;
import math_ext;
import text_util;

const INK_RESOURCE: i64 = 0;
const INK_SNAP_RESOURCE: i64 = 1;
const INK_COMPONENT: i64 = 2;
const INK_SNAP_COMPONENT: i64 = 3;

struct PersistField {
    name: StrSpan,
    was: StrSpan = StrSpan {0,-1},
    lanes: i64,
    fallback: i64,
}

struct PersistLayout {
    version: i64,
    width: i64 = 0,
    start: i64,
    count: i64 = 0,
}

struct PersistType {
    key: i64,
    kind: i64,
    start: i64,
    count: i64 = 0,
}

root struct StateAdapter {
    reason: u8[>..] = [],
    ink: bool = false,
    valid: bool = true,
    names: u8[>..] = [],
    types: PersistType[>..] = [],
    layouts: PersistLayout[>..] = [],
    fields: PersistField[>..] = [],
    defaults: f32[>..] = [],
}

fn persist_field_width(node: json::Node&) -> i64 {
    let count = json::member(node,"lanes");
    if count {
        let n,ok = json::as_i64(count);
        return if ok && n > 0 && n <= 4096 { n } else { -1 };
    }
    let kind,_ = json::as_string(json::member(node,"type"));
    if kind == "f32" || kind == "u32" || kind == "bool" || kind == "id" { return 1; }
    if kind == "vec2" { return 2; }
    if kind == "vec3" { return 3; }
    if kind == "vec4" || kind == "quat" || kind == "color" { return 4; }
    if kind == "mat4" { return 16; }
    return -1;
}

fn read_persist_field(a: StateAdapter&, field: json::Node&, err: u8[>..]&) -> bool {
    let name,named = json::as_string(json::member(field,"name"));
    if !named { err.append("a field needs a name"); return false; }
    let width = persist_field_width(field);
    if width < 0 { format(err,"field ",name," needs a known type or 1 to 4096 lanes"); return false; }
    let base = a.defaults.len;
    var info = PersistField {name: StrSpan {a.names.len,name.len},lanes: width,fallback: base};
    a.names.append(name);
    let was,renamed = json::as_string(json::member(field,"was"));
    if renamed { info.was = StrSpan {a.names.len,was.len}; a.names.append(was); }
    let d = json::member(field,"default");
    if !d {
        a.defaults.resize(base+width,0.0);
    } else if json_is_arr(d) {
        var item .= d.first;
        while item {
            let v,ok = json::as_f64(item);
            if !ok { format(err,"field ",name," needs numeric defaults"); return false; }
            a.defaults.push(v as! f32);
            item .= item.next;
        }
        if a.defaults.len-base != width {
            format(err,"field ",name,"'s default needs ",width," lanes"); return false;
        }
    } else {
        let value,number = json::as_f64(d);
        if !number { format(err,"field ",name," needs numeric defaults"); return false; }
        a.defaults.resize(base+width,value as! f32);
    }
    a.fields.push(info);
    return true;
}

fn saved_key(a: const StateAdapter&, key: i64) -> i64 {
    for t,i in a.types { if t.key == key { return i; } }
    return -1;
}

fn saved_version(a: const StateAdapter&, t: PersistType, version: i64) -> i64 {
    for i in t.count { if a.layouts[t.start+i].version == version { return t.start+i; } }
    return -1;
}

// A nonnegative offset copies from the old value.
// A negative offset encodes a span of the declaration's defaults.
struct FieldCopy {
    from: i64,
    count: i64,
}

fn field_copies(a: const StateAdapter&, old: PersistLayout, next: PersistLayout,
                copies: FieldCopy[>..]&, err: u8[>..]&) -> bool {
    copies.clear();
    for field in a.fields[next.start..next.start+next.count] {
        let name = a.names[field.name.start..field.name.start+field.name.len];
        var offset: i64 = 0;
        var found: i64 = -1;
        for previous in a.fields[old.start..old.start+old.count] {
            let key = a.names[previous.name.start..previous.name.start+previous.name.len];
            if key == name || (field.was.len >= 0 && key == a.names[field.was.start..field.was.start+field.was.len]) {
                if found >= 0 { format(err,"field ",name," matches multiple fields in version ",old.version); return false; }
                if previous.lanes != field.lanes {
                    format(err,"field ",name," takes ",field.lanes," lanes in version ",next.version," and ",previous.lanes," in ",old.version);
                    return false;
                }
                found = offset;
            }
            offset += previous.lanes;
        }
        copies.push(FieldCopy {if found >= 0 { found } else { -1-field.fallback },field.lanes});
    }
    return true;
}

fn persist_version(key: const u8[:]) -> i64 {
    var n: i64 = 0;
    let start = if key.len > 0 && key[0] == '+' { 1 } else { 0 };
    if key.len == start { return -1; }
    for ch in key[start..] {
        if !ascii::is_digit(ch) { return -1; }
        n = n*10+(ch as i64)-48;
        if n > 0xffffffff { return -1; }
    }
    return n;
}

fn declare_persist_type(a: StateAdapter&, entry: json::Node&, err: u8[>..]&) -> bool {
    let key,numeric = json::as_i64(json::member(entry,"key"));
    if !numeric || key <= 0 || key >= 16777216 { err.append("expected a key from 1 below 2^24"); return false; }
    if saved_key(a,key) >= 0 { format(err,"two saved types have key ",key); return false; }
    let kind,_ = json::as_string(json::member(entry,"kind"));
    var id: i64 = -1;
    if kind == "resource" { id = INK_RESOURCE; }
    if kind == "snapshotted resource" { id = INK_SNAP_RESOURCE; }
    if kind == "component" { id = INK_COMPONENT; }
    if kind == "snapshotted component" { id = INK_SNAP_COMPONENT; }
    if id < 0 { err.append("unknown saved type kind"); return false; }
    let versions = json::member(entry,"versions");
    if !versions || !json_is_obj(versions) { err.append("expected versions"); return false; }
    var t = PersistType {key,id,a.layouts.len};
    var item .= versions.first;
    var copies: FieldCopy[>..] = [];
    while item {
        let v = persist_version(item.key);
        if v < 0 || !json_is_arr(item) { format(err,"invalid version ",item.key); return false; }
        var layout = PersistLayout {version: v,start: a.fields.len};
        var field .= item.first;
        while field {
            if !read_persist_field(a,field,err) { return false; }
            layout.width += a.fields[a.fields.len-1].lanes;
            layout.count += 1;
            field .= field.next;
        }
        // Check every forward conversion, even when the file lists
        // versions out of order or skips an intermediate version.
        for prev in a.layouts[t.start..] {
            if prev.version == v { format(err,"duplicate version ",v); return false; }
            if prev.version < v {
                if !field_copies(a,prev,layout,copies,err) { return false; }
            } else if !field_copies(a,layout,prev,copies,err) { return false; }
        }
        a.layouts.push(layout);
        t.count += 1;
        item .= item.next;
    }
    a.types.push(t);
    return true;
}

fn adapter_config(a: StateAdapter&, raw: u8[:], err: u8[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,reason = parse_json(raw,doc,decoded);
    if !root { err.append(reason); return false; }
    let name,explicit = json::as_string(json::member(root,"format"));
    if !explicit { err.append("saved.json needs an explicit format"); return false; }
    let types = json::member(root,"types");
    if name == "opaque" {
        if types { err.append("opaque state cannot declare Ink saved types"); return false; }
        return true;
    }
    if name != "ink-persist-v1" { format(err,"unsupported state format ",name); return false; }
    a.ink = true;
    if !types { return true; }
    if !json_is_obj(types) { err.append("expected a saved types object"); return false; }
    var item .= types.first;
    while item {
        var cause: u8[>..] = [];
        if !declare_persist_type(a,item,cause) {
            format(err,"saved type ",item.key,": ",cause);
            return false;
        }
        item .= item.next;
    }
    return true;
}

fn read_adapter(a: StateAdapter&, assets: const u8[:], checking: bool) -> bool {
    a.names.clear(); a.fields.clear(); a.types.clear(); a.defaults.clear(); a.layouts.clear();
    a.ink = false;
    a.valid = true;
    a.reason.clear();
    let path = str(assets,"/saved.json");
    if !file_exists(path) && !is_dir(path) { return true; }
    var raw: u8[>..] = [];
    var err: u8[>..] = [];
    if !read_file(path,raw) {
        err.append("could not read state adapter");
        a.valid = false;
    } else { a.valid = adapter_config(a,raw,err); }
    if !a.valid {
        a.reason.append(err);
        write_stderr(str(path,": ",err,"\n"));
    }
    else if checking { write_stderr(str(path,": state adapter checked\n")); }
    return a.valid;
}
