// Protocol code generator reading protocol/schema.json (`pen codegen`).
import std;
import os;
import json;
import text_util;

fn append_upper_snake(out: u8[>..]&, s: const u8[:]) {
    for c, i in s {
        if c >= 'a' && c <= 'z' {
            out.push((c - 32) as! u8);
        } else if c == '-' || c == ' ' || c == '.' {
            out.push('_');
        } else if c >= 'A' && c <= 'Z' {
            if i > 0 && s[i - 1] >= 'a' && s[i - 1] <= 'z' {
                out.push('_');
            }
            out.push(c);
        } else {
            out.push(c);
        }
    }
}

fn emit_number(out: u8[>..]&, prefix: const u8[:], name: const u8[:], suffix: const u8[:], value: i64) {
    out.append("const ");
    out.append(prefix);
    append_upper_snake(out, name);
    out.append(suffix);
    format(out, ": i64 = ", value, ";\n");
}

fn array_len(n: json::Node?) -> i64 {
    if !n || !json_is_arr(n) { return -1; }
    var child = n.first;
    var count: i64 = 0;
    while child {
        count += 1;
        child .= child.next;
    }
    return count;
}

// Mirror pen-codegen's layout_fields. A variable record stores its head
// inline, followed by either a repeat count or values sized by the head.
fn field_width(field: const json::Node&) -> i64 {
    let kind, ok = json::as_string(json::member(field, "kind"));
    if !ok { return -1; }
    if str_eq(kind, "matrix") { return 16; }
    if str_eq(kind, "vector") {
        return array_len(json::member(json::member(field, "type"), "components"));
    }
    if str_eq(kind, "lanes") || str_eq(kind, "optional") {
        let n, valid = json::as_i64(json::member(field, "count"));
        if !valid || n < 1 || n > 16777215 { return -1; }
        return if str_eq(kind, "optional") { n + 1 } else { n };
    }
    let scalars: const u8[:][10] = ["choice","magic","schema","size","flag","f32","count","reference","tail","children"];
    for scalar in scalars { if str_eq(kind, scalar) { return 1; } }
    return -1;
}

fn emit_layout(out: u8[>..]&, prefix: const u8[:], fields: json::Node?) -> i64 {
    if !fields || !json_is_obj(fields) { return -1; }
    var field = fields.first;
    var offset: i64 = 0;
    while field {
        let width = field_width(field);
        if width < 1 { return -1; }
        emit_number(out, prefix, field.key, "", offset);
        offset += width;
        field .= field.next;
    }
    return offset;
}

fn emit_record(out: u8[>..]&, rec: json::Node?) -> bool {
    if !rec { return false; }
    let name, ok = json::as_string(json::member(rec, "constant"));
    if !ok { return false; }
    var prefix: u8[>..] = [];
    format(prefix, "LANE_", name, "_");
    var width: i64 = 0;
    let rest = json::member(rec, "rest");
    if rest {
        width = emit_layout(out, prefix, json::member(rec, "head"));
        if width < 0 { return false; }
        let kind, _ = json::as_string(json::member(rest, "kind"));
        if str_eq(kind, "repeat") {
            width += 1;
        } else if !str_eq(kind, "values") { return false; }
    } else {
        width = emit_layout(out, prefix, json::member(rec, "fields"));
    }
    if width <= 0 { return false; }
    emit_number(out, "", name, "_FLOATS", width);
    return true;
}

