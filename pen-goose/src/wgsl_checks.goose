// Offline WGSL checks share the renderer's include expansion. Check
// syntax locally or ask wgpu-native to parse and validate without an
// adapter. An explicit --gpu also checks device capabilities.
import std;
import os;
import binary;
import wgsl;
import wgsl_tokens;
import gpu_wire;
import window_wire;
import recipe_wire;

fn shader_scalar(type_name: const u8[:]) -> bool {
    return type_name == "bool" || type_name == "f32" || type_name == "u32" || type_name == "i32" || type_name == "f16";
}

fn shader_literal_ok(expected: const u8[:], code: const u8[:], tokens: const ShaderToken[:], start: i64, end: i64) -> bool {
    var first = start;
    var last = end;
    while first < last && shader_token(code,tokens,first) == "(" && tokens[first].close == last-1 {
        first += 1;
        last -= 1;
    }
    if expected.len == 0 { return first == last; }
    if first >= last { return false; }
    let v = shader_token(code,tokens,first);
    if last == first+1 {
        if v == "true" || v == "false" { return !shader_scalar(expected) || expected == "bool"; }
        if ascii::is_digit(v[0]) && shader_scalar(expected) {
            if expected == "bool" { return false; }
            if ends_with(v,"u") { return expected == "u32"; }
            if ends_with(v,"i") { return expected == "i32"; }
            if !starts_with(v,"0x") && ends_with(v,"f") { return expected == "f32"; }
        }
        return true;
    }
    if shader_scalar(expected) && shader_token(code,tokens,first+1) == "(" && tokens[first+1].close == last-1 {
        if shader_scalar(v) { return v == expected; }
        if starts_with(v,"vec") && v.len >= 4 && ascii::is_digit(v[3]) { return false; }
    }
    return true;
}

fn shader_body(code: const u8[:], tokens: const ShaderToken[:], start: i64, expected: const u8[:]) -> bool {
    let end = tokens[start].close;
    var i = start+1;
    while i < end {
        let word = shader_token(code,tokens,i);
        if word == "fn" || word == "struct" || word == "alias" { return false; }
        if word == "return" || word == "var" || word == "let" || word == "const" {
            var j = i+1;
            var equals: i64 = -1;
            while j < end {
                let v = shader_token(code,tokens,j);
                if v == ";" { break; }
                if v == "{" || v == "}" || v == "return" || v == "let" || v == "var" { return false; }
                if v == "=" && equals < 0 { equals = j; }
                if tokens[j].close >= 0 { j = tokens[j].close; }
                j += 1;
            }
            if j == end { return false; }
            if word == "return" {
                if !shader_literal_ok(expected,code,tokens,i+1,j) { return false; }
            } else {
                if word != "var" && (equals < 0 || equals+1 == j) { return false; }
                if equals > 0 && shader_token(code,tokens,i+2) == ":" &&
                   !shader_literal_ok(shader_token(code,tokens,i+3),code,tokens,equals+1,j) { return false; }
            }
            i = j;
        }
        i += 1;
    }
    return true;
}

fn shader_syntax(code: const u8[:]) -> bool {
    var tokens: ShaderToken[>..] = [];
    if !tokenize_shader(code,tokens) { return false; }
    var i: i64 = 0;
    while i < tokens.len {
        i = after_attributes(code,tokens,i);
        if i < 0 || i >= tokens.len { return false; }
        let word = shader_token(code,tokens,i);
        if word == ";" { i += 1; continue; }
        if word == "fn" {
            if !shader_name(shader_token(code,tokens,i+1)) || shader_token(code,tokens,i+2) != "(" { return false; }
            i = tokens[i+2].close+1;
            var type_index: i64 = -1;
            if shader_token(code,tokens,i) == "->" {
                type_index = after_attributes(code,tokens,i+1);
                i = after_type(code,tokens,type_index);
            }
            if shader_token(code,tokens,i) != "{" || !shader_body(code,tokens,i,shader_token(code,tokens,type_index)) { return false; }
            i = tokens[i].close+1;
        } else if word == "struct" {
            if !shader_name(shader_token(code,tokens,i+1)) || shader_token(code,tokens,i+2) != "{" { return false; }
            let end = tokens[i+2].close;
            i += 3;
            if i == end { return false; }
            while i < end {
                i = after_attributes(code,tokens,i);
                if !shader_name(shader_token(code,tokens,i)) || shader_token(code,tokens,i+1) != ":" { return false; }
                i = after_type(code,tokens,i+2);
                if i < 0 || i > end { return false; }
                if i < end {
                    if shader_token(code,tokens,i) != "," { return false; }
                    i += 1;
                }
            }
            i += 1;
        } else {
            if word != "const" && word != "var" && word != "override" && word != "alias" &&
               word != "const_assert" && word != "enable" && word != "diagnostic" && word != "requires" { return false; }
            let first = i;
            var assigned = false;
            while i < tokens.len && shader_token(code,tokens,i) != ";" {
                let v = shader_token(code,tokens,i);
                if v == "{" || (i > first && (v == "fn" || v == "struct")) { return false; }
                if v == "=" { assigned = true; }
                if tokens[i].close >= 0 { i = tokens[i].close; }
                i += 1;
            }
            if i == tokens.len || i == first+1 || ((word == "alias" || word == "const") && !assigned) { return false; }
            i += 1;
        }
    }
    return true;
}

fn offline_shader_check(native_checks: bool, code: const u8[:], message: u8[>..]&) -> bool {
    if !native_checks || code.len == 0 || code.len > G_CHUNK { return shader_syntax(code); }
    send_word(WINDOW_GPU);
    send_asset(G_CHECK_WGSL,code);
    var ack: u8[>..] = [];
    if !read_exact(ack,4) { return false; }
    let n = binary::u32le(ack,0);
    if n == G_NO_WGSL_VALIDATOR { return shader_syntax(code); }
    if n == 0 { return true; }
    if n as i64 <= G_WGSL_DIAGNOSTIC { let _ = read_exact(message,n as i64); }
    return false;
}

fn device_shader_check(code: const u8[:]) -> bool {
    if code.len == 0 { return true; }
    if code.len > 0x3fffffff { return false; }
    send_word(WINDOW_GPU);
    send_word(G_CHECK_SHADER);
    send_word(code.len as u32);
    write_stdout(code);
    flush_stdout();
    var ack: u8[>..] = [];
    return read_exact(ack,4) && binary::u32le(ack,0) == 1;
}
