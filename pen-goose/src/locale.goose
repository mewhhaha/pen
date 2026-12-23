// Counts are classified using exactly the digits shown by the game.
// Language sets and cardinal rules follow pen-runtime/src/locale/plural.rs.
import std;
import math_ext;
import packets;
import os;
import json;
import json_parse;
import text_util;
import protocol;


fn locale_tag(src: const u8[:], out: u8[>..]&) {
    out.clear();
    for b in src {
        if b == '.' || b == '@' { break; }
        if b == '_' { out.push('-'); }
        else if b == '-' || ascii::is_alnum(b) {
            out.push(if b >= 'A' && b <= 'Z' { b+32 } else { b });
        } else { out.clear(); return; }
    }
}

fn language_of(tag: const u8[:]) -> const u8[:] {
    for ch,i in tag { if ch == '-' { return tag[..i]; } }
    return tag;
}

fn language_in(lang: const u8[:], codes: const u8[:]) -> bool {
    if lang.len == 0 { return false; }
    var start: i64 = 0;
    for i in codes.len+1 {
        if i < codes.len && codes[i] != ' ' { continue; }
        if lang == codes[start..i] { return true; }
        start = i+1;
    }
    return false;
}

fn is_rtl_language(tag: const u8[:]) -> bool {
    let lang = language_of(tag);
    if tag.len > lang.len {
        let script = language_of(tag[lang.len+1..]);
        if script.len == 4 && ascii::is_alpha(script[0]) && ascii::is_alpha(script[1]) &&
           ascii::is_alpha(script[2]) && ascii::is_alpha(script[3]) {
            return language_in(script,"arab hebr thaa syrc nkoo adlm rohg");
        }
    }
    return language_in(lang,"ar fa he iw ur ps yi dv ug ckb sd");
}

fn portugal_region(tag: const u8[:]) -> bool {
    var start: i64 = 3;
    while start < tag.len {
        let sub = language_of(tag[start..]);
        if sub.len == 1 { break; }
        if sub.len == 2 && ascii::is_alpha(sub[0]) && ascii::is_alpha(sub[1]) { return sub == "pt"; }
        if sub.len == 3 && ascii::is_digit(sub[0]) && ascii::is_digit(sub[1]) && ascii::is_digit(sub[2]) { break; }
        start += sub.len+1;
    }
    return false;
}

struct CountDigits { whole: i64, digits: i64, fraction: i64 }

fn shown_count(lang: const u8[:], count: f64, out: u8[>..]&) -> CountDigits {
    var text: u8[>..] = [];
    let size = abs(count);
    format_flt(text,size,3);
    // format_flt rounds half up. Exact half-thousandths in binary reduce
    // to odd sixteenths. Round the ties with an even lower digit down.
    if size < 4503599627370496.0 {
        let units = size*16.0;
        let n = units as! i64;
        if n as f64 == units && n%4 == 1 { text[text.len-1] -= 1; }
    }
    while text[text.len-1] == '0' { text.resize(text.len-1,0); }
    if text[text.len-1] == '.' { text.resize(text.len-1,0); }
    if count < 0.0 && text[..] != "0" { out.push('-'); }
    let comma = language_in(lang,"de nl sv da nb no nn fi et is it es ca pt fr ru uk be pl cs sk lt lv ro sl hr sr bs bg el hu tr vi id ps mk sq af az eu gl ka kk hy lo lb fo");
    var d = CountDigits { 0,0,0 };
    var decimal = false;
    for b in text {
        if b == '.' {
            decimal = true;
            out.push(if comma { ',' } else { '.' });
        } else {
            out.push(b);
            let digit = (b-'0') as i64;
            if decimal {
                d.fraction = 10*d.fraction+digit;
                d.digits += 1;
            } else {
                // All rules use at most six trailing digits for large counts.
                d.whole = 10*d.whole+digit;
                if d.whole >= 1000000000000000 { d.whole = 1000000000000000+d.whole%1000000000000000; }
            }
        }
    }
    return d;
}

