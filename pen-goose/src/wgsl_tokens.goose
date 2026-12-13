// WGSL lexical structure shared by asset checks and shader variants.
import std;
import wgsl;

struct ShaderToken {
    start: i64,
    end: i64,
    close: i64 = -1,
}

fn shader_token(code: const u8[:], tokens: const ShaderToken[:], i: i64) -> const u8[:] {
    if i < 0 || i >= tokens.len { return ""; }
    let span = tokens[i];
    return code[span.start..span.end];
}

fn shader_name(name: const u8[:]) -> bool {
    return name.len > 0 && shader_word(name[0]) && !ascii::is_digit(name[0]) && name != "_" && !starts_with(name,"__");
}

fn tokenize_shader(code: const u8[:], tokens: ShaderToken[>..]&) -> bool {
    var stack: i64[>..] = [];
    var depth: i64 = 0;
    var at: i64 = 0;
    if code.len >= 3 && code[0] == 239 && code[1] == 187 && code[2] == 191 { at = 3; }
    while at < code.len {
        if at+1 < code.len && code[at..at+2] == "/*" { depth += 1; at += 2; continue; }
        if depth > 0 {
            if at+1 < code.len && code[at..at+2] == "*/" { depth -= 1; at += 2; }
            else { at += 1; }
            continue;
        }
        if at+1 < code.len && code[at..at+2] == "//" {
            while at < code.len && code[at] != '\n' && code[at] != '\r' { at += 1; }
            continue;
        }
        let start = at;
        let ch = code[start];
        at += 1;
        if is_space(ch) { continue; }
        if shader_word(ch) {
            while at < code.len && shader_word(code[at]) { at += 1; }
        } else if ch == '(' || ch == '[' || ch == '{' {
            stack.push(tokens.len);
        } else if ch == ')' || ch == ']' || ch == '}' {
            if stack.len == 0 { return false; }
            let index = stack[stack.len-1];
            stack.pop();
            let open = code[tokens[index].start];
            if (ch == ')' && open != '(') || (ch == ']' && open != '[') || (ch == '}' && open != '{') { return false; }
            tokens[index].close = tokens.len;
        } else if ch == '-' && at < code.len && code[at] == '>' {
            at += 1;
        } else if !contains("@.:;,=+-*/%&|^><!~",ch) { return false; }
        tokens.push(ShaderToken {start,at});
    }
    return depth == 0 && stack.len == 0;
}

fn after_attributes(code: const u8[:], tokens: const ShaderToken[:], start: i64) -> i64 {
    var i = start;
    while shader_token(code,tokens,i) == "@" {
        if !shader_name(shader_token(code,tokens,i+1)) { return -1; }
        i += 2;
        if shader_token(code,tokens,i) == "(" { i = tokens[i].close+1; }
    }
    return i;
}

fn after_type(code: const u8[:], tokens: const ShaderToken[:], start: i64) -> i64 {
    if !shader_name(shader_token(code,tokens,start)) { return -1; }
    var i = start+1;
    if shader_token(code,tokens,i) != "<" { return i; }
    var depth: i64 = 1;
    i += 1;
    while i < tokens.len {
        let v = shader_token(code,tokens,i);
        if v == "<" { depth += 1; }
        if v == ">" { depth -= 1; if depth == 0 { return i+1; } }
        if v == "{" || v == ";" { return -1; }
        if tokens[i].close >= 0 { i = tokens[i].close; }
        i += 1;
    }
    return -1;
}
