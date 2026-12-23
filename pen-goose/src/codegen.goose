// Protocol code generator reading protocol/schema.json (`pen codegen`).
import std;
import os;
import json;
import json_parse;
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

// In canonical order a group's members all appear at its first field.
// In wire order new members can be appended anywhere in the header.
fn header_group(name: const u8[:]) -> const u8[:] {
    for c,i in name { if c == '.' { return name[..i]; } }
    return name;
}

fn emit_canonical_header(out: u8[>..]&, header: const json::Node&, width: i64) {
    var emitted: bool[>..] = [];
    emitted.resize(width,false);
    var order: i64[>..] = [];
    var first = header.first;
    var start: i64 = 0;
    while first {
        let kind,_ = json::as_string(json::member(first,"kind"));
        if !emitted[start] && !str_eq(kind,"magic") && !str_eq(kind,"size") {
            let group = header_group(first.key);
            var field: const json::Node? = first;
            var at = start;
            while field {
                let n = field_width(field);
                if str_eq(group,header_group(field.key)) {
                    emitted[at] = true;
                    for j in n { order.push(at+j); }
                }
                at += n;
                field .= field.next;
            }
        }
        start += field_width(first);
        first .= first.next;
    }
    format(out,"\nconst CANONICAL_HEADER: i64[",order.len,"] = [");
    for at,i in order {
        if i%16 == 0 { out.append("\n    "); } else { out.push(' '); }
        format(out,at);
        if i+1 < order.len { out.push(','); }
    }
    out.append("\n];\n");
}

// Pairs of lane offset and inclusive upper bound for integer-valued
// fields. Catalog references depend on the loaded game. Counts bounded
// by another field also get a relative check in the variable-section walk.
fn emit_bounds(out: u8[>..]&, name: const u8[:], fields: json::Node?) -> bool {
    if !fields { return false; }
    var rules: i64[>..] = [];
    var at: i64 = 0;
    var field = fields.first;
    while field {
        let kind,_ = json::as_string(json::member(field,"kind"));
        if str_eq(kind,"flag") {
            rules.push(at);
            rules.push(1);
        } else if str_eq(kind,"reference") {
            let target,_ = json::as_string(json::member(field,"to"));
            rules.push(at);
            if str_eq(target,"mesh") { rules.push(-1); }
            else if str_eq(target,"material") { rules.push(-2); }
            else if str_eq(target,"sound") { rules.push(-3); }
            else { return false; }
        } else if str_eq(kind,"count") || str_eq(kind,"children") || str_eq(kind,"tail") {
            let limit = json::member(field,"max");
            let value,number = json::as_i64(limit);
            let nested,named = json::as_i64(json::member(limit,"value"));
            let _,relative = json::as_string(limit);
            rules.push(at);
            if number { rules.push(value); }
            else if named { rules.push(nested); }
            else if relative { rules.push(16777215); }
            else { return false; }
        }
        at += field_width(field);
        field .= field.next;
    }
    if rules.len > 0 {
        format(out,"const BOUNDS_",name,": i64[",rules.len,"] = [");
        for value,i in rules {
            if i > 0 { out.append(","); }
            if i%16 == 0 && rules.len > 16 { out.append("\n    "); }
            else if i > 0 { out.push(' '); }
            format(out,value);
        }
        if rules.len > 16 { out.push('\n'); }
        out.append("];\n");
    }
    return true;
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
    if rest { return emit_bounds(out,name,json::member(rec,"head")); }
    return emit_bounds(out,name,json::member(rec,"fields"));
}

// Descriptors for the cold diagnostic walk. Keep the rendering fast path
// on the compact BOUNDS tables above. Paths retain the wire field names.
fn descriptor_limit(node: json::Node?) -> i64 {
    let n,ok = json::as_i64(node);
    if ok { return n; }
    let value,valid = json::as_i64(json::member(node,"value"));
    return if valid { value } else { -1 };
}

fn descriptor_offset(fields: const json::Node&, key: const u8[:]) -> i64 {
    var at: i64 = 0;
    var field = fields.first;
    while field {
        if field.key == key { return at; }
        at += field_width(field);
        field .= field.next;
    }
    return -1;
}

fn emit_descriptor_fields(out: u8[>..]&, name: const u8[:], fields: json::Node?) -> bool {
    if !fields { return false; }
    var field = fields.first;
    var count: i64 = 0;
    while field { count += 1; field .= field.next; }
    if count == 0 { return true; }
    format(out,"const PATHS_",name,": PacketField[",count,"] = [\n");
    field .= fields.first;
    var at: i64 = 0;
    while field {
        let kind,_ = json::as_string(json::member(field,"kind"));
        let width = field_width(field);
        format(out,"    PacketField { name: \"",field.key,"\", offset: ",at,", width: ",width,", kind: \"",kind,"\"");
        if kind == "vector" {
            let components = json::member(json::member(field,"type"),"components");
            if !components { return false; }
            var part = components.first;
            out.append(", components: \"");
            while part {
                let key,ok = json::as_string(part);
                if !ok || key.len != 1 { return false; }
                out.append(key);
                part .= part.next;
            }
            out.push('"');
        } else if kind == "reference" {
            let target,_ = json::as_string(json::member(field,"to"));
            format(out,", target: \"",target,"\"");
        } else if kind == "flag" {
            out.append(", limit: 1");
        } else if kind == "count" || kind == "children" || kind == "tail" {
            let limit = json::member(field,"max");
            let maximum = descriptor_limit(limit);
            if maximum >= 0 { format(out,", limit: ",maximum); }
            else {
                // Relative bounds in variable records, e.g. width - x.
                let expr,ok = json::as_string(limit);
                if !ok { return false; }
                var split = expr.len;
                for ch,i in expr { if ch == ' ' { split = i; break; } }
                let base = descriptor_offset(fields,expr[..split]);
                if base < 0 || base >= at { return false; }
                format(out,", relative: ",base);
                if split < expr.len {
                    if split+3 >= expr.len || expr[split..split+3] != " - " { return false; }
                    let sub = descriptor_offset(fields,expr[split+3..]);
                    if sub < 0 || sub >= at { return false; }
                    format(out,", subtract: ",sub);
                }
            }
            if kind == "tail" {
                let unit,ok = json::as_i64(json::member(field,"unit"));
                if !ok { return false; }
                format(out,", unit: ",unit);
            }
        }
        out.append(" },\n");
        at += width;
        field .= field.next;
    }
    out.append("];\n");
    return true;
}