fn locale_count(tag: const u8[:], count: f64, text: u8[>..]&) -> i64 {
    if !is_finite_f64(count) {
        text.append(if is_nan_f64(count) { "NaN" } else if count < 0.0 { "-inf" } else { "inf" });
        return PLURAL_CATEGORY_OTHER;
    }
    let lang = language_of(tag);
    let d = shown_count(lang,count,text);
    let i = d.whole;
    let v = d.digits;
    let f = d.fraction;
    let whole = v == 0;
    let one = whole && i == 1;
    let last = i%10;
    let pair = i%100;
    let tail = if whole { i } else { f };
    let teen = pair >= 11 && pair <= 19;
    if language_in(lang,"en de nl sv fi et ur yi sw gl ast fy ia io lij sc nb no nn bg el hu tr ps dv ug ckb sd sq af az eu ka kk ky mn ml mr ta te lb fo uz tk ne or so") {
        if one { return PLURAL_CATEGORY_ONE; }
    } else if lang == "da" {
        if one || (f != 0 && i <= 1) { return PLURAL_CATEGORY_ONE; }
    } else if language_in(lang,"is mk hr sr bs sh") {
        if tail%10 == 1 && tail%100 != 11 { return PLURAL_CATEGORY_ONE; }
        if lang != "is" && lang != "mk" && tail%10 >= 2 && tail%10 <= 4 && (tail%100 < 12 || tail%100 > 14) {
            return PLURAL_CATEGORY_FEW;
        }
    } else if language_in(lang,"es it ca fr pt") {
        let french = lang == "fr" || (lang == "pt" && !portugal_region(tag));
        if one || (french && i <= 1) { return PLURAL_CATEGORY_ONE; }
        if whole && i > 0 && i%1000000 == 0 { return PLURAL_CATEGORY_MANY; }
    } else if language_in(lang,"ru uk be pl") {
        if !whole { return PLURAL_CATEGORY_OTHER; }
        if one || (lang != "pl" && last == 1 && pair != 11) { return PLURAL_CATEGORY_ONE; }
        if last >= 2 && last <= 4 && (pair < 12 || pair > 14) { return PLURAL_CATEGORY_FEW; }
        return PLURAL_CATEGORY_MANY;
    } else if lang == "cs" || lang == "sk" {
        if !whole { return PLURAL_CATEGORY_MANY; }
        if one { return PLURAL_CATEGORY_ONE; }
        if i >= 2 && i <= 4 { return PLURAL_CATEGORY_FEW; }
    } else if lang == "lt" {
        if f != 0 { return PLURAL_CATEGORY_MANY; }
        if !teen && last == 1 { return PLURAL_CATEGORY_ONE; }
        if !teen && last >= 2 { return PLURAL_CATEGORY_FEW; }
    } else if lang == "lv" {
        if (whole && (last == 0 || teen)) || (v == 2 && f >= 11 && f <= 19) { return PLURAL_CATEGORY_ZERO; }
        if (whole && last == 1 && pair != 11) || (f%10 == 1 && (v != 2 || f != 11)) { return PLURAL_CATEGORY_ONE; }
    } else if lang == "ro" || lang == "mo" {
        if one { return PLURAL_CATEGORY_ONE; }
        if !whole || i == 0 || (pair >= 1 && pair <= 19) { return PLURAL_CATEGORY_FEW; }
    } else if lang == "sl" {
        if !whole || pair == 3 || pair == 4 { return PLURAL_CATEGORY_FEW; }
        if pair == 1 { return PLURAL_CATEGORY_ONE; }
        if pair == 2 { return PLURAL_CATEGORY_TWO; }
    } else if lang == "he" || lang == "iw" {
        if one || (i == 0 && !whole) { return PLURAL_CATEGORY_ONE; }
        if whole && i == 2 { return PLURAL_CATEGORY_TWO; }
    } else if language_in(lang,"ar mt ga cy") && whole {
        if i == 0 && (lang == "ar" || lang == "cy") { return PLURAL_CATEGORY_ZERO; }
        if one { return PLURAL_CATEGORY_ONE; }
        if i == 2 { return PLURAL_CATEGORY_TWO; }
        if lang == "cy" {
            if i == 3 { return PLURAL_CATEGORY_FEW; }
            if i == 6 { return PLURAL_CATEGORY_MANY; }
        } else if lang == "ga" {
            if i >= 3 && i <= 6 { return PLURAL_CATEGORY_FEW; }
            if i >= 7 && i <= 10 { return PLURAL_CATEGORY_MANY; }
        } else {
            if i == 0 || (pair >= 3 && pair <= 10) { return PLURAL_CATEGORY_FEW; }
            if teen || (lang == "ar" && pair >= 11) { return PLURAL_CATEGORY_MANY; }
        }
    } else if language_in(lang,"hi fa bn gu kn zu am as") {
        if i == 0 || one { return PLURAL_CATEGORY_ONE; }
    } else if lang == "pa" {
        if whole && i <= 1 { return PLURAL_CATEGORY_ONE; }
    } else if lang == "fil" || lang == "tl" {
        if tail%10 != 4 && tail%10 != 6 && tail%10 != 9 { return PLURAL_CATEGORY_ONE; }
    } else if lang == "hy" || lang == "kab" {
        if i <= 1 { return PLURAL_CATEGORY_ONE; }
    }
    return PLURAL_CATEGORY_OTHER;
}


struct LocaleEntry {
    key: StrSpan,
    translated: bool,
    plural: bool = false,
    forms: StrSpan[6],
}

fn store_text(pool: u8[>..]&, text: const u8[:]) -> StrSpan {
    let span = StrSpan { pool.len,text.len };
    pool.append(text);
    return span;
}

fn locate_text(pool: const u8[:], entries: const LocaleEntry[:], key: const u8[:]) -> i64 {
    var i = entries.len;
    while i > 0 {
        i -= 1;
        let span = entries[i].key;
        if pool[span.start..span.start+span.len] == key { return i; }
    }
    return -1;
}

