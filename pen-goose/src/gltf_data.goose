// glTF 2.0 buffers and typed accessors. Keep offsets relative to their
// own buffer views until validating the entire strided span.
import std;
import os;
import json;
import base64;
import binary;
import math_ext;
import protocol;
import text_util;
import assets;

fn gl_int(n: json::Node?, key: const u8[:], otherwise: i64 = -1) -> i64 {
    let v,ok = json::as_i64(json::member(n,key));
    return if ok { v } else { otherwise };
}

fn gl_float(n: json::Node?, key: const u8[:], otherwise: f64 = 0.0) -> f64 {
    let v,ok = json::as_f64(json::member(n,key));
    return if ok && is_finite_f64(v) { v } else { otherwise };
}

fn gl_text(n: json::Node?, key: const u8[:]) -> const u8[:] {
    let v,_ = json::as_string(json::member(n,key));
    return v;
}

fn gl_at(n: json::Node?, key: const u8[:], index: i64) -> json::Node? {
    let items = json::member(n,key);
    if !items || !json_is_arr(items) || index < 0 { return null; }
    var child .= items.first;
    var i: i64 = 0;
    while child {
        if i == index { return child; }
        child .= child.next;
        i += 1;
    }
    return null;
}

fn gl_count(n: json::Node?, key: const u8[:]) -> i64 {
    let items = json::member(n,key);
    if !items || !json_is_arr(items) { return 0; }
    var child .= items.first;
    var count: i64 = 0;
    while child { count += 1; child .= child.next; }
    return count;
}

fn gl_array(n: json::Node?, key: const u8[:], dst: f32[:]) -> bool {
    let values = json::member(n,key);
    if !values { return true; }
    if !json_is_arr(values) { return false; }
    var entry .= values.first;
    for &v in dst {
        if !entry { return false; }
        let x,ok = json::as_f64(entry);
        v = x as! f32;
        if !ok || !is_finite_f32(v) { return false; }
        entry .= entry.next;
    }
    return !entry;
}

fn gl_numbers(out: u8[>..]&, data: const f32[:]) {
    out.push('[');
    for x,i in data {
        if i > 0 { out.push(','); }
        format(out,x);
    }
    out.push(']');
}

fn gl_label(out: u8[>..]&, name: const u8[:]) {
    if name.len == 0 { out.append("model"); return; }
    for c in name {
        if (c&192) == 128 { continue; }
        if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') { out.push(c); }
        else { out.push('_'); }
    }
}

fn gl_uri(uri: const u8[:], dir: const u8[:], bytes: u8[>..]&) -> bool {
    if starts_with(uri,"data:") {
        for c,i in uri {
            if c == ',' { return ends_with(uri[..i],";base64") && base64::decode(bytes,uri[i+1..]); }
        }
        return false;
    }
    var rel: u8[>..] = [];
    var i: i64 = 0;
    while i < uri.len {
        let c = uri[i];
        i += 1;
        if c != '%' { rel.push(c); continue; }
        if i+2 > uri.len { return false; }
        let a = parse_digit(uri[i],16);
        let b = parse_digit(uri[i+1],16);
        if a < 0 || b < 0 { return false; }
        rel.push((a*16+b) as u8);
        i += 2;
    }
    var path: u8[>..] = [];
    path_join(dir,rel,path);
    return safe_relative(rel) && read_file(path,bytes);
}

root struct GlBuffers {
    data: u8[>..] = [],
    ranges: StrSpan[>..] = [],
}

fn gl_document(raw: const u8[:]) -> StrSpan, StrSpan {
    let empty = StrSpan {0,0};
    if !starts_with(raw,"glTF") { return StrSpan {0,raw.len},empty; }
    if raw.len < 20 || binary::u32le(raw,4) != 2 || binary::u32le(raw,8) != raw.len { return empty,empty; }
    var at: i64 = 12;
    var text = empty;
    var blob = empty;
    while at < raw.len {
        if at+8 > raw.len { return empty,empty; }
        let n = binary::u32le(raw,at) as i64;
        let kind = binary::u32le(raw,at+4);
        at += 8;
        if at+n > raw.len || n%4 != 0 { return empty,empty; }
        if kind == 0x4e4f534a {
            if at != 20 { return empty,empty; }
            text = StrSpan {at,n};
        } else if kind == 0x004e4942 { blob = StrSpan {at,n}; }
        at += n;
    }
    return text,blob;
}

fn gl_buffers(root: json::Node&, dir: const u8[:], blob: const u8[:], buffers: GlBuffers&) -> bool {
    let items = json::member(root,"buffers");
    if !items || !json_is_arr(items) { return false; }
    var item .= items.first;
    while item {
        let start = buffers.data.len;
        let uri = gl_text(item,"uri");
        let length = gl_int(item,"byteLength");
        if uri.len == 0 {
            if buffers.ranges.len != 0 { return false; }
            buffers.data.append(blob);
        } else if !gl_uri(uri,dir,buffers.data) { return false; }
        if length <= 0 || length > buffers.data.len-start { return false; }
        buffers.ranges.push(StrSpan {start,length});
        item .= item.next;
    }
    return true;
}