fn emit_descriptors(out: u8[>..]&, header: const json::Node&, sections: const json::Node&) -> bool {
    out.append("\n// Field paths used only to explain a rejected packet.\n");
    out.append("struct PacketField {\n    name: const u8[:], offset: i64, width: i64, kind: const u8[:],\n");
    out.append("    components: const u8[:] = \"\", target: const u8[:] = \"\", limit: i64 = -1,\n");
    out.append("    relative: i64 = -1, subtract: i64 = -1, unit: i64 = 1,\n}\n");
    out.append("const PATHS_EMPTY: PacketField[0] = [];\nstruct PacketSection {\n    name: const u8[:], slot: i64, maximum: i64, lanes: i64 = -1, max_lanes: i64 = 0,\n");
    out.append("    width: i64 = 1, fields: const PacketField[:] = PATHS_EMPTY,\n");
    out.append("    truncated: const u8[:] = \"\", invalid: const u8[:] = \"\", mismatch: const u8[:] = \"\",\n}\n");
    if !emit_descriptor_fields(out,"HEADER",header) { return false; }
    var table: u8[>..] = [];
    var count: i64 = 0;
    var section = sections.first;
    while section {
        let kind,_ = json::as_string(json::member(section,"kind"));
        let name,_ = json::as_string(json::member(section,"name"));
        if kind != "trailing" {
            var slot: i64 = -1;
            var lanes: i64 = -1;
            var field = header.first;
            var at: i64 = 0;
            while field {
                let target,_ = json::as_string(json::member(field,"section"));
                let of,_ = json::as_string(json::member(field,"of"));
                if target == name {
                    if kind == "variable" && of == "lanes" { lanes = at; }
                    else { slot = at; }
                }
                at += field_width(field);
                field .= field.next;
            }
            let maximum = descriptor_limit(json::member(section,"max"));
            if slot < 0 || maximum < 0 { return false; }
            format(table,"    PacketSection { name: \"",name,"\", slot: ",slot,", maximum: ");
            let symbol,named = json::as_string(json::member(json::member(section,"max"),"limit"));
            if named { table.append(symbol); } else { format(table,maximum); }
            if kind == "variable" {
                let n,ok = json::as_i64(json::member(section,"maxLanes"));
                if lanes < 0 || !ok { return false; }
                format(table,", lanes: ",lanes,", max_lanes: ",n);
                let messages = json::member(section,"messages");
                let reasons: const u8[:][3] = ["truncated","invalid","mismatch"];
                for reason in reasons {
                    let text,ok = json::as_string(json::member(messages,reason));
                    if !ok { return false; }
                    format(table,",\n        ",reason,": ");
                    json::format_string(table,text);
                }
            }
            if kind != "lanes" {
                let rec = json::member(section,"record");
                let key,_ = json::as_string(json::member(rec,"constant"));
                format(table,", width: ",key,"_FLOATS");
                let fields = json::member(rec,if kind == "variable" { "head" } else { "fields" });
                if !fields { return false; }
                if fields.first {
                    format(table,", fields: PATHS_",key);
                    if !json::member(section,"owner") && !emit_descriptor_fields(out,key,fields) { return false; }
                }
                let nested = json::member(json::member(rec,"rest"),"record");
                if nested {
                    let child,_ = json::as_string(json::member(nested,"constant"));
                    if !emit_descriptor_fields(out,child,json::member(nested,"fields")) { return false; }
                }
            }
            table.append(" },\n");
            count += 1;
        }
        section .= section.next;
    }
    format(out,"const PACKET_SECTIONS: PacketSection[",count,"] = [\n",table,"];\n");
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
        if name == "TEST_DRIVER_OP" || name == "UI_ROLE" || name == "SERVICE_STATUS" ||
           name == "DEVTOOLS_OP" || name == "DEVTOOLS_FRAME" {
            format(out, "const ", name, "_NAMES: const u8[:][", index, "] = [");
            var value .= vals.first;
            while value {
                let code, _ = json::as_string(value);
                json::format_string(out,code);
                value .= value.next;
                if value { out.push(','); }
            }
            out.append("];\n");
        }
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
    out.append("// Integer field offset, upper bound. -1 mesh, -2 material, -3 sound catalog index.\n");
    if !emit_bounds(out,"HEADER",header) { return false; }
    emit_canonical_header(out,header,width);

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
    if !emit_descriptors(out,header,sections) { return false; }
    while out.len > 1 && out[out.len - 2] == '\n' { out.resize(out.len - 1, 0); }
    return true;
}

fn generate_goose_protocol(schema_bytes: const u8[:], out: u8[>..]&, err_out: u8[>..]&) -> bool {
    out.clear();
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = parse_json(schema_bytes, doc, dec);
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
