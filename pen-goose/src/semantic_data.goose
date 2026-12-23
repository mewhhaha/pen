// Optional application observations. The producer owns the schema, tag
// and object identities. Only validated, copied values reach the timeline.
import std;
import binary;
import json;
import json_parse;
import text_util;
import protocol;
import math_ext;

fn sem_keys(n: json::Node?, keys: const u8[:]) -> bool {
    if !n || !json_is_obj(n) { return false; }
    var seen: u32 = 0;
    var child .= n.first;
    while child {
        var at: i64 = 0;
        var bit: u32 = 1;
        loop {
            let start = at;
            while at < keys.len && keys[at] != ' ' { at += 1; }
            if keys[start..at] == child.key { break; }
            if at == keys.len { return false; }
            at += 1;
            bit <<= 1;
        }
        if (seen&bit) != 0 { return false; }
        seen |= bit;
        child .= child.next;
    }
    return true;
}

fn sem_absent(n: json::Node?) -> bool {
    if !n { return true; }
    match n.val { Null => { return true; }, _ => { return false; }, }
}

fn sem_count(n: json::Node?) -> i64 {
    if !n { return -1; }
    match n.val { Arr a => { return a.count; }, _ => { return -1; }, }
}

fn sem_text(n: json::Node?, key: const u8[:]) -> const u8[:] {
    let v,_ = json::as_string(json::member(n,key));
    return v;
}

fn sem_label(s: const u8[:]) -> bool {
    if s.len == 0 || s.len > 256 { return false; }
    var valid = true;
    var bytes: u8[>..] = [];
    each_utf8(s) {
        if it < 32 || (it >= 127 && it <= 159) { valid = false; }
        push_utf8(bytes,it);
    }
    return valid && bytes[..] == s;
}

fn sem_tick(n: json::Node?, key: const u8[:]) -> u64, bool {
    let s = sem_text(n,key);
    if s.len == 0 || s.len > 20 || (s.len > 1 && s[0] == '0') { return 0,false; }
    for c in s { if c < '0' || c > '9' { return 0,false; } }
    return parse_uint(s);
}

fn sem_u32(n: json::Node?) -> i64 {
    let x,ok = json::as_i64(n);
    return if ok && x >= 0 && x <= 0xffffffff { x } else { -1 };
}

fn sem_id(n: json::Node?, key: const u8[:]) -> i64 {
    return sem_u32(json::member(n,key));
}

// Bounded descriptor lists are presented in ID order, even when the
// producer reorders them between frames. A missing next ID is a duplicate.
fn sem_next(items: json::Node?, key: const u8[:], last: i64) -> json::Node? {
    guard items else { return null; }
    var best: json::Node? = null;
    var high: i64 = 4294967296;
    var item .= items.first;
    while item {
        let id = sem_id(item,key);
        if id > last && id < high { high = id; best .= item; }
        item .= item.next;
    }
    return best;
}

fn sem_find(items: json::Node?, key: const u8[:], id: i64) -> json::Node? {
    guard items else { return null; }
    var item .= items.first;
    while item {
        if sem_id(item,key) == id { return item; }
        item .= item.next;
    }
    return null;
}

fn sem_variant(schema: json::Node?, obj: json::Node?) -> json::Node? {
    let ty = sem_find(json::member(schema,"types"),"id",sem_id(obj,"type_id"));
    return sem_find(json::member(json::member(ty,"descriptor"),"variants"),"tag",sem_id(obj,"tag"));
}

fn sem_words(n: json::Node?, limit: i64) -> bool {
    if !n || sem_count(n) < 0 || sem_count(n) > limit { return false; }
    var word .= n.first;
    while word {
        if sem_u32(word) < 0 { return false; }
        word .= word.next;
    }
    return true;
}

fn sem_identity(id: json::Node?) -> bool {
    let words = json::member(id,"words");
    return sem_keys(id,"kind words") && sem_label(sem_text(id,"kind")) &&
           sem_count(words) > 0 && sem_words(words,8);
}

fn sem_compare(a: json::Node?, b: json::Node?) -> i64 {
    let kind = compare(sem_text(a,"kind"),sem_text(b,"kind"));
    if kind != 0 { return kind; }
    let left = json::member(a,"words");
    let right = json::member(b,"words");
    if !left || !right { return sem_count(left)-sem_count(right); }
    var x .= left.first;
    var y .= right.first;
    while x && y {
        let d = sem_u32(x)-sem_u32(y);
        if d != 0 { return d; }
        x .= x.next; y .= y.next;
    }
    return sem_count(left)-sem_count(right);
}

