// Local and built-in WGSL modules. The exported player carries the exact
// engine shader sources of this checkout. Local includes stay in assets.
import std;
import os;
import assets;
import protocol;
import text_util;

fn builtin_shader(name: const u8[:]) -> const u8[:] {
    if name == "pen/shadows.wgsl" { return embed_file("../../crates/pen-render/src/shaders/shadows.wgsl"); }
    if name == "pen/lights.wgsl" { return embed_file("../../crates/pen-render/src/shaders/lights.wgsl"); }
    if name == "pen/area_lights.wgsl" { return embed_file("../../crates/pen-render/src/shaders/area_lights.wgsl"); }
    if name == "pen/environment.wgsl" { return embed_file("../../crates/pen-render/src/shaders/environment.wgsl"); }
    if name == "pen/surface_lobes.wgsl" { return embed_file("../../crates/pen-render/src/shaders/surface_lobes.wgsl"); }
    if name == "pen/surface.wgsl" { return embed_file("../../crates/pen-render/src/shaders/surface.wgsl"); }
    if name == "pen/surface_transmission.wgsl" { return embed_file("../../crates/pen-render/src/shaders/surface_transmission.wgsl"); }
    if name == "pen/translucency.wgsl" { return embed_file("../../crates/pen-render/src/shaders/translucency.wgsl"); }
    if name == "pen/transfer.wgsl" { return embed_file("../../crates/pen-render/src/shaders/transfer.wgsl"); }
    if name == "pen/toned.wgsl" { return embed_file("../../crates/pen-render/src/shaders/toned.wgsl"); }
    if name == "pen/standard_pbr.wgsl" { return embed_file("../../crates/pen-render/src/shaders/standard_pbr.wgsl"); }
    if name == "pen/lighting.wgsl" {
        return "#include \"pen/shadows.wgsl\"\n#include \"pen/lights.wgsl\"\n#include \"pen/environment.wgsl\"\n#include \"pen/surface_lobes.wgsl\"\n#include \"pen/surface.wgsl\"\n";
    }
    return "";
}

struct ShaderFile {
    key: StrSpan,
    open: bool,
    pos: i64,
    end: i64,
    comment: i64 = 0,
}
root struct ShaderFiles {
    keys: u8[>..] = [],
    files: ShaderFile[>..] = [],
    stack: i64[>..] = [],
    text: u8[>..] = [],
}

fn shader_relative(base: const u8[:], target: const u8[:], key: u8[>..]&) -> bool {
    if target.len == 0 || target[0] == '/' { return false; }
    if starts_with(target,"pen/") {
        key.append(target);
        return true;
    }
    let dir = path_dir(base);
    if dir != "." { key.append(dir); }
    for part in split(target,'/') {
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            if key.len == 0 { return false; }
            var i = key.len;
            while i > 0 && key[i-1] != '/' { i -= 1; }
            if i > 0 { i -= 1; }
            key.resize(i,0);
        } else {
            if key.len != 0 { key.push('/'); }
            key.append(part);
        }
    }
    return safe_relative(key);
}

fn shader_include(line: const u8[:], comment: i64&) -> const u8[:], bool {
    var start: i64 = 0;
    var i: i64 = 0;
    while i < line.len {
        if i+1 < line.len && line[i..i+2] == "/*" {
            comment += 1;
            i += 2;
        } else if comment > 0 && i+1 < line.len && line[i..i+2] == "*/" {
            comment -= 1;
            i += 2;
            if comment == 0 { start = i; }
        } else if comment == 0 && i+1 < line.len && line[i..i+2] == "//" { break; }
        else { i += 1; }
    }
    if comment > 0 { return "",false; }
    let active = trim_start(line[start..]);
    var pos: i64 = 0;
    if starts_with(active,"#include") { pos = 8; }
    else if starts_with(active,"//#include") { pos = 10; }
    else { return "",false; }
    let path = trim_start(active[pos..]);
    if path.len < 2 || path[0] != '"' { return "",false; }
    let name,rest,found = split_once(path[1..],'"');
    let after = trim(rest);
    if !found || (after.len > 0 && !starts_with(after,"//")) { return "",false; }
    return name,true;
}

fn open_shader(dir: const u8[:], key: const u8[:], seen: ShaderFiles&) -> bool {
    if !safe_relative(key) { write_stderr("invalid WGSL include path\n"); return false; }
    for file in seen.files {
        let span = file.key;
        if seen.keys[span.start..span.start+span.len] == key {
            if file.open { write_stderr(str("WGSL include cycle at ",key,"\n")); return false; }
            return true;
        }
    }
    var raw: u8[>..] = [];
    if starts_with(key,"pen/") {
        let code = builtin_shader(key);
        if code.len == 0 { write_stderr(str("unknown engine shader ",key,"\n")); return false; }
        raw.append(code);
    } else {
        var path: u8[>..] = [];
        path_join(dir,key,path);
        if !read_file(path,raw) { write_stderr(str("cannot read WGSL file ",key,"\n")); return false; }
    }
    let span = StrSpan { start: seen.keys.len, len: key.len };
    seen.keys.append(key);
    seen.stack.push(seen.files.len);
    seen.files.push(ShaderFile { key: span, open: true, pos: seen.text.len, end: seen.text.len+raw.len });
    seen.text.append(raw);
    return true;
}

fn load_wgsl(dir: const u8[:], key: const u8[:], out: u8[>..]&) -> bool {
    var seen = ShaderFiles {};
    if !open_shader(dir,key,seen) { return false; }
    while seen.stack.len > 0 {
        let cur = seen.stack[seen.stack.len-1];
        let f = seen.files[cur];
        if f.pos >= f.end {
            seen.files[cur].open = false;
            seen.stack.resize(seen.stack.len-1,0);
            continue;
        }
        var end = f.pos;
        while end < f.end && seen.text[end] != '\n' { end += 1; }
        seen.files[cur].pos = end+1;
        let line = seen.text[f.pos..end];
        var comment = f.comment;
        let include_path,active = shader_include(line,comment);
        seen.files[cur].comment = comment;
        if active {
            var child: u8[>..] = [];
            let base = seen.keys[f.key.start..f.key.start+f.key.len];
            if !shader_relative(base,include_path,child) {
                write_stderr(str("invalid WGSL include ",include_path," in ",base,"\n"));
                return false;
            }
            if !open_shader(dir,child,seen) { return false; }
        } else {
            out.append(line);
            out.push('\n');
        }
    }
    return true;
}
