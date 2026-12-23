// Public metadata shared by an exported bundle and the shipping player.
// Never copy the compiler configuration or grants into game.json.
import std;
import os;
import json;
import json_parse;
import launcher;
import text_util;
import assets;

fn game_name_byte(c: u8) -> bool {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           c >= 128 || c == ' ' || c == '-' || c == '_' || c == '+' || c == '.';
}

fn valid_game_name(name: const u8[:]) -> bool {
    if name.len == 0 || name.len > 64 || name[0] == '.' || name[name.len-1] == '.' || name[name.len-1] == ' ' { return false; }
    var lower: u8[>..] = [];
    for c in name {
        if !game_name_byte(c) { return false; }
        lower.push(ascii_lower_byte(c));
    }
    if lower[..] == "con" || lower[..] == "prn" || lower[..] == "aux" || lower[..] == "nul" { return false; }
    return lower.len != 4 || (lower[..3] != "com" && lower[..3] != "lpt") || lower[3] < '0' || lower[3] > '9';
}

fn default_game_name(dir: const u8[:], name: u8[>..]&) {
    var resolved: u8[>..] = [];
    if resolve_path(dir,resolved) {
        var start = resolved.len;
        while start > 0 && resolved[start-1] != '/' { start -= 1; }
        for c in resolved[start..] {
            if c == '.' && name.len == 0 { continue; }
            name.push(if game_name_byte(c) { c } else { '-' });
        }
        while name.len > 0 && (name[name.len-1] == ' ' || name[name.len-1] == '.') { name.pop(); }
    }
    if !valid_game_name(name) { name.clear(); name.append("game"); }
}

fn report_config_ok(raw: const u8[:]) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,doc,decoded);
    if !root || !json_is_obj(root) || !root.first { return false; }
    let field = root.first;
    if !field || field.next { return false; }
    let endpoint,ok = json::as_string(json::member(root,"endpoint"));
    if !ok || endpoint.len > 2048 { return false; }
    for c in endpoint { if c <= 32 || c >= 127 || c == '"' { return false; } }
    if starts_with(endpoint,"https://") { return true; }
    let hosts: const u8[:][3] = ["http://127.0.0.1","http://localhost","http://[::1]"];
    for host in hosts {
        if starts_with(endpoint,host) && (endpoint.len == host.len || endpoint[host.len] == '/' || endpoint[host.len] == ':') {
            return true;
        }
    }
    return false;
}

// A bundle exposes the game object at the root. A checkout keeps it
// under "game" beside the private compiler and plugin configuration.
fn read_game_name(game: json::Node?, name: u8[>..]&) -> bool {
    let key = json::member(game,"name");
    if key {
        let v,ok = json::as_string(key);
        if !ok || !valid_game_name(v) { return false; }
        name.append(v);
    }
    return true;
}

fn game_identity(dir: const u8[:], checkout: bool, name: u8[>..]&, metadata: u8[>..]&, reports: u8[>..]&) -> bool {
    var manifest: u8[>..] = [];
    let bundled = !checkout && file_exists(str(dir,"/game.json"));
    let file = if bundled { "/game.json" } else { "/pen.json" };
    let has_file = file_exists(str(dir,file));
    if has_file && !read_file(str(dir,file),manifest) { return false; }
    if !has_file { manifest.append("{}"); }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(manifest,doc,decoded);
    if !root || !json_is_obj(root) { return false; }
    var game .= json::member(root,"game");
    if bundled { game .= root; }
    if game && !json_is_obj(game) { return false; }
    if !read_game_name(game,name) { return false; }
    if name.len == 0 { default_game_name(dir,name); }
    let title = json::member(game,"title");
    let players = json::member(game,"players");
    let heading,valid = json::as_string(title);
    let count,whole = json::as_i64(players);
    if title && !valid || players && (!whole || count < 1 || count > 32) { return false; }
    if !checkout && game {
        if bundled { metadata.append(manifest); }
        else { metadata.append(raw_field(manifest,"game")); }
    } else {
        metadata.append("{\"name\":");
        json::format_string(metadata,name);
        metadata.append(",\"title\":");
        if valid { json::format_string(metadata,heading); } else { json::format_string(metadata,name); }
        if whole && count > 1 { format(metadata,",\"players\":",count); }
        metadata.append("}\n");
    }
    if !bundled && json::member(root,"reports") { reports.append(raw_field(manifest,"reports")); }
    else if file_exists(str(dir,"/reports.json")) {
        if !read_file(str(dir,"/reports.json"),reports) { return false; }
    }
    return reports.len == 0 || report_config_ok(reports);
}
