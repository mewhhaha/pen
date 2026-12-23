// Present diagnostics in the host. The plugin owns the message, any
// suggested change and the link to its language documentation.
import std;
import json;
import json_parse;
import text_util;

fn diagnostic_leaf(file: const u8[:]) -> const u8[:] {
    var at = file.len;
    while at > 0 && file[at-1] != '/' { at -= 1; }
    return file[at..];
}

fn diagnostic_code(raw: const u8[:]) -> u8[>..] {
    var result: u8[>..] = [];
    if raw == "unknown_name" { result.append("UNKNOWN_VALUE"); return result; }
    if raw == "GPU_FRONTEND_MALFORMED_DELIMITER" { result.append("UNMATCHED_DELIMITER"); return result; }
    let prefix = "GPU_FRONTEND_";
    let start = if starts_with(raw,prefix) { prefix.len } else { 0 };
    each_utf8(raw[start..]) {
        if it >= 97 && it <= 122 { result.push((it-32) as u8); }
        else if (it >= 48 && it <= 57) || (it >= 65 && it <= 90) { result.push(it as u8); }
        else { result.push('_'); }
    }
    return result;
}

fn diagnostic_word(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '@' || c == '$';
}

struct DiagnosticSpan {
    line: i64 = 1, col: i64 = 1, width: i64 = 1,
    first: i64 = 0, last: i64 = 0,
}

fn diagnostic_line(text: const u8[:], at: i64) -> i64 {
    var stop = at;
    while stop < text.len && text[stop] != '\n' { stop += 1; }
    return stop;
}

fn diagnostic_span(text: const u8[:], begin: i64, end: i64) -> DiagnosticSpan {
    var span = DiagnosticSpan {};
    let start = min(begin,text.len);
    for i in start {
        if text[i] == '\n' { span.first = i+1; span.line += 1; }
    }
    span.last = diagnostic_line(text,start);
    each_utf8(text[span.first..start]) { span.col += 1; }
    var stop = min(end,span.last);
    if stop <= start && start < span.last {
        stop = start;
        while stop < span.last && (diagnostic_word(text[stop]) ||
              (text[stop] == '.' && stop+1 < span.last && diagnostic_word(text[stop+1]))) { stop += 1; }
    }
    // Pen measures the inclusive final byte in character columns.
    if stop > start { each_utf8(text[start..stop-1]) { span.width += 1; } }
    return span;
}

fn diagnostic_scope(text: const u8[:], span: DiagnosticSpan, out: u8[>..]&) {
    var start = span.first;
    var end = span.last;
    let prefixes = ["io const ", "io let ", "io ", "#kernel func ", "#kernel const ",
                    "#process const ", "func ", "fn ", "const ", "type "];
    loop {
        let line = text[start..end];
        let body = if starts_with(line,"private ") { line[8..] } else { line };
        for prefix in prefixes {
            if !starts_with(body,prefix) { continue; }
            var stop = prefix.len;
            while stop < body.len && (diagnostic_word(body[stop]) || body[stop] == '.') { stop += 1; }
            let name = body[prefix.len..stop];
            if name.len == 0 || (prefix == "io " && (name == "func" || name == "let" || name == "const")) { continue; }
            format(out," › ",body[..stop]);
            return;
        }
        if start == 0 { break; }
        end = start-1;
        start = end;
        while start > 0 && text[start-1] != '\n' { start -= 1; }
    }
}

fn diagnostic_row(text: const u8[:], first: i64, last: i64, n: i64, gutter: i64, out: u8[>..]&) {
    let line = str(n);
    for _ in gutter-line.len { out.push(' '); }
    let stop = if last > first && text[last-1] == '\r' { last-1 } else { last };
    format(out,line," | ",text[first..stop],"\n");
}

fn diagnostic_mark(span: DiagnosticSpan, gutter: i64, mark: u8, label: const u8[:], out: u8[>..]&) {
    for _ in gutter { out.push(' '); }
    out.append(" | ");
    for _ in span.col-1 { out.push(' '); }
    for _ in span.width { out.push(mark); }
    if label.len > 0 { format(out," ",label); }
    out.push('\n');
}

