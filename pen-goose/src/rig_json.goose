// Encode the variable-length rig section from a mesh's three JSON arrays.
// The same validation in rig.goose applies to authored and packed files.
import std;
import json;
import json_parse;
import binary;
import text_util;
import math_ext;

fn rig_count(node: json::Node?) -> i64 {
    if !node || !json_is_arr(node) { return -1; }
    var n: i64 = 0;
    var cur .= node.first;
    while cur { n += 1; cur .= cur.next; }
    return n;
}

fn write_rig_name(node: json::Node?, data: u8[>..]&) -> bool {
    let name,ok = json::as_string(json::member(node,"name"));
    if !ok || name.len > 65535 { return false; }
    binary::write_u16le(data,name.len as! u16);
    data.append(name);
    return true;
}

fn write_rig_node(node: json::Node?, data: u8[>..]&) -> bool {
    let index,ok = json::as_i64(json::member(node,"node"));
    if !ok || index < 0 || index >= 1024 { return false; }
    binary::write_u32le(data,index as! u32);
    return true;
}

fn write_rig_values(node: json::Node?, width: i64, data: u8[>..]&) -> bool {
    if !node || !json_is_arr(node) { return false; }
    let start = data.len;
    var cur .= node.first;
    while cur {
        let v,ok = json::as_f64(cur);
        if !ok || !is_finite_f32(v as! f32) { return false; }
        binary::write_f32le(data,v as! f32);
        cur .= cur.next;
    }
    return data.len-start == width*4;
}

fn write_rig_channel(node: json::Node?, data: u8[>..]&) -> bool {
    if !write_rig_node(node,data) { return false; }
    let key,_ = json::as_string(json::member(node,"path"));
    let mode,_ = json::as_string(json::member(node,"interpolation"));
    var path: u8 = 0;
    if key == "rotation" { path = 1; }
    else if key == "scale" { path = 2; }
    else if key == "weights" { path = 3; }
    else if key != "translation" { return false; }
    var interp: u8 = 0;
    if mode == "step" { interp = 1; }
    else if mode == "cubic" { interp = 2; }
    else if mode != "linear" { return false; }
    let times = json::member(node,"times");
    let values = json::member(node,"values");
    let keys = rig_count(times);
    if keys <= 0 { return false; }
    let groups = if interp == 2 { keys*3 } else { keys };
    var width: i64 = if path == 1 { 4 } else { 3 };
    if path == 3 { width = rig_count(values)/groups; }
    if width <= 0 || width > 65535 { return false; }
    data.push(path);
    data.push(interp);
    binary::write_u16le(data,width as! u16);
    binary::write_u32le(data,keys as! u32);
    return write_rig_values(times,keys,data) && write_rig_values(values,groups*width,data);
}

fn write_rig_array(raw: const u8[:], kind: i64, data: u8[>..]&) -> bool {
    if kind == 2 && raw.len == 0 { binary::write_u32le(data,0); return true; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let list,_ = parse_json(raw,doc,decoded);
    let count = rig_count(list);
    if !list || count < 0 || (kind < 2 && (count == 0 || count > 1024)) { return false; }
    binary::write_u32le(data,count as! u32);
    var n .= list.first;
    while n {
        if kind == 0 {
            if !write_rig_name(n,data) { return false; }
            var parent: u32 = 0xffffffff;
            let p = json::member(n,"parent");
            if p {
                match p.val {
                    Null => {},
                    _ => {
                        let j,ok = json::as_i64(p);
                        if !ok || j < 0 || j >= count { return false; }
                        parent = j as! u32;
                    },
                }
            }
            binary::write_u32le(data,parent);
            if !write_rig_values(json::member(n,"translation"),3,data) ||
               !write_rig_values(json::member(n,"rotation"),4,data) ||
               !write_rig_values(json::member(n,"scale"),3,data) { return false; }
        } else if kind == 1 {
            if !write_rig_node(n,data) || !write_rig_values(json::member(n,"inverseBind"),16,data) { return false; }
        } else {
            if !write_rig_name(n,data) { return false; }
            let duration,ok = json::as_f64(json::member(n,"duration"));
            let channels = json::member(n,"channels");
            let size = rig_count(channels);
            if !ok || !channels || size < 0 { return false; }
            binary::write_f32le(data,duration as! f32);
            binary::write_u32le(data,size as! u32);
            var channel .= channels.first;
            while channel {
                if !write_rig_channel(channel,data) { return false; }
                channel .= channel.next;
            }
        }
        n .= n.next;
    }
    return true;
}
