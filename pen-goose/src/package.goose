// Deterministic Linux ustar distribution. Leave compiler grants, caches,
// player preferences and project sources out of the shipping tree.
import std;
import os;
import assets;
import protocol;
import bugreport;
import text_util;

fn package_error(s: const u8[:]) -> bool {
    write_stderr(str("build: ",s,"\n"));
    return false;
}

fn package_file(out: u8[>..]&, src: const u8[:], name: const u8[:], executable: bool) -> bool {
    var data: u8[>..] = [];
    if !read_file(src,data) { return package_error(str("cannot read ",src)); }
    if executable && (data.len < 4 || data[0] != 127 || data[1..4] != "ELF") {
        return package_error("expected a native player executable");
    }
    if !tar_member(out,name,data,if executable { 493 } else { 420 },0) {
        return package_error(str("ustar path too long: ",name));
    }
    return true;
}

fn package_tree(out: u8[>..]&, src: const u8[:], dest: const u8[:]) -> bool {
    var names: u8[>..] = [];
    var queue: StrSpan[>..] = [];
    queue.push(StrSpan { start: 0, len: 0 });
    var next: i64 = 0;
    while next < queue.len {
        let span = queue[next];
        next += 1;
        let prefix = str(names[span.start..span.start+span.len]);
        let dir = str(src,prefix);
        var list: u8[>..] = [];
        if !list_dir(dir,list) { return package_error(str("cannot list ",dir)); }
        var start: i64 = 0;
        for i in list.len+1 {
            if i < list.len && list[i] != '\n' { continue; }
            let part = list[start..i];
            start = i+1;
            if part.len == 0 || part[0] == '.' { continue; }
            if !safe_relative(part) { return package_error("invalid asset path"); }
            let suffix = str(prefix,"/",part);
            if suffix.len > 255 { return package_error(str("ustar path too long: ",suffix)); }
            let path = str(src,suffix);
            if is_dir(path) {
                queue.push(StrSpan { start: names.len, len: suffix.len });
                names.append(suffix);
            } else if !package_file(out,path,str(dest,suffix),false) { return false; }
        }
    }
    return true;
}

fn package_game(dir: const u8[:], output: const u8[:]) -> bool {
    var wasm: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene: u8[>..] = [];
    var err: u8[>..] = [];
    if !resolve_game_paths(dir,wasm,assets_dir,scene,err) { return package_error(err); }
    var catalog = Catalog {};
    if !read_catalog_file(str(assets_dir,"/catalog.json"),catalog,err) { return package_error(err); }
    var exe: u8[>..] = [];
    arg(0,exe);
    var out: u8[>..] = [];
    if !package_file(out,str(path_dir(exe),"/player-bin"),"pen",true) ||
       !package_file(out,wasm,"game/game.wasm",false) { return false; }

    let base = path_dir(assets_dir);
    let meta = str(dir,"/game.json");
    if file_exists(meta) {
        if !package_file(out,meta,"game/game.json",false) { return false; }
    } else {
        var manifest: u8[>..] = [];
        if read_file(str(dir,"/pen.json"),manifest) {
            let _ = tar_member(out,"game/game.json",raw_field(manifest,"game"),420,0);
        }
    }
    if file_exists(scene) && !package_file(out,scene,"game/main.scene",false) { return false; }
    let text_path = str(base,"/text.json");
    if file_exists(text_path) && !package_file(out,text_path,"game/text.json",false) { return false; }
    let locales = str(base,"/locales");
    if is_dir(locales) && !package_tree(out,locales,"game/locales") { return false; }
    if !package_tree(out,assets_dir,"game/assets") { return false; }
    out.resize(out.len+1024,0);
    if !ensure_directory(path_dir(output)) || !write_file_atomic(output,out) {
        return package_error(str("cannot write ",output));
    }
    print("built ",output," (",out.len," bytes)");
    return true;
}
