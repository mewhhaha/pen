// Store builds for packaged checkouts. Only the operator's --upload flag
// runs a tool. Neither the plugin nor the manifest can opt into an upload.
import std;
import json;
import json_parse;
import os;
import text_util;
import assets;
import launcher;
import staging;

root struct StoreBuild {
    steam: bool = false,
    itch: bool = false,
    upload: bool = false,
    labelled: bool = false,
    label: u8[>..] = [],
    app: i64 = 0,
    depots: i64[3] = [0;3], // linux, macos, windows in script order
    branch: u8[>..] = [],
    user: u8[>..] = [],
    destination: u8[>..] = [],
}

fn store_name(name: const u8[:]) -> bool {
    if name.len == 0 { return false; }
    for c in name {
        if !ascii::is_alnum(c) && c != '-' && c != '_' { return false; }
    }
    return true;
}

fn store_line(s: const u8[:]) -> bool {
    for c in s { if c < 32 || c == 127 { return false; } }
    return true;
}

fn itch_plan(p: StoreBuild&, cfg: json::Node?, web: bool) -> bool {
    if !cfg || !json_is_obj(cfg) { return staging_error("pen.json needs an itch object"); }
    var field .= cfg.first;
    while field {
        if field.key != "target" && field.key != "channels" { return staging_error(str("unknown itch.",field.key)); }
        field .= field.next;
    }
    let target,ok = json::as_string(json::member(cfg,"target"));
    let slash = find(target,"/");
    if !ok || slash < 0 || !store_name(target[..slash]) || !store_name(target[slash+1..]) {
        return staging_error("itch.target must be user/game");
    }
    format(p.destination,target,":");
    let channels = json::member(cfg,"channels");
    if channels {
        if !json_is_obj(channels) { return staging_error("itch.channels must be an object"); }
        var cur .= channels.first;
        while cur {
            let channel,valid = json::as_string(cur);
            if !valid || !store_name(channel) { return staging_error("invalid itch.channels name"); }
            if cur.key == (if web { "web" } else { "linux" }) { p.destination.append(channel); }
            cur .= cur.next;
        }
    }
    if p.destination.len == target.len+1 { p.destination.append(if web { "html5" } else { "linux" }); }
    var ready: u8[>..] = [];
    if p.upload && (!env("PEN_BUTLER_READY",ready) || ready[..] != "1") {
        return staging_error("--upload needs BUTLER_API_KEY");
    }
    return true;
}

fn steam_plan(p: StoreBuild&, cfg: json::Node?) -> bool {
    if !cfg || !json_is_obj(cfg) { return staging_error("pen.json needs a steam object"); }
    var field .= cfg.first;
    while field {
        if field.key != "app" && field.key != "depots" && field.key != "branch" {
            return staging_error(str("unknown steam.",field.key));
        }
        field .= field.next;
    }
    let app,ok = json::as_i64(json::member(cfg,"app"));
    if !ok || app <= 0 || app > 4294967295 || app == 480 { return staging_error("steam.app needs the game's own app ID"); }
    p.app = app;
    let branch = json::member(cfg,"branch");
    if branch {
        let name,valid = json::as_string(branch);
        if !valid || name.len == 0 || !store_line(name) || str_eq_ci(name,"default") ||
           contains(name,'"') || contains(name,'\\') { return staging_error("invalid steam.branch"); }
        p.branch.append(name);
    }
    let depots = json::member(cfg,"depots");
    if !depots || !json_is_obj(depots) { return staging_error("missing steam.depots"); }
    var item .= depots.first;
    while item {
        let id,valid = json::as_i64(item);
        if !valid || id <= 0 || id > 4294967295 { return staging_error("invalid Steam depot ID"); }
        let index = if item.key == "linux" { 0 } else if item.key == "macos" { 1 } else if item.key == "windows" { 2 } else { -1 };
        if index < 0 || p.depots[index] != 0 { return staging_error(str("invalid steam.depots platform ",item.key)); }
        p.depots[index] = id;
        item .= item.next;
    }
    if p.depots[0] == 0 { return staging_error("missing steam.depots.linux"); }
    if !env("STEAM_BUILD_USER",p.user) || p.user.len == 0 || p.user[0] == '+' || !store_line(p.user) {
        if p.upload { return staging_error("--upload needs STEAM_BUILD_USER"); }
        p.user.clear();
        p.user.append("$STEAM_BUILD_USER");
    }
    return true;
}

