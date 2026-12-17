// Check authoring tables using the same entries and count rules as runtime
// locale lookup. Untranslated keys use the base and are informational.
import std;
import os;
import locale;
import unicode_data;
import asset_checks;
import globs;
import protocol;

fn placeholder_name(name: const u8[:]) -> bool {
    if name.len == 0 { return false; }
    var valid = true;
    each_utf8(name) { cp =>
        if cp < 128 {
            if cp != '_' && !ascii::is_alnum(cp as! u8) { valid = false; }
        } else {
            var lo: i64 = 0;
            var hi = PLACEHOLDER_RANGES.len;
            while lo < hi {
                let mid = (lo+hi)/2;
                if PLACEHOLDER_RANGES[mid] <= cp { lo = mid+1; } else { hi = mid; }
            }
            if (lo&1) == 0 { valid = false; }
        }
    };
    return valid;
}

fn placeholders(pool: const u8[:], entry: LocaleEntry, names: PathSet&) {
    for form in entry.forms {
        if form.len < 3 { continue; }
        let text = pool[form.start..form.start+form.len];
        var first: i64 = -1;
        for b,i in text {
            if b == '{' { first = i+1; }
            if b == '}' && first >= 0 {
                let name = text[first..i];
                if placeholder_name(name) { add_path(names,name); }
                first = -1;
            }
        }
    }
    sort_paths(names);
}

fn check_placeholders(c: AssetChecks&, path: const u8[:], prefix: const u8[:], base: const u8[:], original: LocaleEntry,
                      translation: const u8[:], entry: LocaleEntry) {
    var wanted = PathSet {};
    var given = PathSet {};
    placeholders(base,original,wanted);
    placeholders(translation,entry,given);
    for i in wanted.names.len {
        let name = file_key(wanted,i);
        if !has_path(given,name) {
            asset_finding(c,LINT_LOCALE,path,str(prefix,"lacks {",name,"}, which the base string has"),false);
        }
    }
    for i in given.names.len {
        let name = file_key(given,i);
        if !has_path(wanted,name) {
            asset_finding(c,LINT_LOCALE,path,str(prefix,"has {",name,"}, which the base string lacks"),true);
        }
    }
}

fn check_translations(c: AssetChecks&, path: const u8[:], tag: const u8[:], base: const u8[:],
                      originals: const LocaleEntry[:], pool: const u8[:], entries: const LocaleEntry[:]) {
    let names: const u8[:][6] = ["zero","one","two","few","many","other"];
    var normalized: u8[>..] = [];
    locale_tag(tag,normalized);
    // These representatives exercise each category of the supported
    // cardinal rules, including fractional and exact-million forms.
    var used: bool[6] = [false; 6];
    used[5] = true;
    let counts: f64[10] = [0.0,1.0,2.0,3.0,5.0,6.0,7.0,11.0,1.5,1000000.0];
    for n in counts {
        var shown: u8[>..] = [];
        used[locale_count(normalized,n,shown)] = true;
    }
    for entry in entries {
        let key = pool[entry.key.start..entry.key.start+entry.key.len];
        let prefix = str(tag,if entry.translated { "" } else { " (base)" }," \"",key,"\": ");
        let index = locate_text(base,originals,key);
        if index < 0 {
            asset_finding(c,LINT_LOCALE,path,str(prefix,"no such key in the base table"),true);
            continue;
        }
        let original = originals[index];
        if entry.plural || original.plural {
            for name,i in names {
                if !used[i] && entry.forms[i].len >= 0 {
                    asset_finding(c,LINT_LOCALE,path,str(prefix,"the \"",name,"\" form is never used in ",tag),false);
                }
            }
            for name,i in names {
                if used[i] && entry.forms[i].len < 0 {
                    asset_finding(c,LINT_LOCALE,path,str(prefix,"no \"",name,"\" form; those counts show the \"other\" form"),false);
                }
            }
        }
        if entry.translated { check_placeholders(c,path,prefix,base,original,pool,entry); }
    }
}

fn lint_locales(c: AssetChecks&, parent: const u8[:]) {
    let path = str(parent,"/text.json");
    if !file_exists(path) { return; }
    var base: u8[>..] = [];
    var originals: LocaleEntry[>..] = [];
    let ok = read_table(path,false,base,originals);
    if !ok { asset_finding(c,LINT_LOCALE,"text.json",str(path,": invalid string table"),true); }
    else { check_translations(c,"text.json","en",base,originals,base,originals); }
    var files: u8[>..] = [];
    var tags: StrSpan[>..] = [];
    translation_files(str(parent,"/locales"),files,tags);
    for span in tags {
        let tag = files[span.start..span.start+span.len];
        let key = str("locales/",tag,".json");
        let file = str(parent,"/",key);
        var pool: u8[>..] = [];
        var entries: LocaleEntry[>..] = [];
        if !read_table(file,true,pool,entries) {
            asset_finding(c,LINT_LOCALE,key,str(file,": invalid string table"),true);
        } else if ok {
            check_translations(c,key,tag,base,originals,pool,entries);
        }
    }
}