fn read_message(pool: u8[>..]&, entries: LocaleEntry[>..]&, first: i64,
                key: const u8[:], node: json::Node&, allow_forms: bool, translated: bool) -> bool {
    if locate_text(pool,entries[first..],key) >= 0 { return false; }
    var item = LocaleEntry { key: store_text(pool,key), translated: translated, forms: [StrSpan { 0,-1 }; 6] };
    let plain,ok = json::as_string(node);
    if ok {
        if contains(plain,0) { return false; }
        item.forms[PLURAL_CATEGORY_OTHER] = store_text(pool,plain);
    } else {
        if !allow_forms || !json_is_obj(node) { return false; }
        item.plural = true;
        let names: const u8[:][6] = ["zero","one","two","few","many","other"];
        var form = node.first;
        while form {
            var category: i64 = -1;
            for name,index in names { if name == form.key { category = index; } }
            let value,valid = json::as_string(form);
            if category < 0 || !valid || contains(value,0) { return false; }
            item.forms[category] = store_text(pool,value);
            form .= form.next;
        }
        if item.forms[PLURAL_CATEGORY_OTHER].len < 0 { return false; }
    }
    entries.push(item);
    return true;
}

fn read_table(path: const u8[:], translated: bool, pool: u8[>..]&, entries: LocaleEntry[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if err.len > 0 || !root || !json_is_obj(root) { return false; }
    let first = entries.len;
    var field = root.first;
    while field {
        if json_is_arr(field) {
            var item = field.first;
            var index: i64 = 0;
            while item {
                if !read_message(pool,entries,first,str(field.key,".",index),item,false,translated) { return false; }
                index += 1;
                item .= item.next;
            }
        } else if !read_message(pool,entries,first,field.key,field,true,translated) { return false; }
        field .= field.next;
    }
    return true;
}

fn load_table(path: const u8[:], translated: bool, pool: u8[>..]&, entries: LocaleEntry[>..]&) -> bool {
    let size = pool.len;
    let count = entries.len;
    if read_table(path,translated,pool,entries) { return true; }
    while entries.len > count { entries.pop(); }
    pool.resize(size,0);
    write_stderr(str("invalid string table ",path,"\n"));
    return false;
}

// Packaging and lookup use the same set of translations. The browser
// bootstrap exposes the mounted game directory through list_dir too.
fn translation_files(dir: const u8[:], files: u8[>..]&, tags: StrSpan[>..]&) {
    if !list_dir(dir,files) { return; }
    var start: i64 = 0;
    for i in files.len+1 {
        if i < files.len && files[i] != '\n' { continue; }
        let name = files[start..i];
        let offset = start;
        start = i+1;
        if name.len <= 5 || !ends_with(name,".json") || name == "index.json" || !safe_relative(name) { continue; }
        if file_exists(str(dir,"/",name)) { tags.push(StrSpan { offset,name.len-5 }); }
    }
    sort(tags) { x,y => compare(files[x.start..x.start+x.len],files[y.start..y.start+y.len]) < 0 };
}

// Match tags without regard to case or separators. Report the spelling from
// the filename. A bad translation cannot replace part of the base table.
fn load_locale(parent: const u8[:], requested: const u8[:], active: u8[>..]&, normalized: u8[>..]&,
               pool: u8[>..]&, entries: LocaleEntry[>..]&) -> bool {
    let base = str(parent,"/text.json");
    if !file_exists(base) || !load_table(base,false,pool,entries) { return false; }
    active.append("en");
    normalized.append("en");
    var want: u8[>..] = [];
    locale_tag(requested,want);
    var files: u8[>..] = [];
    let dir = str(parent,"/locales");
    if want.len == 0 { return true; }
    var tags: StrSpan[>..] = [];
    translation_files(dir,files,tags);
    while want.len > 0 {
        for span in tags {
            let tag = files[span.start..span.start+span.len];
            var key: u8[>..] = [];
            locale_tag(tag,key);
            if key[..] == want[..] && load_table(str(dir,"/",tag,".json"),true,pool,entries) {
                active.clear(); active.append(tag);
                normalized.clear(); normalized.append(key);
                return true;
            }
        }
        while want.len > 0 && want[want.len-1] != '-' { want.pop(); }
        if want.len > 0 { want.pop(); }
    }
    return true;
}

fn locale_text(pool: const u8[:], item: LocaleEntry, active: const u8[:], count: f64,
               has_count: bool, out: u8[>..]&) {
    var number: u8[>..] = [];
    var category = PLURAL_CATEGORY_OTHER;
    if has_count {
        let lang = if item.translated { active } else { "en" };
        category = locale_count(lang,count,number);
    }
    let form = if item.forms[category].len < 0 { item.forms[PLURAL_CATEGORY_OTHER] } else { item.forms[category] };
    let template = pool[form.start..form.start+form.len];
    if !has_count { out.append(template); return; }
    var i: i64 = 0;
    while i < template.len {
        if starts_with(template[i..],"{count}") {
            out.append(number);
            i += 7;
        } else {
            out.push(template[i]);
            i += 1;
        }
    }
}
