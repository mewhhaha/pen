// Deterministic Linux ustar distribution. Leave compiler grants, caches,
// player preferences and project sources out of the shipping tree.
import std;
import os;
import json;
import assets;
import locale;
import protocol;
import bugreport;
import text_util;
import aot_client;
import session_state;
import sha256;
import wasm_dec;

fn package_error(s: const u8[:]) -> bool {
    write_stderr(str("build: ",s,"\n"));
    return false;
}

// Keep at most a batch of files in the writer, regardless of the total
// size of the game. Publish the temporary archive only after its trailer.
root struct Package {
    temp: u8[>..] = [],
    bytes: u8[>..] = [],
    index: u8[>..] = [],
    written: i64 = 0,
    web: bool = false,
}

fn package_flush(out: Package&) -> bool {
    if !append_file(out.temp,out.bytes) { return package_error("cannot append to archive"); }
    out.written += out.bytes.len;
    out.bytes.clear();
    return true;
}

fn package_member(out: Package&, name: const u8[:], data: const u8[:], mode: i64) -> bool {
    let offset = out.written+out.bytes.len;
    if !tar_member(out.bytes,name,data,mode,0) { return package_error(str("ustar path too long: ",name)); }
    if out.web {
        if offset != 0 { out.index.push(','); }
        out.index.push('[');
        json::format_string(out.index,name);
        format(out.index,",",offset+512,",",data.len,"]");
    }
    return out.bytes.len < 4194304 || package_flush(out);
}

fn package_file(out: Package&, src: const u8[:], name: const u8[:], executable: bool) -> bool {
    var data: u8[>..] = [];
    if !read_file(src,data) { return package_error(str("cannot read ",src)); }
    if executable && (data.len < 4 || data[0] != 127 || data[1..4] != "ELF") {
        return package_error("expected a native player executable");
    }
    return package_member(out,name,data,if executable { 493 } else { 420 });
}

