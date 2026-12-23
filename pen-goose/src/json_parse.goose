// Parse JSON with the standard library's scanner and node type.
//
// json::parse leaves its nested functions with an error string from the
// outer function. On Direct Wasm one such return makes goosew track every
// owned array header in the program, and each memory access then searches
// that list. Return every owned result here through one named local, as
// all of pen-goose does, so that the compiler can omit the tracking. The
// size budget for pen-bin in CI fails when it comes back.
import std;
import json;

struct JsonOpen { node: json::Node?, last: json::Node?, count: i64, object: bool }

// The first failure wins. An empty message means that parsing can go on.
fn json_fail(message: u8[>..]&, what: const u8[:], pos: i64) {
    if message.len == 0 { format(message,"json: ",what," at byte ",pos); }
}

fn json_string(text: const u8[:], pos: i64&, decoded: u8[>..]&, message: u8[>..]&) -> const u8[:] {
    let start = pos+1;
    let end,escaped = json::scan_string(text,start);
    if end >= 0 {
        pos = end+1;
        if !escaped { return text[start..end]; }
        let s,ok = json::decode_string(text,start,end,decoded);
        if ok { return s; }
    }
    json_fail(message,"bad string",pos);
    return "";
}

fn json_key(text: const u8[:], pos: i64&, decoded: u8[>..]&, message: u8[>..]&) -> const u8[:] {
    pos = json::skip_space(text,pos);
    if pos >= text.len || text[pos] != '"' { json_fail(message,"expected a key",pos); return ""; }
    let key = json_string(text,pos,decoded,message);
    if message.len > 0 { return ""; }
    pos = json::skip_space(text,pos);
    if pos >= text.len || text[pos] != ':' { json_fail(message,"expected ':'",pos); return ""; }
    pos += 1;
    return key;
}

fn json_word(text: const u8[:], pos: i64&, word: const u8[:], message: u8[>..]&) {
    if pos+word.len <= text.len && text[pos..pos+word.len] == word { pos += word.len; }
    else { json_fail(message,"expected a value",pos); }
}

// The value starting at pos. A container gets its count when it closes.
fn json_value(text: const u8[:], pos: i64&, decoded: u8[>..]&, message: u8[>..]&) -> json::Value {
    let c = text[pos];
    if c == '{' { return json::Value.Obj { count: 0 }; }
    if c == '[' { return json::Value.Arr { count: 0 }; }
    if c == '"' { return json::Value.Str { s: json_string(text,pos,decoded,message) }; }
    if c == 't' { json_word(text,pos,"true",message); return json::Value.Bool { v: true }; }
    if c == 'f' { json_word(text,pos,"false",message); return json::Value.Bool { v: false }; }
    if c == 'n' { json_word(text,pos,"null",message); return json::Value.Null; }
    let n = json::scan_number(text,pos);
    if n.end <= pos {
        json_fail(message,if c == '-' || (c >= '0' && c <= '9') { "bad number" } else { "expected a value" },pos);
        return json::Value.Null;
    }
    pos = n.end;
    if n.is_int { return json::Value.Int { v: n.int }; }
    return json::Value.Num { v: n.value };
}

// Return the root, or null and the position where the text stops being
// JSON. Strings with escapes are decoded onto `decoded`. The nodes keep
// slices of both arrays.
fn parse_json(text: const u8[:], doc: json::Node[>..]&, decoded: u8[>..]&) -> json::Node?, u8[>..] {
    var message: u8[>..] = [];
    var pos: i64 = 0;
    var root: json::Node? = null;
    var parent: json::Node? = null;
    var last: json::Node? = null;
    var count: i64 = 0;
    var object = false;
    var outer: JsonOpen[>..<] = [];
    var member = false;
    loop {
        let key = if member { json_key(text,pos,decoded,message) } else { "" };
        if message.len > 0 { return null,message; }
        pos = json::skip_space(text,pos);
        if pos >= text.len { json_fail(message,"unexpected end of input",pos); return null,message; }
        let c = text[pos];
        let val = json_value(text,pos,decoded,message);
        if message.len > 0 { return null,message; }
        let node .= doc.push(json::Node { next: null, first: null, key: key, val: val });
        if last { last.next .= node; } else if parent { parent.first .= node; } else { root .= node; }
        last .= node;
        count += 1;
        if c == '{' || c == '[' {
            outer.push(JsonOpen { node: parent, last: last, count: count, object: object });
            parent .= node;
            last .= null;
            count = 0;
            object = c == '{';
            pos = json::skip_space(text,pos+1);
            if pos >= text.len || text[pos] != (if object { '}' } else { ']' }) {
                member = object;
                continue;
            }
        } else { pos = json::skip_space(text,pos); }
        // Each close bracket completes the innermost container, and a
        // comma starts the next value.
        var more = false;
        while outer.len > 0 && pos < text.len {
            let d = text[pos];
            if d == ',' { pos += 1; more = true; break; }
            if d != (if object { '}' } else { ']' }) {
                json_fail(message,if object { "expected ',' or '}'" } else { "expected ',' or ']'" },pos);
                return null,message;
            }
            pos += 1;
            if parent { parent.val = if object { json::Value.Obj { count: count } } else { json::Value.Arr { count: count } }; }
            let o = outer[outer.len-1];
            outer.pop();
            parent .= o.node;
            last .= o.last;
            count = o.count;
            object = o.object;
            pos = json::skip_space(text,pos);
        }
        if more { member = object; continue; }
        if outer.len != 0 { json_fail(message,if object { "unclosed object" } else { "unclosed array" },pos); return null,message; }
        if pos != text.len { json_fail(message,"trailing input",pos); return null,message; }
        return root,message;
    }
}
