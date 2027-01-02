// The host ABI is fixed at build time. Projects add typed events and
// sections, keeping their declaration order and original field order.
import std;
import json;
import json_parse;
import extensions;
import text_util;
import plugin_component;

fn squid_name(name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    var separate = false;
    for c in name {
        let lower = ascii_lower_byte(c);
        if separate && lower != c { out.push('_'); }
        out.push(lower);
        separate = lower == c;
    }
    return out;
}

fn squid_identifier(name: const u8[:], ty: bool) -> bool {
    if name.len == 0 { return false; }
    let reserved = if ty { " Pen Event Input Array List Maybe Result Bool U32 F32 Unit " }
        else { " and as borrow break case cleanup code complete concurrent const copy data descriptor do effect else entry ever exists false fn for forall fork from func if import in infix infixl infixr is let many not of once or own pack panic region return row seal self shared then true type unique unpack use where with " };
    if find(reserved,str(" ",name," ")) >= 0 { return false; }
    for ch,i in name {
        let upper = ch >= 'A' && ch <= 'Z';
        let lower = ch >= 'a' && ch <= 'z';
        if i == 0 && upper != ty { return false; }
        if !lower && !(ty && upper) && !(i > 0 && ((ch >= '0' && ch <= '9') || (!ty && ch == '_'))) { return false; }
    }
    return true;
}

fn squid_comment(out: u8[>..]&, line: const u8[:]) {
    var width: i64 = 0;
    var start: i64 = 0;
    for i in line.len+1 {
        if i < line.len && line[i] > 32 { continue; }
        if start < i {
            let word = line[start..i];
            if width > 0 && width+1+word.len > 78 { out.push('\n'); width = 0; }
            if width == 0 { out.append("// "); }
            else { out.push(' '); width += 1; }
            out.append(word);
            width += word.len;
        }
        start = i+1;
    }
    if width > 0 { out.push('\n'); }
}

fn squid_fields(out: u8[>..]&, d: const Declarations&, item: const Declaration&, decode: bool) -> bool {
    if item.width == 0 { return true; }
    out.append(" { ");
    for i in item.width {
        let field = d.fields[item.first+i];
        let name = declaration_name(d,field.name);
        if !squid_identifier(name,false) { return plugin_error(str("invalid field name ",name)); }
        if i > 0 { out.append(", "); }
        format(out,name,": ");
        if decode {
            if field.kind != FIELD_FLOAT { out.append("lanes.integer "); }
            format(out,"lane_",i);
            if field.kind == FIELD_FLAG { out.append(" 1 == 1"); }
            if field.kind == FIELD_INTEGER { out.append(" lanes.max_integer"); }
        } else {
            out.append(if field.kind == FIELD_FLOAT { "F32" } else if field.kind == FIELD_FLAG { "Bool" } else { "U32" });
        }
    }
    out.append(" }");
    return true;
}

fn squid_doc(out: u8[>..]&, root: json::Node?, name: const u8[:], event: bool) -> bool {
    let group = json::member(root,if event { "events" } else { "sections" });
    let field = json::member(json::member(group,name),"doc");
    if field {
        let doc,ok = json::as_string(field);
        if !ok { return plugin_error("expected text in doc"); }
        squid_comment(out,str(name,": ",doc));
    } else if !event { squid_comment(out,str(name,": one of the game's own sections.")); }
    return true;
}

fn squid_extensions(d: const Declarations&, root: json::Node?, out: u8[>..]&) -> bool {
    out.append(embed_file("../bindings/header.sq.in"));
    for group in 2 {
        for item in d.items {
            if item.event != (group == 0) { continue; }
            let name = declaration_name(d,item.name);
            if !squid_identifier(name,true) { return plugin_error(str("invalid type name ",name)); }
            format(out,"const ",squid_name(name),"_tag = ",item.tag,"\n");
        }
    }
    out.append("\n// The events the host sends: pen's, and the game's own.\n");
    for item in d.items {
        if item.event && !squid_doc(out,root,declaration_name(d,item.name),true) { return false; }
    }
    out.append("type Event is data =\n  | $Pen protocol.Event\n");
    for item in d.items {
        if !item.event { continue; }
        format(out,"  | $",declaration_name(d,item.name));
        if !squid_fields(out,d,item,false) { return false; }
        out.push('\n');
    }
    out.append(embed_file("../bindings/event.sq.in"));
    for item in d.items {
        if !item.event { continue; }
        format(out,"    ",item.tag," =>\n");
        for i in item.width..3 { format(out,"      use lanes.require (lane_",i," == 0.0)\n"); }
        format(out,"      return $",declaration_name(d,item.name));
        if !squid_fields(out,d,item,true) { return false; }
        out.push('\n');
    }
    out.append(embed_file("../bindings/input.sq.in"));
    for item in d.items {
        if item.event { continue; }
        let name = declaration_name(d,item.name);
        let id = squid_name(name);
        out.push('\n');
        if !squid_doc(out,root,name,false) { return false; }
        format(out,"type ",name," is data = $",name);
        if !squid_fields(out,d,item,false) { return false; }
        format(out,"\nconst ",id,"_floats = ",item.width,"\n");
        squid_comment(out,str("Append the tag, length and these ",name,"s to a caller-owned extension packet."));
        format(out,"func append_",id," (records: #[",name,"]) -> (packet: own #[F32]): #[F32] =>\n");
        format(out,"  packet := @storage.reserve self (2 + records.length * ",id,"_floats)\n");
        format(out,"  packet := @storage.push self (U32.to_f32 ",id,"_tag)\n");
        format(out,"  packet := @storage.push self (U32.to_f32 (records.length * ",id,"_floats))\n");
        out.append("  for record in records:\n");
        for i in item.width {
            let field = d.fields[item.first+i];
            out.append("    packet := @storage.push self (");
            if field.kind == FIELD_FLAG { out.append("lanes.bit "); }
            if field.kind == FIELD_INTEGER { out.append("U32.to_f32 "); }
            format(out,"record.",declaration_name(d,field.name),")\n");
        }
        out.append("  return packet\n");
    }
    return true;
}