fn diagnostic_excerpt(text: const u8[:], main_span: DiagnosticSpan, label: const u8[:],
                      details: json::Node?, out: u8[>..]&) {
    let kind,_ = json::as_string(json::member(details,"origin_kind"));
    let start,s = json::as_i64(json::member(details,"origin_start"));
    let end,e = json::as_i64(json::member(details,"origin_end"));
    let related = kind.len > 0 && s && e && start >= 0 && end > start;
    var first = main_span;
    var last = main_span;
    if related {
        let origin = diagnostic_span(text,start,end);
        if origin.line <= main_span.line { first = origin; }
        else { last = origin; }
    }
    let gutter = max(2,str(last.line).len);
    diagnostic_row(text,first.first,first.last,first.line,gutter,out);
    let note = str(if kind == "moved" || kind == "borrowed" || kind == "aliased" { kind } else { "related" }," here");
    if related && last.line == main_span.line { diagnostic_mark(first,gutter,'-',note,out); }
    if first.line == main_span.line { diagnostic_mark(main_span,gutter,'^',label,out); }
    if last.line == first.line { return; }
    if last.line-first.line <= 3 {
        var at = first.last+1;
        for i in last.line-first.line-1 {
            let stop = diagnostic_line(text,at);
            diagnostic_row(text,at,stop,first.line+i+1,gutter,out);
            at = stop+1;
        }
    } else {
        for _ in gutter { out.push(' '); }
        out.append(" ...\n");
    }
    diagnostic_row(text,last.first,last.last,last.line,gutter,out);
    if last.line == main_span.line { diagnostic_mark(main_span,gutter,'^',label,out); }
    else { diagnostic_mark(last,gutter,'-',note,out); }
}

fn diagnostic_provenance(root: json::Node?, out: u8[>..]&) -> bool {
    let p = json::member(root,"provenance");
    let stage,_ = json::as_string(json::member(p,"stage"));
    if stage != "stage0" { return false; }
    let phase,ok = json::as_string(json::member(p,"phase"));
    let input,_ = json::as_string(json::member(p,"input"));
    let generator,_ = json::as_string(json::member(p,"generator"));
    if input.len == 0 && generator.len == 0 { return false; }
    format(out,"from ",diagnostic_leaf(input)," via ",diagnostic_leaf(generator)," (stage0 ",
           if ok { phase } else { stage },")\n");
    return true;
}

fn describe_problem(file: const u8[:], source: const u8[:], found: bool, code: const u8[:],
                    start: i64, end: i64, message: const u8[:], details: const u8[:],
                    fix: const u8[:], doc: const u8[:], squid: bool, out: u8[>..]&) {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let root,_ = parse_json(details,nodes,pool);
    let generated,virtual = json::as_string(json::member(root,"virtual_source"));
    let key = diagnostic_code(code);
    if found || virtual {
        let text = if found { source } else { generated };
        let span = diagnostic_span(text,start,end);
        format(out,file,":",span.line,":",span.col,": [",key,"] (",code,") ",message,"\n");
        format(out,"in ",diagnostic_leaf(file));
        diagnostic_scope(text,span,out);
        out.push('\n');
        let _ = diagnostic_provenance(root,out);
        var label: u8[>..] = [];
        if key[..] == "SYNTAX_ERROR" || key[..] == "UNMATCHED_DELIMITER" { label.append("syntax error here"); }
        else if key[..] == "UNKNOWN_VALUE" { label.append("not in scope"); }
        else if key[..] == "TYPE_MISMATCH" { label.append("type mismatch here"); }
        else if key[..] == "ASSET_IMPORT" { label.append("generator / asset error"); }
        else {
            for b in key { label.push(if b == '_' { ' ' } else { ascii_lower_byte(b) }); }
        }
        diagnostic_excerpt(text,span,label,root,out);
        if !root && details.len > 0 { format(out,details,"\n"); }
    } else {
        format(out,file,":@",start,": [",key,"] (",code,") ",message,"\n");
        if !diagnostic_provenance(root,out) && details.len > 0 { format(out,details,"\n"); }
    }
    // Only the bundled Squid CLI profile supplies fallback help. All
    // plugins can override both fields through the same WIT record.
    let defaults = squid && ends_with(file,".sq") && (found || virtual);
    if fix.len > 0 { format(out,"fix: ",fix,"\n"); }
    else if defaults {
        if key[..] == "UNKNOWN_VALUE" {
            out.append("fix: Check spelling, prefix data constructors with `$`, or import the defining module.\n");
        } else if key[..] == "TYPE_MISMATCH" {
            out.append("fix: Align the expression type with the declared annotation or expected parameter type.\n");
        } else if key[..] == "SYNTAX_ERROR" || key[..] == "UNMATCHED_DELIMITER" {
            out.append("fix: Check Squid declaration and indented suite syntax (`squid guide --cheatsheet`).\n");
        } else if key[..] == "ASSET_IMPORT" {
            out.append("fix: Inspect the asset input format or Stage-0 generator module referenced above.\n");
        }
    }
    if doc.len > 0 { format(out,"doc: ",doc,"\n"); }
    else if defaults { format(out,"doc: squid explain ",key," (skills/squid-diagnostics/SKILL.md#",key,")\n"); }
}
