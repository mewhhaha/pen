// Build directories beside their destination. Keep the existing package
// live until all of the new files, including the player, have been written.
import std;
import os;
import assets;
import game_identity;
import json;
import json_parse;
import protocol;
import launcher;
import text_util;

root struct Staging {
    target: u8[>..] = [],
    work: u8[>..] = [],
}

fn staging_error(message: const u8[:]) -> bool {
    write_stderr(str("build: ",message,"\n"));
    return false;
}

fn destination_path(input: const u8[:], path: u8[>..]&) -> bool {
    if input.len == 0 || input.len > 4095 || contains(input,0) { return false; }
    var cursor: u8[>..] = [];
    let prefix = path_root(input);
    if prefix > 0 { cursor.append(input[..prefix]); }
    else if !resolve_path(".",cursor) { return false; }
    for part in split(input[prefix..],'/') {
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            let count = path_dir(cursor).len;
            cursor.resize(count,0);
        } else {
            if cursor[cursor.len-1] != '/' { cursor.push('/'); }
            cursor.append(part);
        }
    }
    var n = cursor.len;
    let base = path_root(cursor);
    while n > base && !is_dir(cursor[..n]) {
        if file_exists(cursor[..n]) { return false; }
        n = path_dir(cursor[..n]).len;
    }
    if !resolve_path(cursor[..n],path) { return false; }
    path.append(cursor[n..]);
    return true;
}

fn build_subdir(root: const u8[:], dest: const u8[:]) -> bool {
    if !within_root(dest,root) { return true; }
    if root.len >= dest.len { return false; }
    let rel = dest[root.len+1..];
    return starts_with(rel,".pen/") || within_root(rel,"dist") || within_root(rel,"target");
}

fn staging_open(stage: Staging&, source: const u8[:], output: const u8[:]) -> bool {
    var root: u8[>..] = [];
    if !resolve_path(source,root) || !destination_path(output,stage.target) {
        return staging_error(str("expected a game and an output directory, got ",source," and ",output));
    }
    let dest = stage.target[..];
    if within_root(root,dest) { return staging_error("output contains the checkout"); }
    var cursor = dest.len;
    let prefix = path_root(dest);
    while cursor > prefix {
        let git = str(dest[..cursor],"/.git");
        if is_dir(git) || file_exists(git) { break; }
        cursor = path_dir(dest[..cursor]).len;
    }
    let checkout = dest[..cursor];
    let nested = within_root(root,checkout) && within_root(dest,root);
    if !build_subdir(root,dest) || (cursor > prefix && !nested && !build_subdir(checkout,dest)) {
        return staging_error("output overlaps checkout sources. Use .pen, dist, target or a directory outside the checkout");
    }
    let parent = str(path_dir(dest));
    if !ensure_directory(parent) { return staging_error("cannot create the output parent"); }
    path_join(parent,str(".pen-build-",random_seed()),stage.work);
    if is_dir(stage.work) || file_exists(stage.work) || !make_dir(stage.work) {
        return staging_error("cannot create a temporary build directory");
    }
    return true;
}

// Remove a temporary tree without traversing links to other directories.
fn discard_output(path: const u8[:]) -> bool {
    var folders: StrSpan[>..] = [StrSpan {0,path.len}];
    var names: u8[>..] = [];
    names.append(path);
    var next: i64 = 0;
    while next < folders.len {
        let span = folders[next];
        next += 1;
        let dir = str(names[span.start..span.start+span.len]);
        var actual: u8[>..] = [];
        if !resolve_path(dir,actual) || actual[..] != dir[..] { return false; }
        var list: u8[>..] = [];
        if !list_dir(dir,list) { return false; }
        for name in split(list,'\n') {
            if name.len == 0 { continue; }
            if name == "." || name == ".." || contains(name,'/') { return false; }
            let file = str(dir,"/",name);
            if delete_file(file) { continue; }
            if !is_dir(file) { return false; }
            folders.push(StrSpan {names.len,file.len});
            names.append(file);
        }
    }
    while next > 0 {
        next -= 1;
        let span = folders[next];
        if !delete_dir(names[span.start..span.start+span.len]) { return false; }
    }
    return true;
}

// Match the named executable as well as the bundle. Leave an unrelated
// directory in the backup even if it happens to contain a game subfolder.
fn previous_app(dir: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/game/files.json"),raw) { return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = parse_json(raw,nodes,decoded);
    let name,ok = json::as_string(json::member(root,"game"));
    if !ok || !valid_game_name(name) { return false; }
    if file_exists(str(dir,"/",name,".exe")) && file_exists(str(dir,"/game/game.wasm")) { return true; }
    let contents = str(dir,"/",name,".app/Contents");
    return file_exists(str(contents,"/Info.plist")) && file_exists(str(contents,"/MacOS/",name)) &&
           file_exists(str(contents,"/Resources/game/game.wasm"));
}

fn previous_package(dir: const u8[:]) -> bool {
    if file_exists(str(dir,"/game.tar")) && file_exists(str(dir,"/player.wasm")) { return true; }
    if file_exists(str(dir,"/game.wasm")) && file_exists(str(dir,"/assets/catalog.json")) { return true; }
    if file_exists(str(dir,"/pen")) && file_exists(str(dir,"/game/game.wasm")) { return true; }
    if previous_app(dir) { return true; }
    var list: u8[>..] = [];
    return list_dir(dir,list) && list.len == 0;
}

fn staging_finish(stage: const Staging&, success: bool) -> bool {
    if !success {
        let _ = discard_output(stage.work);
        return false;
    }
    let previous = str(stage.work,".previous");
    let had = is_dir(stage.target);
    if had && (is_dir(previous) || file_exists(previous) || !rename_file(stage.target,previous)) {
        let _ = discard_output(stage.work);
        return staging_error("could not preserve the previous output");
    }
    if !rename_file(stage.work,stage.target) {
        if had && !rename_file(previous,stage.target) {
            write_stderr(str("previous output remains in ",previous,"\n"));
        }
        let _ = discard_output(stage.work);
        return staging_error("could not publish the package");
    }
    if had {
        // A player can have live saves. Move them intact instead of
        // deleting them with the previous binaries.
        let data = str(previous,"/data");
        let known = previous_package(previous);
        let kept = known && (!is_dir(data) || rename_file(data,str(stage.target,"/data")));
        if !kept || !discard_output(previous) {
            write_stderr(str("previous output preserved in ",previous,"\n"));
        }
    }
    return true;
}