fn package_tree(out: Package&, src: const u8[:], dest: const u8[:]) -> bool {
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

fn package_aot(out: Package&, host: const u8[:], wasm: const u8[:]) -> bool {
    var session = PenSession { aot_slot: 1 };
    var module_data = WasmModule {};
    var bytes: u8[>..] = [];
    if !read_file(wasm,bytes) { return package_error("cannot read game.wasm"); }
    if !decode_wasm_module(bytes,module_data) { return package_error(module_data.err); }
    if !aot_compile(session,bytes,module_data) { return package_error(session.err); }
    var digest: u8[>..] = [];
    let sha = sha256_bytes(bytes);
    append_sha256_hex(digest,sha);
    return package_member(out,"game/game.wasm",bytes,420) &&
           package_member(out,"module.sha256",digest,420) &&
           package_file(out,str(path_dir(session.aot_pipe),"/guest.so"),"guest.so",false) &&
           package_file(out,str(host,"/pen-guest"),"pen-guest",true) &&
           package_file(out,str(host,"/libpen-aot-callback.so"),"libpen-aot-callback.so",false) &&
           package_file(out,str(host,"/aot.sh"),"aot.sh",false);
}

fn package_game(dir: const u8[:], output: const u8[:], web: bool, desktop: bool, gpu: bool, aot: bool, checkout: bool) -> bool {
    let dest = if web { str(output,"/game.tar") } else { str(output) };
    if !ensure_directory(path_dir(dest)) { return package_error("cannot create package directory"); }
    var out = Package { web: web };
    path_join(path_dir(dest),str(".pen-build-",random_seed()),out.temp);
    if file_exists(out.temp) || !write_file_atomic(out.temp,"") { return package_error("cannot create temporary archive"); }
    out.index.push('[');
    if !package_files(out,dir,web,desktop,gpu,aot,checkout) || !rename_file(out.temp,dest) {
        let _ = delete_file(out.temp);
        return package_error(str("cannot publish ",dest));
    }
    if web {
        out.index.push(']');
        var exe: u8[>..] = [];
        arg(0,exe);
        return export_site(str(path_dir(exe),"/browser"),output,out.index);
    }
    print("built ",output," (",out.written," bytes)");
    return true;
}

fn package_files(out: Package&, dir: const u8[:], web: bool, desktop: bool, gpu: bool, aot: bool, checkout: bool) -> bool {
    var wasm: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene: u8[>..] = [];
    var err: u8[>..] = [];
    if !resolve_game_paths(dir,wasm,assets_dir,scene,err,checkout) { return package_error(err); }
    var catalog = Catalog {};
    if !read_catalog_file(str(assets_dir,"/catalog.json"),catalog,err) { return package_error(err); }
    var exe: u8[>..] = [];
    arg(0,exe);
    if web && gpu && !package_member(out,"webgpu","1",420) { return false; }
    if !web && !package_file(out,str(path_dir(exe),"/player-bin"),"pen",true) { return false; }
    if desktop {
        if !package_file(out,str(path_dir(exe),"/pen-window"),"pen-window",true) { return false; }
        if gpu {
            if !package_file(out,str(path_dir(exe),"/pen-window-gpu"),"pen-window-gpu",true) ||
               !package_file(out,str(path_dir(exe),"/libpen-gpu-callbacks.so"),"libpen-gpu-callbacks.so",false) ||
               !package_file(out,str(path_dir(exe),"/libwgpu_native.so"),"libwgpu_native.so",false) ||
               !package_file(out,str(path_dir(exe),"/LICENSE.WGPU"),"LICENSE.WGPU",false) { return false; }
        }
    }
    if aot && !package_aot(out,path_dir(exe),wasm) { return false; }
    if desktop || aot {
        var play: u8[>..] = [];
        if !read_file(str(path_dir(exe),"/play"),play) || !package_member(out,"play",play,493) {
            return package_error("cannot package desktop launcher");
        }
    }
    if !aot && !package_file(out,wasm,"game/game.wasm",false) { return false; }

    let base = path_dir(assets_dir);
    let meta = str(dir,"/game.json");
    if !checkout && file_exists(meta) {
        if !package_file(out,meta,"game/game.json",false) { return false; }
    } else {
        var manifest: u8[>..] = [];
        if read_file(str(dir,"/pen.json"),manifest) {
            if !package_member(out,"game/game.json",raw_field(manifest,"game"),420) { return false; }
        }
    }
    if file_exists(scene) && !package_file(out,scene,"game/main.scene",false) { return false; }
    let text_path = str(base,"/text.json");
    if file_exists(text_path) {
        if !package_file(out,text_path,"game/text.json",false) { return false; }
        let locales = str(base,"/locales");
        var files: u8[>..] = [];
        var tags: StrSpan[>..] = [];
        translation_files(locales,files,tags);
        var index: u8[>..] = [];
        index.push('[');
        for span,i in tags {
            let tag = files[span.start..span.start+span.len];
            if i > 0 { index.push(','); }
            json::format_string(index,tag);
            let name = str("/",tag,".json");
            if !package_file(out,str(locales,name),str("game/locales",name),false) { return false; }
        }
        index.push(']');
        if !package_member(out,"game/locales/index.json",index,420) { return false; }
    }
    if !package_tree(out,assets_dir,"game/assets") { return false; }
    out.bytes.resize(out.bytes.len+1024,0);
    return package_flush(out);
}

// Mount the same game files in the browser's standard MemoryFS in one fetch.
fn export_site(host: const u8[:], dest: const u8[:], index: const u8[:]) -> bool {
    var files: u8[>..] = [];
    if !file_exists(str(host,"/player.wasm")) || !list_dir(host,files) {
        return package_error("build the browser player with just pen-goose --web first");
    }
    if !write_file_atomic(str(dest,"/files.json"),index) { return package_error("cannot write game index"); }
    var start: i64 = 0;
    for i in files.len+1 {
        if i < files.len && files[i] != '\n' { continue; }
        let name = files[start..i];
        start = i+1;
        if name.len == 0 || !(name == "index.html" || name == "LICENSE" || name == "player.wasm" || ends_with(name,".js")) { continue; }
        var bytes: u8[>..] = [];
        if !read_file(str(host,"/",name),bytes) || !write_file_atomic(str(dest,"/",name),bytes) {
            return package_error(str("cannot export ",name));
        }
    }
    print("built browser player in ",dest);
    return true;
}
