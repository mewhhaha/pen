// Protocol code generator reading protocol/schema.json (`pen codegen`).
import std;
import os;
import json;
import protocol;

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

fn generate_goose_protocol(schema_bytes: const u8[:], out: u8[>..]&, err_out: u8[>..]&) -> bool {
    out.clear();
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    let root, perr = json::parse(schema_bytes, doc, dec);
    if !root || !json_is_obj(root) {
        err_out.append("invalid schema.json: ");
        err_out.append(perr);
        return false;
    }

    out.append("// Generated from protocol/schema.json by pen-goose codegen.\n");
    out.append("// Do not hand-edit this file.\n\n");

    // Limits
    let limits = json::member(root, "limits");
    var limit_count: i64 = 0;
    if limits && json_is_arr(limits) {
        out.append("// Protocol limits\n");
        var cur .= limits.first;
        while cur {
            let lname = json::member(cur, "limit");
            let lval = json::member(cur, "value");
            if lname && lval {
                let ns, nok = json::as_string(lname);
                let nv, vok = json::as_i64(lval);
                if nok && vok {
                    out.append("const GEN_");
                    out.append(ns);
                    out.append(": i64 = ");
                    format(out, nv);
                    out.append(";\n");
                    limit_count += 1;
                }
            }
            cur .= cur.next;
        }
        out.push('\n');
    }

    // Enumerations
    let enums = json::member(root, "enumerations");
    var enum_count: i64 = 0;
    if enums && json_is_arr(enums) {
        out.append("// Protocol enumerations\n");
        var cur .= enums.first;
        while cur {
            let ename = json::member(cur, "name");
            let evals = json::member(cur, "values");
            if ename && evals && json_is_arr(evals) {
                let en_s, eok = json::as_string(ename);
                if eok {
                    var vcur .= evals.first;
                    var idx: i64 = 0;
                    while vcur {
                        var vname_ok = false;
                        var vstr: u8[>..] = [];
                        let direct_s, ds_ok = json::as_string(vcur);
                        if ds_ok {
                            vstr.append(direct_s);
                            vname_ok = true;
                        } else if json_is_obj(vcur) {
                            let vn = json::member(vcur, "name");
                            if vn {
                                let ns, nok = json::as_string(vn);
                                if nok { vstr.append(ns); vname_ok = true; }
                            }
                            let vc = json::member(vcur, "code");
                            if vc {
                                let cv, cok = json::as_i64(vc);
                                if cok { idx = cv; }
                            }
                        }
                        if vname_ok {
                            out.append("const GEN_");
                            append_upper_snake(out, en_s);
                            out.push('_');
                            append_upper_snake(out, vstr);
                            out.append(": i64 = ");
                            format(out, idx);
                            out.append(";\n");
                        }
                        idx += 1;
                        vcur .= vcur.next;
                    }
                    enum_count += 1;
                }
            }
            cur .= cur.next;
        }
        out.push('\n');
    }

    // Input events
    let inp = json::member(root, "input");
    var event_count: i64 = 0;
    if inp && json_is_obj(inp) {
        let evs = json::member(inp, "events");
        if evs && json_is_arr(evs) {
            out.append("// Input event tags\n");
            var cur .= evs.first;
            while cur {
                let en = json::member(cur, "name");
                let et = json::member(cur, "tag");
                if en && et {
                    let ns, nok = json::as_string(en);
                    let tv, tok = json::as_i64(et);
                    if nok && tok {
                        out.append("const GEN_EVENT_");
                        append_upper_snake(out, ns);
                        out.append(": i64 = ");
                        format(out, tv);
                        out.append(";\n");
                        event_count += 1;
                    }
                }
                cur .= cur.next;
            }
            out.push('\n');
        }
    }

    // Render magic & records summary
    let ren = json::member(root, "render");
    var rec_count: i64 = 0;
    if ren && json_is_obj(ren) {
        let magic = json::member(ren, "magic");
        if magic {
            let mv, mok = json::as_i64(magic);
            if mok {
                out.append("const GEN_PACKET_MAGIC: i64 = ");
                format(out, mv);
                out.append(";\n");
            }
        }
        let recs = json::member(ren, "records");
        if recs && json_is_arr(recs) {
            var cur .= recs.first;
            while cur {
                rec_count += 1;
                cur .= cur.next;
            }
        }
    }

    out.append("// Summary: ");
    format(out, limit_count, " limits, ", enum_count, " enumerations, ", event_count, " events, ", rec_count, " render records\n");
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
            print("codegen check ok (", generated.len, " bytes generated from ", schema_path, ")");
            return 0;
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
