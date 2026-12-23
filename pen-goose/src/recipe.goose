// The bounded pen_sound graph. Indices always refer to earlier nodes.
// Filter state, the PRNG and the crossfade are private to one decoded clip.
import std;
import json;
import json_parse;
import math_ext;
import text_util;

struct SoundNode {
    op: i64 = 0, a: i64 = 0, b: i64 = 0, value: f64 = 0.0,
}

fn node_input(node: json::Node&, key: const u8[:], limit: i64) -> i64 {
    let v, ok = json::as_i64(json::member(node,key));
    if !ok || v < 0 || v >= limit { return -1; }
    return v;
}

fn read_node(node: json::Node&, limit: i64, out: SoundNode&) -> bool {
    let op, valid = json::as_string(json::member(node,"op"));
    if !valid { return false; }
    var n: i64 = 0;
    var field = node.first;
    while field { n += 1; field .= field.next; }
    if op == "constant" {
        let v, ok = json::as_f64(json::member(node,"value"));
        out.value = v;
        return n == 2 && ok && is_finite_f64(v);
    }
    if op == "time" || op == "noise" {
        out.op = if op == "time" { 1 } else { 2 };
        return n == 1;
    }
    if op == "add" || op == "subtract" || op == "multiply" {
        out.a = node_input(node,"a",limit);
        out.b = node_input(node,"b",limit);
        out.op = if op == "add" { 3 } else if op == "subtract" { 4 } else { 5 };
        return n == 3 && out.a >= 0 && out.b >= 0;
    }
    out.a = node_input(node,"input",limit);
    if out.a < 0 { return false; }
    if op == "sin" || op == "exp" {
        out.op = if op == "sin" { 6 } else { 7 };
        return n == 2;
    }
    if op == "lowpass" {
        out.op = 8;
        out.b = node_input(node,"coefficient",limit);
        return n == 3 && out.b >= 0;
    }
    return false;
}

fn render_recipe(raw: u8[:], samples: f32[>..]&) -> i64 {
    if raw.len > 65536 { return -1; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, err = parse_json(raw,doc,decoded);
    if !root || err.len != 0 || !json_is_obj(root) { return -1; }
    var fields: i64 = 0;
    var field = root.first;
    while field { fields += 1; field .= field.next; }
    let version, valid_v = json::as_i64(json::member(root,"pen_sound"));
    let rate, valid_r = json::as_i64(json::member(root,"rate"));
    let frames, valid_f = json::as_i64(json::member(root,"frames"));
    let cross, valid_c = json::as_i64(json::member(root,"crossfade"));
    let initial, valid_s = json::as_i64(json::member(root,"seed"));
    let peak, valid_p = json::as_f64(json::member(root,"peak"));
    let graph = json::member(root,"nodes");
    if fields != 7 || !valid_v || version != 1 || !valid_r || rate < 8000 || rate > 48000 ||
       !valid_f || frames <= 0 || frames > rate*60 || !valid_c || cross < 0 || cross > frames/2 ||
       !valid_s || initial < 1 || initial > 4294967295 || !valid_p || peak <= 0.0 || peak > 1.0 ||
       !graph || !json_is_arr(graph) { return -1; }
    var nodes: SoundNode[>..] = [];
    var cur = graph.first;
    while cur {
        var node = SoundNode {};
        if nodes.len == 128 || !read_node(cur,nodes.len,node) { return -1; }
        nodes.push(node);
        cur .= cur.next;
    }
    if nodes.len == 0 || (frames+cross)*nodes.len > 64000000 { return -1; }
    var seed = initial as u32;
    var values: f64[128] = [0.0; 128];
    var state: f64[128] = [0.0; 128];
    var wave: f64[>..] = [];
    for i in frames+cross {
        for node,j in nodes {
            let a = values[node.a];
            let b = values[node.b];
            var v = node.value;
            if node.op == 1 { v = (i as f64)/frames; }
            else if node.op == 2 {
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                v = (seed as f64)/4294967295.0*2.0-1.0;
            } else if node.op == 3 { v = a+b; }
            else if node.op == 4 { v = a-b; }
            else if node.op == 5 { v = a*b; }
            else if node.op == 6 { v = sin_pure(a); }
            else if node.op == 7 {
                if a > 709.782712893384 { return -1; }
                v = exp_pure(a);
            } else if node.op == 8 {
                if b < 0.0 || b > 1.0 { return -1; }
                state[j] += b*(a-state[j]);
                v = state[j];
            }
            if !is_finite_f64(v) { return -1; }
            values[j] = v;
        }
        wave.push(values[nodes.len-1]);
    }
    for i in cross {
        let phase = HALF_PI*i/cross;
        wave[i] = wave[i]*sin_pure(phase)+wave[frames+i]*cos_pure(phase);
    }
    var largest = 0.000000001;
    for i in frames { largest = max_f64(largest,abs_f64(wave[i])); }
    for i in frames { samples.push((wave[i]*(peak/largest)) as! f32); }
    return rate;
}