fn emit_schema(root: const json::Node&, out: u8[>..]&) -> bool {
    let limits = json::member(root, "limits");
    let enums = json::member(root, "enumerations");
    let inp = json::member(root, "input");
    let events = json::member(inp, "events");
    let keys = json::member(inp, "keys");
    let render = json::member(root, "render");
    let sections = json::member(render, "sections");
    let header = json::member(render, "header");
    if !limits || !enums || !events || !keys || !sections || !header ||
       array_len(limits) < 1 || array_len(enums) < 1 || array_len(events) < 1 ||
       array_len(sections) < 1 || !json_is_obj(keys) { return false; }

    out.append("// Generated from protocol/schema.json by just sync-protocol goose.\n");
    out.append("// Do not hand-edit this file.\n\n");
    var lim = limits.first;
    while lim {
        let name, ok = json::as_string(json::member(lim, "limit"));
        let value, valid = json::as_i64(json::member(lim, "value"));
        if !ok || !valid { return false; }
        emit_number(out, "", name, "", value);
        lim .= lim.next;
    }
    var en = enums.first;
    while en {
        let name, ok = json::as_string(json::member(en, "constant"));
        let vals = json::member(en, "values");
        if !ok || !vals || array_len(vals) < 1 { return false; }
        var prefix: u8[>..] = [];
        format(prefix, name, "_");
        out.push('\n');
        var item = vals.first;
        var index: i64 = 0;
        while item {
            let code, valid = json::as_string(item);
            if !valid { return false; }
            emit_number(out, prefix, code, "", index);
            index += 1;
            item .= item.next;
        }
        emit_number(out, "", name, "_COUNT", index);
        if str_eq(name, "GAMEPAD_BUTTON") || str_eq(name, "GAMEPAD_AXIS") {
            let lookup = if str_eq(name, "GAMEPAD_BUTTON") { "gamepad_button" } else { "gamepad_axis" };
            format(out, "fn ", lookup, "_index(key: const u8[:]) -> i64 {\n");
            var entry = vals.first;
            var idx: i64 = 0;
            while entry {
                let key, valid = json::as_string(entry);
                if !valid { return false; }
                format(out, "    if key == \"", key, "\" { return ", idx, "; }\n");
                idx += 1;
                entry .= entry.next;
            }
            out.append("    return -1;\n}\n");
        }
        en .= en.next;
    }
    out.append("\n// Input\n");
    let lanes = array_len(json::member(inp, "lanes"));
    if lanes < 1 { return false; }
    emit_number(out, "", "EVENT_FLOATS", "", lanes + 1);
    var ev = events.first;
    while ev {
        let name, ok = json::as_string(json::member(ev, "name"));
        let tag, valid = json::as_i64(json::member(ev, "tag"));
        if !ok || !valid { return false; }
        emit_number(out, "EV_", name, "", tag);
        ev .= ev.next;
    }
    var key = keys.first;
    while key {
        let value, ok = json::as_i64(key);
        if !ok { return false; }
        emit_number(out, "KEY_", key.key, "", value);
        key .= key.next;
    }

    out.append("\n// Render header\n");
    let magic, ok0 = json::as_i64(json::member(json::member(header, "magic"), "value"));
    let marker, ok1 = json::as_i64(json::member(json::member(render, "extensions"), "marker"));
    if !ok0 || !ok1 { return false; }
    format(out, "const PACKET_MAGIC: f32 = ", magic, ".0;\n");
    format(out, "const EXTENSIONS_MARKER: f32 = ", marker, ".0;\n");
    let width = emit_layout(out, "HDR_", header);
    if width < 1 { return false; }
    emit_number(out, "", "PACKET_HEADER_FLOATS", "", width);

    var section = sections.first;
    while section {
        let kind, ok = json::as_string(json::member(section, "kind"));
        if !ok { return false; }
        out.push('\n');
        if str_eq(kind, "records") || str_eq(kind, "variable") {
            // An owned section (inset_draws) shares its record with draws.
            let rec = json::member(section, "record");
            if !json::member(section, "owner") && !emit_record(out, rec) { return false; }
            let repeated = json::member(json::member(rec, "rest"), "record");
            if repeated && !emit_record(out, repeated) { return false; }
            if str_eq(kind, "variable") {
                let name, named = json::as_string(json::member(section, "name"));
                let bound, valid = json::as_i64(json::member(section, "maxLanes"));
                if !named || !valid { return false; }
                emit_number(out, "MAX_", name, "_LANES", bound);
            }
        } else if str_eq(kind, "lanes") {
            let name, named = json::as_string(json::member(section, "constant"));
            if named {
                let bound, valid = json::as_i64(json::member(section, "max"));
                if !valid { return false; }
                emit_number(out, "", name, "_FLOATS", bound);
            }
        } else if !str_eq(kind, "trailing") { return false; }
        section .= section.next;
    }
    while out.len > 1 && out[out.len - 2] == '\n' { out.resize(out.len - 1, 0); }
    return true;
}

fn generate_goose_protocol(schema_bytes: const u8[:], out: u8[>..]&, err_out: u8[>..]&) -> bool {
    out.clear();
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(schema_bytes, doc, dec);
    if !root || !json_is_obj(root) || !emit_schema(root, out) {
        err_out.append("invalid or unsupported protocol schema ");
        err_out.append(perr);
        return false;
    }
    return true;
}

fn run_codegen(schema_path: const u8[:], out_path: const u8[:], check_only: bool) -> i64 {
    var raw: u8[>..] = [];
    if !read_file(schema_path, raw) {
        write_stderr("error: cannot read schema: ");
        write_stderr(schema_path);
        write_stderr("\n");
        return 1;
    }
    var generated: u8[>..] = [];
    var err: u8[>..] = [];
    if !generate_goose_protocol(raw, generated, err) {
        write_stderr("error: ");
        write_stderr(err);
        write_stderr("\n");
        return 1;
    }
    if check_only {
        if out_path.len == 0 {
            write_stderr("error: codegen --check requires an output path\n");
            return 2;
        }
        var existing: u8[>..] = [];
        if !read_file(out_path, existing) {
            write_stderr("error: generated output missing: ");
            write_stderr(out_path);
            write_stderr("\n");
            return 1;
        }
        if !str_eq(existing, generated) {
            write_stderr("error: generated output out of date: ");
            write_stderr(out_path);
            write_stderr("\n");
            return 1;
        }
        print("codegen up to date: ", out_path, " (", generated.len, " bytes)");
        return 0;
    }
    if out_path.len == 0 {
        write_stdout(generated);
        return 0;
    }
    if !write_file(out_path, generated) {
        write_stderr("error: cannot write ");
        write_stderr(out_path);
        write_stderr("\n");
        return 1;
    }
    print("codegen wrote ", out_path, " (", generated.len, " bytes)");
    return 0;
}