// Limits may vary between projects. The statically typed wire layout
// must match the host. Compare normalized fields independently of root
// member order and reject unrecognized schema changes before writing.
fn squid_protocol(schema: const u8[:], out: u8[>..]&) -> bool {
    var nodes: json::Node[>..] = [];
    var pool: u8[>..] = [];
    let root,err = parse_json(schema,nodes,pool);
    if !root || !json_is_obj(root) { return plugin_error(str("invalid protocol schema ",err)); }
    var builtins: json::Node[>..] = [];
    var text: u8[>..] = [];
    let expected,_ = parse_json(embed_file("../../protocol/schema.json"),builtins,text);
    if !expected { return false; }
    var field .= expected.first;
    while field {
        if field.key != "limits" {
            var a: u8[>..] = [];
            var b: u8[>..] = [];
            let supplied = json::member(root,field.key);
            if !supplied || !write_json_value(field,a,0,false) || !write_json_value(supplied,b,0,false) || a[..] != b[..] {
                return plugin_error(str("Squid wire layout must match the host: ",field.key));
            }
        }
        field .= field.next;
    }
    let limits = json::member(root,"limits");
    let defaults = json::member(expected,"limits");
    if !limits || !json_is_arr(limits) || !defaults { return plugin_error("missing protocol limits"); }
    out.append(embed_file("../bindings/limits.sq.in"));
    var row .= limits.first;
    var original .= defaults.first;
    while row {
        if !original { return plugin_error("unexpected protocol limit"); }
        let name,named = json::as_string(json::member(row,"limit"));
        let required,_ = json::as_string(json::member(original,"limit"));
        let value,number = json::as_i64(json::member(row,"value"));
        if !named || name != required || !number || value < 0 || value > 16777215 {
            return plugin_error(str("invalid protocol limit ",required));
        }
        let doc,_ = json::as_string(json::member(row,"doc"));
        squid_comment(out,doc);
        out.append("const ");
        for c in name { out.push(ascii_lower_byte(c)); }
        format(out," = ",value,"\n");
        row .= row.next;
        original .= original.next;
    }
    if original { return plugin_error("missing protocol limit"); }
    out.append(embed_file("../bindings/protocol.sq.in"));
    return true;
}

fn squid_bindings(dir: const u8[:], root: json::Node?, schema: const u8[:], pool: u8[>..]&, files: Generated[>..]&) -> bool {
    var protocol: u8[>..] = [];
    if !squid_protocol(schema,protocol) { return false; }
    var d = Declarations {};
    var error: u8[>..] = [];
    if !read_declarations(d,dir,error) { return plugin_error(error); }
    var ext: u8[>..] = [];
    if d.items.len > 0 && !squid_extensions(d,json::member(root,"protocol"),ext) { return false; }
    return add_generated(pool,files,"pen/extensions.sq",ext,d.items.len == 0) &&
           add_generated(pool,files,"pen/protocol_canonical.sq","",true) &&
           add_generated(pool,files,"pen/protocol_views_test.sq","",true) &&
           add_generated(pool,files,"pen/check.sq",embed_file("../bindings/check.sq"),false) &&
           add_generated(pool,files,"pen/frame.sq",embed_file("../bindings/frame.sq"),false) &&
           add_generated(pool,files,"pen/lanes.sq",embed_file("../bindings/lanes.sq"),false) &&
           add_generated(pool,files,"pen/program.sq",embed_file("../bindings/program.sq"),false) &&
           add_generated(pool,files,"pen/protocol.sq",protocol,false) &&
           add_generated(pool,files,"pen/protocol_render.sq",embed_file("../bindings/protocol_render.sq"),false) &&
           add_generated(pool,files,"pen/test.sq",embed_file("../bindings/test.sq"),false) &&
           add_generated(pool,files,"pen/types.sq",embed_file("../bindings/types.sq"),false);
}
