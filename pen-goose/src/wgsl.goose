// Local and built-in WGSL modules. The exported player carries the exact
// engine shader sources of this checkout. Local includes stay in assets.
import std;
import os;
import assets;
import protocol;
import text_util;

fn builtin_shader(name: const u8[:]) -> const u8[:] {
    if name == "pen/shadows.wgsl" { return embed_file("../../crates/pen-render/src/shaders/shadows.wgsl"); }
    // Ultra's materials take ray traced visibility between the shadow maps
    // and the sums that use them.
    if name == "pen/lights.wgsl" {
        return "#include \"pen/light_maps.wgsl\"\n#include \"pen/traced_shadows.wgsl\"\n#include \"pen/light_sums.wgsl\"\n";
    }
    if name == "pen/light_maps.wgsl" {
        let lights = embed_file("../../crates/pen-render/src/shaders/lights.wgsl");
        return lights[..find(lights,"// __LIGHT_VISIBILITY__")];
    }
    if name == "pen/traced_shadows.wgsl" { return embed_file("traced_shadows.wgsl"); }
    if name == "pen/light_sums.wgsl" {
        let lights = embed_file("../../crates/pen-render/src/shaders/lights.wgsl");
        return lights[find(lights,"// __END_LIGHT_VISIBILITY__")..];
    }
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

// Scan declarations rather than matching substrings in names or comments.
// A stage annotation can be separated from fn by other WGSL attributes.
struct VertexStages {
    scene_binding: bool = false,
    margin: f32 = -1.0,
    vertex: bool = false,
    sprite: bool = false,
    skinned: bool = false,
    instanced: bool = false,
    persistent: bool = false,
}

fn shader_word(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 128;
}

// A zero margin opts into rigid-mesh LODs. A positive margin permits
// conservative culling only. Leave unknown expressions unbounded.
fn shader_margin(code: const u8[:], at: i64) -> f32 {
    let name = "const bounds_margin";
    if code.len-at < name.len || code[at..at+name.len] != name { return -1.0; }
    var i = at;
    while i > 0 && code[i-1] != '\n' {
        i -= 1;
        if code[i] > 32 { return -1.0; }
    }
    let rest = trim_start(code[at+name.len..]);
    var pos: i64 = 0;
    if rest.len > 0 && rest[0] == ':' {
        pos += 1;
        while pos < rest.len && rest[pos] <= 32 { pos += 1; }
        if rest.len-pos < 3 || rest[pos..pos+3] != "f32" { return -1.0; }
        pos += 3;
        while pos < rest.len && rest[pos] <= 32 { pos += 1; }
    }
    if pos == rest.len || rest[pos] != '=' { return -1.0; }
    let start = pos+1;
    while pos < rest.len && rest[pos] != ';' { pos += 1; }
    if pos == rest.len { return -1.0; }
    let value = trim(rest[start..pos]);
    if value.len == 0 { return -1.0; }
    let end = if value[value.len-1] == 'f' { value.len-1 } else { value.len };
    let number,ok = parse_flt(value[..end]);
    if ok && number >= 0.0 && number <= 3.40282346e38 { return number as! f32; }
    return -1.0;
}

fn vertex_stages(code: const u8[:]) -> VertexStages {
    var stages = VertexStages {};
    var i: i64 = 0;
    var depth: i64 = 0;
    var annotated = false;
    var vertex = false;
    var declaration = false;
    while i < code.len {
        if i+1 < code.len && code[i..i+2] == "/*" { depth += 1; i += 2; continue; }
        if depth > 0 {
            if i+1 < code.len && code[i..i+2] == "*/" { depth -= 1; i += 2; }
            else { i += 1; }
            continue;
        }
        if i+1 < code.len && code[i..i+2] == "//" {
            while i < code.len && code[i] != '\n' && code[i] != '\r' { i += 1; }
            continue;
        }
        if code[i] <= 32 { i += 1; continue; }
        if !shader_word(code[i]) {
            if code[i] == ';' || code[i] == '{' { vertex = false; declaration = false; }
            annotated = code[i] == '@';
            i += 1;
            continue;
        }
        let start = i;
        while i < code.len && shader_word(code[i]) { i += 1; }
        let word = code[start..i];
        if word == "const" && stages.margin < 0.0 { stages.margin = shader_margin(code,start); }
        // A 2D sprite needs a separate clear texture only if its shader
        // can read binding 4. Treat non-literal bindings conservatively.
        if annotated && word == "binding" {
            let args = trim_start(code[i..]);
            if !starts_with(args,"(0)") && !starts_with(args,"(1)") &&
               !starts_with(args,"(2)") && !starts_with(args,"(3)") { stages.scene_binding = true; }
        }
        if annotated && word == "vertex" { vertex = true; }
        else if vertex && word == "fn" { declaration = true; }
        else if declaration {
            if word == "vertex" {
                stages.vertex = true;
                let next = trim_start(code[i..]);
                if starts_with(next,"(") {
                    let args,_,end = split_once(next[1..],')');
                    stages.sprite = end;
                    for param in split(args,',') {
                        let value = trim(param);
                        if value.len != 0 && !starts_with(value,"@builtin") { stages.sprite = false; }
                    }
                }
            }
            if word == "vertex_skinned" { stages.skinned = true; }
            if word == "vertex_instanced" { stages.instanced = true; }
            if word == "vertex_persistent" { stages.persistent = true; }
            vertex = false;
            declaration = false;
        }
        annotated = false;
    }
    return stages;
}