fn sem_object(sample: json::Node?, id: json::Node?) -> json::Node? {
    let objects = json::member(sample,"objects");
    guard objects else { return null; }
    var obj .= objects.first;
    while obj {
        if sem_compare(json::member(obj,"id"),id) == 0 { return obj; }
        obj .= obj.next;
    }
    return null;
}

fn sem_json(n: json::Node?, bytes: u8[>..]&) {
    let _ = write_json_value(n,bytes,0,false);
}

fn sem_kind(k: const u8[:]) -> bool {
    return k == "unsigned" || k == "float" || k == "boolean" || k == "encoded";
}

fn sem_value(n: json::Node?, out: u8[>..]&) -> bool {
    let kind = sem_text(n,"kind");
    let data = json::member(n,"value");
    if !sem_keys(n,"kind value") || !sem_kind(kind) { return false; }
    format(out,"{\"kind\":\"",kind,"\",\"value\":");
    if kind == "float" {
        let value,ok = json::as_f64(data);
        let x = value as! f32;
        if !ok || !is_finite_f32(x) { return false; }
        if x == 0.0 && binary::bits_of_f32(x) != 0 { out.append("-0.0"); }
        else { format(out,x); }
    } else {
        if kind == "unsigned" && sem_u32(data) < 0 { return false; }
        if kind == "encoded" && !sem_words(data,128) { return false; }
        let _,ok = json::as_bool(data);
        if kind == "boolean" && !ok { return false; }
        sem_json(data,out);
    }
    out.push('}');
    return true;
}

fn sem_schema(schema: json::Node?, out: u8[>..]&) -> bool {
    let types = json::member(schema,"types");
    let name = sem_text(schema,"id");
    if !sem_keys(schema,"id types") || !sem_label(name) || sem_count(types) < 1 || sem_count(types) > 16 { return false; }
    out.append("{\"id\":"); json::format_string(out,name); out.append(",\"types\":[");
    var id: i64 = -1;
    var variants: i64 = 0;
    var fields: i64 = 0;
    for i in sem_count(types) {
        let ty = sem_next(types,"id",id);
        let d = json::member(ty,"descriptor");
        let v = sem_id(d,"version");
        let list = json::member(d,"variants");
        variants += sem_count(list);
        if !sem_keys(ty,"id label descriptor") || !sem_label(sem_text(ty,"label")) ||
           !sem_keys(d,"version variants") || v <= 0 || sem_count(list) < 1 || variants > 64 { return false; }
        id = sem_id(ty,"id");
        if i > 0 { out.push(','); }
        format(out,"{\"id\":",id,",\"label\":"); json::format_string(out,sem_text(ty,"label"));
        format(out,",\"descriptor\":{\"version\":",v,",\"variants\":[");
        var tag: i64 = -1;
        for j in sem_count(list) {
            let variant = sem_next(list,"tag",tag);
            let f = json::member(variant,"fields");
            fields += sem_count(f);
            if !sem_keys(variant,"tag label fields") || !sem_label(sem_text(variant,"label")) ||
               sem_count(f) < 0 || fields > 256 { return false; }
            tag = sem_id(variant,"tag");
            if j > 0 { out.push(','); }
            format(out,"{\"tag\":",tag,",\"label\":"); json::format_string(out,sem_text(variant,"label"));
            out.append(",\"fields\":[");
            var key: i64 = -1;
            for k in sem_count(f) {
                let field = sem_next(f,"id",key);
                let label = sem_text(field,"label");
                let t = sem_text(field,"type_name");
                let kind = sem_text(field,"kind");
                if !sem_keys(field,"id label type_name kind") || !sem_label(label) || !sem_label(t) || !sem_kind(kind) {
                    return false;
                }
                key = sem_id(field,"id");
                if k > 0 { out.push(','); }
                format(out,"{\"id\":",key,",\"label\":"); json::format_string(out,label);
                out.append(",\"type_name\":"); json::format_string(out,t);
                format(out,",\"kind\":\"",kind,"\"}");
            }
            out.append("]}");
        }
        out.append("]}}");
    }
    out.append("]}");
    return true;
}