fn gl_view(root: json::Node&, b: const GlBuffers&, index: i64) -> StrSpan, i64 {
    let bad = StrSpan {0,0};
    let node = gl_at(root,"bufferViews",index);
    if !node { return bad,0; }
    let id = gl_int(node,"buffer");
    let offset = gl_int(node,"byteOffset",0);
    let len = gl_int(node,"byteLength");
    let stride = gl_int(node,"byteStride",0);
    if id < 0 || id >= b.ranges.len || offset < 0 || len <= 0 || len > b.ranges[id].len ||
       offset > b.ranges[id].len-len || stride < 0 || stride > 252 { return bad,0; }
    return StrSpan { b.ranges[id].start+offset,len },stride;
}

struct GlAccessor {
    start: i64 = 0, step: i64 = 0, width: i64 = 0, count: i64 = 0,
    channels: i64 = 0, kind: i64 = 0, normalized: bool = false,
    sparse_count: i64 = 0, indices: i64 = 0, index_width: i64 = 0, values: i64 = 0,
}

fn gl_accessor(root: json::Node&, buffers: const GlBuffers&, index: i64) -> GlAccessor {
    let bad = GlAccessor {};
    let acc = gl_at(root,"accessors",index);
    if !acc { return bad; }
    let view,stride = gl_view(root,buffers,gl_int(acc,"bufferView"));
    let kind = gl_int(acc,"componentType");
    let size = gl_text(acc,"type");
    let channels = if size == "SCALAR" { 1 } else if size == "VEC2" { 2 } else if size == "VEC3" { 3 }
                   else if size == "VEC4" { 4 } else if size == "MAT4" { 16 } else { 0 };
    if channels == 0 || kind < 5120 || kind > 5126 || kind == 5124 { return bad; }
    let width = if kind < 5122 { 1 } else if kind < 5124 { 2 } else { 4 };
    let bytes = width*channels;
    let step = if stride > 0 { stride } else { bytes };
    let offset = gl_int(acc,"byteOffset",0);
    let count = gl_int(acc,"count");
    let norm,_ = json::as_bool(json::member(acc,"normalized"));
    if step < bytes || offset < 0 || count <= 0 { return bad; }
    var a = GlAccessor {start: -1,step: step,width: width,count: count,channels: channels,kind: kind,normalized: norm};
    let sparse = json::member(acc,"sparse");
    if json::member(acc,"bufferView") {
        if offset > view.len-bytes || count-1 > (view.len-offset-bytes)/step { return bad; }
        a.start = view.start+offset;
    } else if !sparse || offset != 0 || count > 67108864/channels { return bad; }
    if !sparse { return a; }

    // Validate the full patch before reading any lanes. Both sparse views
    // are tightly packed, independently of the optional base stride.
    let indices = json::member(sparse,"indices");
    let values = json::member(sparse,"values");
    let id_view,id_stride = gl_view(root,buffers,gl_int(indices,"bufferView"));
    let data_view,data_stride = gl_view(root,buffers,gl_int(values,"bufferView"));
    let id_base = gl_int(indices,"byteOffset",0);
    let data_base = gl_int(values,"byteOffset",0);
    let n = gl_int(sparse,"count");
    let code = gl_int(indices,"componentType");
    if code != 5121 && code != 5123 && code != 5125 { return bad; }
    let size_id = if code == 5121 { 1 } else if code == 5123 { 2 } else { 4 };
    if id_stride != 0 || data_stride != 0 || n <= 0 || n > count ||
       id_base < 0 || id_base > id_view.len || n > (id_view.len-id_base)/size_id ||
       data_base < 0 || data_base > data_view.len || n > (data_view.len-data_base)/bytes { return bad; }
    a.sparse_count = n;
    a.indices = id_view.start+id_base;
    a.index_width = size_id;
    a.values = data_view.start+data_base;
    var last: i64 = -1;
    for i in n {
        let id = gl_sparse_id(buffers,a,i);
        if id <= last || id >= count { return bad; }
        last = id;
    }
    return a;
}

fn gl_sparse_id(b: const GlBuffers&, a: const GlAccessor&, slot: i64) -> i64 {
    let at = a.indices+slot*a.index_width;
    if a.index_width == 1 { return b.data[at] as i64; }
    if a.index_width == 2 { return binary::u16le(b.data,at) as i64; }
    return binary::u32le(b.data,at) as i64;
}

fn gl_lane(b: const GlBuffers&, a: const GlAccessor&, i: i64, c: i64) -> f64 {
    var at = a.start+a.step*i+c*a.width;
    if a.sparse_count > 0 {
        var lo: i64 = 0;
        var hi = a.sparse_count;
        while lo < hi {
            let mid = (lo+hi)/2;
            if gl_sparse_id(b,a,mid) < i { lo = mid+1; }
            else { hi = mid; }
        }
        if lo < a.sparse_count && gl_sparse_id(b,a,lo) == i { at = a.values+(lo*a.channels+c)*a.width; }
        else if a.start < 0 { return 0.0; }
    }
    if a.kind == 5126 { return binary::f32_of_bits(binary::u32le(b.data,at)) as f64; }
    if a.kind == 5125 { return binary::u32le(b.data,at) as f64; }
    let v = if a.width == 1 { b.data[at] as i64 } else { binary::u16le(b.data,at) as i64 };
    let signed = a.kind%2 == 0;
    let limit = 1<<(8*a.width);
    let n = if signed && v >= limit/2 { v-limit } else { v };
    if !a.normalized { return n as f64; }
    let top = if signed { limit/2-1 } else { limit-1 };
    return max_f64(-1.0,(n as f64)/(top as f64));
}