fn store_plan(p: StoreBuild&, root: const u8[:], output: const u8[:], checkout: bool, web: bool) -> bool {
    if !p.steam && !p.itch {
        if p.upload || p.labelled { return staging_error("--upload and --label require --steam or --itch"); }
        return true;
    }
    if !checkout || (!web && ends_with(output,".tar")) { return staging_error("stores require a checkout and a folder build"); }
    if web && p.steam { return staging_error("--steam requires a native package"); }
    var dest: u8[>..] = [];
    if !destination_path(output,dest) || !store_line(dest) || !store_line(p.label) { return staging_error("invalid store output or label"); }
    if p.steam && dest[..] == str(path_dir(dest),"/steam")[..] { return staging_error("steam/ beside the package is reserved for scripts"); }
    if p.upload && is_dir(str(dest,"/data")) { return staging_error("use a clean output folder without player data for --upload"); }
    var raw: u8[>..] = [];
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    if !read_file(str(root,"/pen.json"),raw) { return staging_error("cannot read pen.json"); }
    let config,err = parse_json(raw,doc,decoded);
    if !config || err.len > 0 { return staging_error("invalid pen.json"); }
    return (!p.steam || steam_plan(p,json::member(config,"steam"))) &&
           (!p.itch || itch_plan(p,json::member(config,"itch"),web));
}

fn vdf_field(out: u8[>..]&, key: const u8[:], value: const u8[:]) {
    format(out,"\t\"",key,"\" \"");
    for c in value {
        if c == '\\' || c == '"' { out.push('\\'); }
        out.push(c);
    }
    out.append("\"\n");
}

fn steam_scripts(p: const StoreBuild&, content: const u8[:], script: u8[>..]&) -> bool {
    let dir = str(path_dir(content),"/steam");
    var actual: u8[>..] = [];
    if !ensure_directory(dir) || !resolve_path(dir,actual) || actual[..] != dir[..] {
        return staging_error("cannot create steam/ beside the package");
    }
    let depot = p.depots[0];
    let path = str(dir,"/depot_build_",depot,".vdf");
    var mapping = str("\"DepotBuild\"\n{\n\t\"DepotID\" \"",depot,"\"\n");
    vdf_field(mapping,"ContentRoot",content);
    mapping.append("\t\"FileMapping\"\n\t{\n\t\t\"LocalPath\" \"*\"\n\t\t\"DepotPath\" \".\"\n\t\t\"Recursive\" \"1\"\n\t}\n}\n");
    if !write_file_atomic(path,mapping) { return staging_error("cannot write Steam depot script"); }
    format(script,dir,"/app_build_",p.app,".vdf");
    var app = str("\"AppBuild\"\n{\n\t\"AppID\" \"",p.app,"\"\n");
    if p.labelled { vdf_field(app,"Desc",p.label); }
    else { vdf_field(app,"Desc",str(content," (linux)")); }
    vdf_field(app,"BuildOutput",str(dir,"/output"));
    vdf_field(app,"SetLive",p.branch);
    app.append("\t\"Preview\" \"0\"\n\t\"Depots\"\n\t{\n");
    for id in p.depots {
        if id > 0 && file_exists(str(dir,"/depot_build_",id,".vdf")) {
            format(app,"\t\t\"",id,"\" \"depot_build_",id,".vdf\"\n");
        }
    }
    app.append("\t}\n}\n");
    if !write_file_atomic(script,app) { return staging_error("cannot write Steam app script"); }
    write_stderr(str("steam: ",path," for this package, and ",script,"\n"));
    return true;
}

// Only the displayed command uses shell quoting. The process receives
// each original argument as a separate field, including an empty label.
fn store_word(out: u8[>..]&, word: const u8[:]) {
    var quote = word.len == 0;
    for c in word {
        if !ascii::is_alnum(c) && !contains("-_./:+=@",c) { quote = true; break; }
    }
    if !quote || word == "$STEAM_BUILD_USER" { out.append(word); return; }
    out.push(39);
    for c in word {
        if c == 39 { out.append("'\\''"); } else { out.push(c); }
    }
    out.push(39);
}

fn store_command(tool: const u8[:], variable: const u8[:], args: const u8[:][:], upload: bool) -> bool {
    var command: u8[>..] = [];
    if !env(variable,command) || command.len == 0 { command.append(tool); }
    var shown = str(tool);
    if !upload { shown.append(", a dry run (--upload runs it)"); }
    shown.append(": ");
    store_word(shown,command);
    for arg in args {
        shown.push(' ');
        store_word(shown,arg);
    }
    shown.push('\n');
    write_stderr(shown);
    if !upload { return true; }
    child_request(tool,args.len,1);
    for arg in args { pipe_field(arg); }
    let status = child_reply();
    if status != 0 { return staging_error(str(tool," failed (",status,")")); }
    return true;
}

fn publish_stores(p: const StoreBuild&, output: const u8[:]) -> bool {
    if !p.steam && !p.itch { return true; }
    var content: u8[>..] = [];
    if !resolve_path(output,content) || !is_dir(content) { return staging_error("cannot locate packaged game"); }
    if p.steam {
        var script: u8[>..] = [];
        if !steam_scripts(p,content,script) { return false; }
        let args: const u8[:][5] = ["+login",p.user,"+run_app_build",script,"+quit"];
        if !store_command("steamcmd","PEN_STEAMCMD",args,p.upload) { return false; }
    }
    if p.itch {
        let args: const u8[:][6] = ["push",content,p.destination,"--if-changed","--userversion",p.label];
        let count = if p.labelled { 6 } else { 4 };
        if !store_command("butler","PEN_BUTLER",args[..count],p.upload) { return false; }
    }
    return true;
}