fn sem_objects(root: json::Node&, schema: json::Node?, out: u8[>..]&) -> bool {
    let objects = json::member(root,"objects");
    if !objects || sem_count(objects) < 0 || sem_count(objects) > 128 { return false; }
    var obj .= objects.first;
    var total: i64 = 0;
    var checked: i64 = 0;
    while obj {
        let id = json::member(obj,"id");
        if !sem_keys(obj,"id type_id tag fields") || !sem_identity(id) { return false; }
        var prev .= objects.first;
        for _ in checked {
            guard prev else { return false; }
            if sem_compare(json::member(prev,"id"),id) == 0 { return false; }
            prev .= prev.next;
        }
        checked += 1;
        let variant = sem_variant(schema,obj);
        let fields = json::member(obj,"fields");
        let desc = json::member(variant,"fields");
        total += sem_count(fields);
        if !variant || total > 256 || sem_count(desc) != sem_count(fields) { return false; }
        out.append("{\"id\":"); sem_json(id,out);
        format(out,",\"type_id\":",sem_id(obj,"type_id"),",\"tag\":",sem_id(obj,"tag"),",\"fields\":[");
        var key: i64 = -1;
        for i in sem_count(fields) {
            let item = sem_next(fields,"id",key);
            if !sem_keys(item,"id value") { return false; }
            key = sem_id(item,"id");
            let field = sem_find(desc,"id",key);
            let value = json::member(item,"value");
            if !field || sem_text(field,"kind") != sem_text(value,"kind") { return false; }
            if i > 0 { out.push(','); }
            format(out,"{\"id\":",key,",\"value\":");
            if !sem_value(value,out) { return false; }
            out.push('}');
        }
        out.append("]}");
        obj .= obj.next;
        if obj { out.push(','); }
    }
    return true;
}

fn sem_decisions(events: json::Node?, tick: u64, out: u8[>..]&) -> bool {
    if sem_absent(events) { out.append("null"); return true; }
    if !events || sem_count(events) < 0 || sem_count(events) > 64 { return false; }
    var last: u64 = 0;
    var row .= events.first;
    out.push('[');
    while row {
        let at,ok = sem_tick(row,"tick");
        let source = json::member(row,"source");
        if !ok || at < last || at > tick || !sem_keys(row,"tick object system source reason") ||
           !sem_identity(json::member(row,"object")) || !sem_label(sem_text(row,"system")) ||
           !sem_label(sem_text(row,"reason")) { return false; }
        if !sem_absent(source) && (!sem_keys(source,"file start end") || !sem_label(sem_text(source,"file")) ||
           sem_id(source,"start") < 0 || sem_id(source,"end") < sem_id(source,"start")) { return false; }
        last = at;
        format(out,"{\"tick\":\"",at,"\",\"object\":"); sem_json(json::member(row,"object"),out);
        out.append(",\"system\":"); json::format_string(out,sem_text(row,"system"));
        out.append(",\"source\":"); sem_json(source,out);
        out.append(",\"reason\":"); json::format_string(out,sem_text(row,"reason")); out.push('}');
        row .= row.next;
        if row { out.push(','); }
    }
    out.push(']');
    return true;
}

fn sem_decode(values: const f32[:], descriptor: u8[>..]&, sample: u8[>..]&) -> bool {
    if values.len == 0 || values.len > 65536 { return false; }
    var bytes: u8[>..] = [];
    for x in values {
        let n,ok = whole_nonneg(x);
        if !ok || n > 255 { return false; }
        bytes.push(n as u8);
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(bytes,doc,decoded);
    if !root || !sem_keys(root,"version schema tick objects decisions omitted_objects omitted_decisions") ||
       sem_id(root,"version") != 1 { return false; }
    let schema = json::member(root,"schema");
    let tick,ok = sem_tick(root,"tick");
    let objects = sem_id(root,"omitted_objects");
    let decisions = sem_id(root,"omitted_decisions");
    if !ok || objects < 0 || decisions < 0 || !sem_schema(schema,descriptor) { return false; }
    format(sample,"{\"tick\":\"",tick,"\",\"omitted_objects\":",objects,",\"omitted_decisions\":",decisions,",\"objects\":[");
    if !sem_objects(root,schema,sample) { return false; }
    sample.append("],\"decisions\":");
    if !sem_decisions(json::member(root,"decisions"),tick,sample) { return false; }
    sample.push('}');
    return true;
}
