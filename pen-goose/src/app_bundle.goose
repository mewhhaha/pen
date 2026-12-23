// macOS reads the app identity before starting the game. Keep project
// settings private and derive it from the public game metadata.
import std;
import json;
import json_parse;

fn identifier_char(b: u8) -> bool { return ascii::is_alnum(b) || b == '-' || b == '.'; }

fn plist_string(out: u8[>..]&, key: const u8[:], value: const u8[:]) {
    format(out,"\t<key>",key,"</key>\n\t<string>");
    for b in value {
        if b == '&' { out.append("&amp;"); }
        else if b == '<' { out.append("&lt;"); }
        else if b == '>' { out.append("&gt;"); }
        else if b >= 32 || b == 9 || b == 10 || b == 13 { out.push(b); }
    }
    out.append("</string>\n");
}

fn app_info(out: u8[>..]&, name: const u8[:], metadata: const u8[:], given: const u8[:]) -> bool {
    var identifier: u8[>..] = [];
    if given.len > 0 {
        if given[0] == '.' || given[given.len-1] == '.' { return false; }
        for b in given { if !identifier_char(b) { return false; } }
        identifier.append(given);
    } else {
        identifier.append("pen.");
        for b in name {
            if (b & 192) != 128 { identifier.push(if identifier_char(b) { b } else { '-' }); }
        }
    }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(metadata,doc,decoded);
    let title,ok = json::as_string(json::member(root,"title"));
    out.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    out.append("<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n");
    out.append("<plist version=\"1.0\">\n<dict>\n");
    plist_string(out,"CFBundleDevelopmentRegion","en");
    plist_string(out,"CFBundleDisplayName",if ok { title } else { name });
    plist_string(out,"CFBundleExecutable",name);
    plist_string(out,"CFBundleIdentifier",identifier);
    plist_string(out,"CFBundleInfoDictionaryVersion","6.0");
    plist_string(out,"CFBundleName",name);
    plist_string(out,"CFBundlePackageType","APPL");
    plist_string(out,"CFBundleShortVersionString","1.0");
    plist_string(out,"CFBundleVersion","1");
    plist_string(out,"LSApplicationCategoryType","public.app-category.games");
    plist_string(out,"LSMinimumSystemVersion","11.0");
    out.append("\t<key>NSHighResolutionCapable</key>\n\t<true/>\n</dict>\n</plist>\n");
    return true;
}
