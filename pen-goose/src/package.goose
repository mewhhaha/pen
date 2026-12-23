// Deterministic folder and ustar distribution. Leave compiler grants, caches,
// player preferences and project sources out of the shipping tree.
import std;
import binary;
import os;
import json;
import assets;
import game_identity;
import staging;
import web_export;
import web_features;
import web_zip;
import launcher;
import asset_graph;
import ink_saved;
import scene_assets;
import mesh_pack;
import mesh_cache;
import locale;
import protocol;
import bugreport;
import text_util;
import aot_client;
import session_state;
import sha256;
import package_manifest;
import runtime_match;
import binary_copy;
import app_bundle;
import shipping_wasm;
import asset_cache;
import wasm_dec;

fn package_error(s: const u8[:]) -> bool {
    write_stderr(str("build: ",s,"\n"));
    return false;
}

// Keep at most a batch of files in the writer, regardless of the total
// size of the game. Publish the temporary archive only after its trailer.
root struct Package {
    browser: WebPlan = WebPlan {},
    optimize: bool = false,
    desktop: bool = false,
    gpu: bool = false,
    aot: bool = false,
    cpu: u8[>..] = [],
    runtime: u8[>..] = [],
    native_copy: bool = false,
    target: u8[>..] = [],
    bundle_id: u8[>..] = [],
    resources: u8[>..] = [],
    temp: u8[>..] = [],
    folder: u8[>..] = [],
    store: u8[>..] = [],
    entries: VersionEntry[>..] = [],
    entry_pool: u8[>..] = [],
    loose: bool = false,
    deadlines: bool = false,
    network: bool = false,
    bytes: u8[>..] = [],
    index: u8[>..] = [],
    written: i64 = 0,
    epoch: i64 = 0,
    timestamped: bool = false,
    web: bool = false,
}

// Keep the timestamp out of the game identity. A builder can choose a
// release time for the staged tree, including a web export's sidecars.
fn package_epoch(out: Package&, tar: bool) -> bool {
    var raw: u8[>..] = [];
    if !env("SOURCE_DATE_EPOCH",raw) { return true; }
    let text = trim(raw);
    let digits = if starts_with(text,"+") { text[1..] } else { text };
    let seconds,ok = parse_int(digits);
    var valid = ok && seconds >= 0;
    for b in digits { if b < '0' || b > '9' { valid = false; } }
    if !valid { return package_error("SOURCE_DATE_EPOCH must be seconds since 1970"); }
    // A ustar member has eleven octal digits before the terminator.
    if tar && seconds > 8589934591 { return package_error("SOURCE_DATE_EPOCH exceeds the ustar limit"); }
    out.epoch = seconds;
    out.timestamped = true;
    return true;
}

fn package_touch(out: const Package&, path: const u8[:]) -> bool {
    if !out.timestamped { return true; }
    var pipe: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" {
        return package_error("SOURCE_DATE_EPOCH requires the pen launcher");
    }
    child_request("timestamp",1,1);
    pipe_field(path);
    pipe_field(str(out.epoch));
    return child_reply() == 0 || package_error("could not set package modification times");
}

fn package_flush(out: Package&) -> bool {
    if !append_file(out.temp,out.bytes) { return package_error("cannot append to archive"); }
    out.written += out.bytes.len;
    out.bytes.clear();
    return true;
}

fn mark_executable(path: const u8[:]) -> bool {
    var pipe: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" {
        return package_error("use the pen launcher to mark executables in a native folder");
    }
    child_request("executable",1,1);
    pipe_field(path);
    return child_reply() == 0 || package_error(str("cannot mark executable ",path));
}

fn package_player(out: Package&, cli: const u8[:], key: const u8[:], size: i64) -> bool {
    return package_binary(out,out.runtime,key,size,str("pen-goose-player-v1:",cli[cli.len-64..]),true);
}

// Stream large players and guest libraries directly to the staging area.
fn package_binary(out: Package&, source: const u8[:], key: const u8[:], size: i64,
                  marker: const u8[:], executable: bool) -> bool {
    if !safe_relative(key) { return package_error("invalid player name"); }
    let archive = out.folder.len == 0;
    var dest: u8[>..] = [];
    if archive {
        if !tar_header(out.bytes,key,size,if executable { 493 } else { 420 },out.epoch) || !package_flush(out) { return false; }
        dest.append(out.temp);
    } else {
        path_join(out.folder,key,dest);
        if !ensure_directory(path_dir(dest)) { return package_error("cannot create player directory"); }
    }
    var digest: u8[>..] = [];
    if !stage_binary(out.native_copy,source,dest,size,archive,marker,digest) {
        if marker.len == 0 { return package_error(str("cannot copy ",key)); }
        return package_error("cannot copy or incompatible Goose player, build the CLI and player from the same sources");
    }
    out.written += size;
    if archive {
        // The next member aligns its padding relative to the start
        // of the buffer. Finish this record before filling it again.
        out.bytes.resize((512-size%512)%512,0);
        if out.bytes.len > 0 && !package_flush(out) { return false; }
    } else {
        if executable && !mark_executable(dest) { return false; }
        version_entry(out.entries,out.entry_pool,key,digest,size,executable);
    }
    return true;
}

fn package_member(out: Package&, key: const u8[:], data: const u8[:], mode: i64) -> bool {
    var nested: u8[>..] = [];
    if out.resources.len > 0 && starts_with(key,"game/") { format(nested,out.resources,key); }
    let name = if nested.len > 0 { nested[..] } else { key };
    if out.folder.len != 0 {
        if out.loose && !starts_with(name,"game/") { return false; }
        let rel = if out.loose { name[5..] } else { name };
        if !safe_relative(rel) { return package_error("invalid package member name"); }
        let path = str(out.folder,"/",rel);
        if !ensure_directory(path_dir(path)) || !write_file(path,data) { return package_error(str("cannot write ",rel)); }
        if mode == 493 && !mark_executable(path) { return false; }
        if !out.loose {
            version_entry(out.entries,out.entry_pool,name,asset_digest(data),data.len,mode == 493);
        }
        out.written += data.len;
        return true;
    }
    if out.web && out.index.len > 1 { out.index.push(','); }
    // Keep small, frequently used assets together. Leave catalog meshes
    // addressable so the renderer can fetch them on first use. Inspection
    // and playback share the same guest and starting scene.
    let mesh = out.gpu && starts_with(name,"game/assets/") && ends_with(name,".mesh.json");
    if out.web && out.browser.checks && (mesh || name == "game/game.wasm" || name == "game/main.scene") {
        let file = if mesh { name[5..] } else if name == "game/game.wasm" { "game.wasm" } else { "scene.bin" };
        if !safe_relative(file) { return package_error("invalid web file name"); }
        let dest = str(path_dir(out.temp),"/",file);
        if !ensure_directory(path_dir(dest)) || !write_file_atomic(dest,data) {
            return package_error(str("cannot write ",file));
        }
        out.index.push('[');
        json::format_string(out.index,name);
        out.index.push(',');
        json::format_string(out.index,file);
        format(out.index,",",data.len,"]");
        return true;
    }
    let offset = out.written+out.bytes.len;
    if !tar_member(out.bytes,name,data,mode,out.epoch) { return package_error(str("ustar path too long: ",name)); }
    if out.web {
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

// Keep packed sources separate from the renderer's geometry-only cache.
fn pack_mesh_asset(source: const u8[:], packed: u8[>..]&) -> bool {
    if source.len < 65536 || source[..4] == "PMSH" || source[..4] == "PMRP" {
        return mesh_pack(source,packed);
    }
    let digest = sha256_bytes(source);
    if mesh_cache_read("packed-v1",digest,packed) { return true; }
    if !mesh_pack(source,packed) { return false; }
    mesh_cache_write("packed-v1",digest,packed);
    return true;
}

fn package_asset(out: Package&, dir: const u8[:], key: const u8[:]) -> bool {
    let path = str(dir,"/",key);
    let name = str("game/assets/",key);
    if out.loose || !ends_with(key,".mesh.json") { return package_file(out,path,name,false); }
    var raw: u8[>..] = [];
    var packed: u8[>..] = [];
    if !read_file(path,raw) { return package_error(str("cannot read ",path)); }
    if !pack_mesh_asset(raw,packed) {
        write_stderr(str("build: shipping unrecognized mesh unchanged ",key,"\n"));
        return package_member(out,name,raw,420);
    }
    return package_member(out,name,packed,420);
}

fn package_assets(out: Package&, dir: const u8[:], wasm: const u8[:]) -> bool {
    var paths = AssetPaths {};
    let listed = if out.loose { asset_files(dir,paths) } else { shipping_assets(dir,wasm,paths) };
    if !listed { return package_error(str("cannot enumerate assets in ",dir)); }
    for i in paths.keys.len {
        let key = asset_key(paths,i);
        if (paths.used[i] || out.loose) && key != "scenes.json" && !package_asset(out,dir,key) { return false; }
    }
    return true;
}

fn package_aot(out: Package&, host: const u8[:], wasm: const u8[:], machine: u16,
               target: const u8[:] = "", bin: const u8[:] = "") -> bool {
    let cross = target.len > 0;
    let win = target == WINDOWS_X64;
    if machine == 183 || target == MAC_ARM64 {
        if out.cpu.len > 0 { return package_error("--cpu requires the x64 backend"); }
    } else if out.cpu.len == 0 { out.cpu.append("x86-64-v2"); }
    var session = PenSession { aot_slot: 1 };
    var module_data = WasmModule {};
    var bytes: u8[>..] = [];
    if !read_file(wasm,bytes) { return package_error("cannot read game.wasm"); }
    if !decode_wasm_module(bytes,module_data) { return package_error(module_data.err); }
    var backend: u8[>..] = [];
    if cross {
        backend.append(if win { "windows" } else if target == MAC_ARM64 { "macos-arm64" } else { "macos-x64" });
    } else { format(backend,machine); }
    if !aot_compile_target(session,bytes,module_data,out.cpu,backend) { return package_error(session.err); }
    let filename = if win { "guest.dll" } else if cross { "libguest.dylib" } else { "guest.so" };
    let path = str(path_dir(session.aot_pipe),"/",filename);
    var library: u8[>..] = [];
    let size = image_header(path,library);
    if size < 64 || (cross && native_target(library,true) != target) ||
       (!cross && (binary::u32le(library,0) != 0x464c457f || binary::u16le(library,16) != 3 ||
                   binary::u16le(library,18) != machine)) {
        return package_error("compiled guest does not match the player");
    }
    if machine == 62 && (!package_file(out,str(host,"/pen-guest"),"pen-guest",true) ||
       !package_file(out,str(host,"/libpen-aot-callback.so"),"libpen-aot-callback.so",false)) { return false; }
    var digest: u8[>..] = [];
    let sha = sha256_bytes(bytes);
    append_sha256_hex(digest,sha);
    return package_member(out,"game/game.wasm",bytes,420) &&
           package_member(out,str(bin,"module.sha256"),digest,420) &&
           package_binary(out,path,str(bin,filename),size,"",false) &&
           (cross || package_file(out,str(host,"/aot.sh"),"aot.sh",false));
}

fn package_game(out: Package&, dir: const u8[:], output: const u8[:],
                archive: const u8[:], checkout: bool, store: const u8[:]) -> bool {
    let web = out.web;
    let loose = out.loose;
    let tar = !web && !loose && ends_with(output,".tar");
    if !loose && !package_epoch(out,tar || web) { return false; }
    if tar {
        if !ensure_directory(path_dir(output)) { return package_error("cannot create package directory"); }
        path_join(path_dir(output),str(".pen-build-",random_seed()),out.temp);
        if file_exists(out.temp) || !write_file_atomic(out.temp,"") { return package_error("cannot create temporary archive"); }
        if !package_files(out,dir,checkout) || !package_touch(out,out.temp) ||
           !rename_file(out.temp,output) {
            let _ = delete_file(out.temp);
            return package_error(str("cannot publish ",output));
        }
        return true;
    }
    let root = if file_exists(dir) { path_dir(dir) } else { dir };
    var stage = Staging {};
    if !staging_open(stage,root,output) { return false; }
    var host: u8[>..] = [];
    var player: u8[>..] = [];
    if web {
        // Compact exports select their player after scanning the scene.
        // Custom hosts may omit the qualification module altogether.
        if out.browser.checks || out.browser.tools || (!out.browser.compact && !out.browser.flat) {
            if !browser_host(false,"player.wasm",host,player) { return staging_finish(stage,false); }
            out.browser.checks = file_exists(str(host,"/pen_web.js"));
            if out.browser.checks != file_exists(str(host,"/pen_web_bg.wasm")) {
                let _ = staging_finish(stage,false);
                return package_error("the web host needs both pen_web.js and pen_web_bg.wasm");
            }
        }
        path_join(stage.work,"game.tar",out.temp);
        if !write_file(out.temp,"") { return staging_finish(stage,false); }
        out.index.push('[');
    } else {
        out.folder.append(stage.work);
        if !loose {
            if store.len > 0 { out.store.append(store); }
            else if checkout { path_join(dir,".pen/store",out.store); }
            if out.store.len > 0 {
                var place: u8[>..] = [];
                if !destination_path(out.store,place) || within_root(place,stage.target) || within_root(stage.target,place) {
                    let _ = staging_finish(stage,false);
                    return package_error("store and package must be separate");
                }
            }
        }
    }
    var zip = WebZip {};
    var built = package_files(out,dir,checkout);
    if built && web {
        out.index.push(']');
        if host.len == 0 && !browser_host(out.browser.compact && !out.browser.full,web_player(out.browser),host,player) {
            return staging_finish(stage,false);
        }
        if within_root(host,stage.target) {
            let _ = staging_finish(stage,false);
            return package_error("browser host and export must be separate");
        }
        if !zip_open(zip,root,stage.target,archive) { return staging_finish(stage,false); }
        built = export_site(host,stage.work,out.index,player,out.browser.checks) &&
                prepare_site(stage.work,out.written,zip);
        if !built { write_stderr("build: could not finish web export\n"); }
    }
    if built { built = package_touch(out,stage.work); }
    let published = staging_finish(stage,built);
    if zip.partial.len > 0 && (!published || !rename_file(zip.partial,zip.target)) {
        let _ = delete_file(zip.partial);
        return package_error("could not publish site ZIP");
    }
    return published;
}

fn package_launcher(out: Package&, host: const u8[:], name: const u8[:]) -> bool {
    var play: u8[>..] = [];
    if !read_file(str(host,"/play"),play) || !package_member(out,"play",play,493) {
        return package_error("cannot package player launcher");
    }
    if !package_file(out,str(host,"/kernel.sh"),"kernel.sh",false) { return false; }
    if !package_file(out,str(host,"/movie.sh"),"movie.sh",false) { return false; }
    if out.folder.len == 0 { return true; }
    let reserved: const u8[:][19] = ["access.sh","pen-access","kernel.sh","movie.sh","pen-socket","link.sh","game","pen","play","pen-window","pen-window-gpu","pen-guest",
        "module.sha256","guest.so","aot.sh","libpen-aot-callback.so","libpen-gpu-callbacks.so",
        "libwgpu_native.so","LICENSE.WGPU"];
    for item in reserved { if name == item { return true; } }
    if name == "data" || name == "player-bin" { return true; }
    return package_member(out,name,play,493);
}

// A cross package must never pick up the builder's host devices.
// Check the role, architecture and build of every sibling of the player.
fn package_arm_device(out: Package&, cli: const u8[:], role: const u8[:]) -> bool {
    var name: u8[>..] = [];
    if role == "callback" { name.append("libpen-aot-callback.so"); }
    else if role == "gpu-callbacks" { name.append("libpen-gpu-callbacks.so"); }
    else { format(name,"pen-",role); }
    let mark = str("pen-goose-",role,"-v1:");
    var device: u8[>..] = [];
    if !read_file(str(path_dir(out.runtime),"/",name),device) ||
       device.len < 64+mark.len || binary::u32le(device,0) != 0x464c457f ||
       device[4] != 2 || device[5] != 1 || binary::u16le(device,18) != 183 ||
       device[device.len-64-mark.len..device.len-64] != mark ||
       device[device.len-64..] != cli[cli.len-64..] {
        return package_error(str("missing or incompatible AArch64 ",name," beside the player"));
    }
    if role == "window-gpu" {
        // The device carries the digest of its stock or ray-query library
        // immediately before the role and source stamp.
        let end = device.len-64-mark.len;
        var wgpu: u8[>..] = [];
        if end < 64 || !read_file(str(path_dir(out.runtime),"/libwgpu_native.so"),wgpu) ||
           wgpu.len < 64 || binary::u32le(wgpu,0) != 0x464c457f ||
           wgpu[4] != 2 || wgpu[5] != 1 || binary::u16le(wgpu,18) != 183 ||
           asset_digest(wgpu)[..] != device[end-64..end] {
            return package_error("missing or incompatible AArch64 libwgpu_native.so beside the player");
        }
        if !package_member(out,"libwgpu_native.so",wgpu,420) { return false; }
    }
    return package_member(out,name,device,if ends_with(name,".so") { 420 } else { 493 });
}

fn package_cross_device(out: Package&, cli: const u8[:], target: const u8[:],
                        bin: const u8[:], filename: const u8[:], role: const u8[:]) -> bool {
    var image: u8[>..] = [];
    let path = str(path_dir(out.runtime),"/",filename);
    if !read_file(path,image) { return package_error(str("cannot read device ",path)); }
    let exe = role.len > 0;
    if filename == "SDL2" || filename == "SDL2.dll" {
        // The signed SDL2 framework contains both Mac architectures.
        let digest = if target == WINDOWS_X64 {
            "b37740a72a7a9706216df9f0134894bb7a850b356fd149398c67d874cbcfacb4"
        } else { "bc96277325b2e1dc75a13cf70f5ddcf63005d29e93f54a8b7adc7f5c3c017b91" };
        if asset_digest(image)[..] != digest { return package_error(str("unexpected SDL2 device ",path)); }
    } else if native_target(image,!exe) != target || (exe && !native_stamp(cli,image,role)) {
        return package_error(str("incompatible Goose device ",path," for ",target));
    }
    return package_member(out,str(bin,filename),image,if exe { 493 } else { 420 });
}

// Each worker's role stamp covers both the Goose sources and the ordered
// list of its linked libraries. Keep the executable and its devices together.
fn package_cross_worker(out: Package&, cli: const u8[:], target: const u8[:], bin: const u8[:],
                        role: const u8[:], files: const u8[:][:]) -> bool {
    let device = str("pen-",role,if target == WINDOWS_X64 { ".exe" } else { "" });
    let root = path_dir(out.runtime);
    var mark = str("pen-goose-",role,"-v1:",cli[cli.len-64..]);
    for file in files {
        var lib: u8[>..] = [];
        if !read_file(str(root,"/",file),lib) || native_target(lib,true) != target {
            return package_error(str("missing or incompatible ",file));
        }
        mark.append(asset_digest(lib));
        if !package_member(out,str(bin,file),lib,420) { return false; }
    }
    var worker: u8[>..] = [];
    if !read_file(str(root,"/",device),worker) || native_target(worker,false) != target ||
       !has_stamp(worker,mark) { return package_error(str("incompatible ",role," worker or libraries for ",target)); }
    return package_member(out,str(bin,device),worker,493);
}


fn package_cross_gpu(out: Package&, cli: const u8[:], target: const u8[:], bin: const u8[:]) -> bool {
    let win = target == WINDOWS_X64;
    let files: const u8[:][2] = [
        if win { "wgpu_native.dll" } else { "libwgpu_native.dylib" },
        if win { "pen-gpu-callbacks.dll" } else { "libpen-gpu-callbacks.dylib" },
    ];
    if !package_cross_worker(out,cli,target,bin,"window-gpu",files) { return false; }
    let notice = str(out.resources,"LICENSE.WGPU");
    return package_file(out,str(path_dir(out.runtime),"/LICENSE.WGPU"),notice,false);
}

fn package_cross(out: Package&, cli: const u8[:], size: i64, target: const u8[:],
                 name: const u8[:], metadata: const u8[:], wasm: const u8[:]) -> bool {
    let win = target == WINDOWS_X64;
    var bin: u8[>..] = [];
    if !win {
        let contents = str(name,".app/Contents/");
        var info: u8[>..] = [];
        if !app_info(info,name,metadata,out.bundle_id) {
            return package_error("invalid --bundle-id, use letters, digits, '-' and '.'");
        }
        if !package_member(out,str(contents,"Info.plist"),info,420) { return false; }
        format(bin,contents,"MacOS/");
        format(out.resources,contents,"Resources/");
    } else if out.bundle_id.len > 0 { return package_error("--bundle-id requires a macOS build"); }
    let desktop = out.desktop;
    if desktop || out.aot || out.network {
        var key: u8[>..] = [];
        for b in name { key.push(ascii_lower_byte(b)); }
        if (out.network && key[..] == "pen-socket") ||
           (out.aot && (key[..] == "pen-guest" || (!win && (key[..] == "module.sha256" ||
           key[..] == "libguest.dylib" || key[..] == "libpen-aot-callback.dylib")))) ||
           key[..] == "pen-window" || key[..] == "pen-window-gpu" ||
           (!win && (key[..] == "sdl2" || key[..] == "libopusfile.dylib" ||
                     key[..] == "libaccesskit.dylib" || key[..] == "libpen-access-callbacks.dylib" ||
                     key[..] == "libwgpu_native.dylib" || key[..] == "libpen-gpu-callbacks.dylib")) {
            return package_error("game name collides with a player device");
        }
    }
    if !package_player(out,cli,str(bin,name,if win { ".exe" } else { "" }),size) { return false; }
    if out.network && !package_cross_device(out,cli,target,bin,
       if win { "pen-socket.exe" } else { "pen-socket" },"socket") { return false; }
    if out.aot {
        let files: const u8[:][1] = [if win { "pen-aot-callback.dll" } else { "libpen-aot-callback.dylib" }];
        if !package_cross_worker(out,cli,target,bin,"guest",files) ||
           !package_aot(out,"",wasm,0,target,bin) { return false; }
    }
    if !desktop { return true; }
    let access: const u8[:][2] = [
        if win { "accesskit.dll" } else { "libaccesskit.dylib" },
        if win { "pen-access-callbacks.dll" } else { "libpen-access-callbacks.dylib" },
    ];
    if !package_cross_worker(out,cli,target,bin,"window",access) ||
       !package_cross_device(out,cli,target,bin,if win { "SDL2.dll" } else { "SDL2" },"") ||
       !package_cross_device(out,cli,target,bin,if win { "libopusfile-0.dll" } else { "libopusfile.dylib" },"") {
        return false;
    }
    if out.gpu && !package_cross_gpu(out,cli,target,bin) { return false; }
    let notices: const u8[:][3] = ["LICENSE.SDL2","LICENSE.OPUS","LICENSE.ACCESSKIT"];
    for file in notices {
        let source = str(path_dir(out.runtime),"/",file);
        let dest = str(out.resources,file);
        if !package_file(out,source,dest,false) { return false; }
    }
    return true;
}

fn package_files(out: Package&, dir: const u8[:], checkout: bool) -> bool {
    var wasm: u8[>..] = [];
    var assets_dir: u8[>..] = [];
    var scene: u8[>..] = [];
    var err: u8[>..] = [];
    if !resolve_game_paths(dir,wasm,assets_dir,scene,err,checkout) { return package_error(err); }
    // The optimizer uses one scratch path. Package each result before
    // starting the next invocation.
    if out.web && out.browser.tools {
        let path = str(dir,if checkout { "/.pen/runtime/devtools.wasm" } else { "/devtools.wasm" });
        var optimized: u8[>..] = [];
        if out.optimize && !ship_optimize(path,optimized) {
            return package_error("could not optimize devtools.wasm, use --no-optimize to keep the compiler output");
        }
        let tools = if optimized.len > 0 { optimized[..] } else { path[..] };
        if !package_file(out,tools,"game/.pen/runtime/devtools.wasm",false) { return false; }
    }
    var selected: u8[>..] = [];
    if out.optimize && !ship_optimize(wasm,selected) {
        return package_error("could not optimize game.wasm, use --no-optimize to keep the compiler output");
    }
    let program = if selected.len > 0 { selected[..] } else { wasm[..] };
    return write_bundle(out,dir,checkout,program,assets_dir,scene);
}

fn write_bundle(out: Package&, dir: const u8[:], checkout: bool,
                wasm: const u8[:], assets_dir: const u8[:], scene: const u8[:]) -> bool {
    var err: u8[>..] = [];
    var catalog = Catalog {};
    if !read_catalog_file(str(assets_dir,"/catalog.json"),catalog,err) { return package_error(err); }
    var adapter = StateAdapter {};
    if !read_adapter(adapter,assets_dir,false) { return false; }
    var exe: u8[>..] = [];
    arg(0,exe);
    let web = out.web;
    let gpu = out.gpu;
    let desktop = out.desktop;
    let aot = out.aot;
    let base = path_dir(assets_dir);
    let source = if file_exists(dir) { base } else { dir };
    var name: u8[>..] = [];
    var metadata: u8[>..] = [];
    var reports: u8[>..] = [];
    if !game_identity(source,checkout,name,metadata,reports) {
        return package_error("invalid game identity or reports configuration");
    }
    var cross = false;
    var arm_devices = false;
    var machine: u16 = 0;
    if !web && !out.loose {
        var cli: u8[>..] = [];
        if image_header(exe,cli) < 0 { return package_error(str("cannot read CLI ",exe)); }
        let local = native_target(cli,false);
        if local.len > 0 {
            // The portable host embeds its role before the platform signs it.
            // Get the running image's linked mark through the host import.
            var stamp: u8[>..] = [];
            if !env("PEN_CLI_MARK",stamp) { return package_error("portable CLI is missing its source mark"); }
            cli.append(stamp);
            out.native_copy = true;
        }
        if out.runtime.len == 0 {
            let selected = cross_player(out.target);
            let name = if local.len > 0 && (out.target.len == 0 || out.target[..] == local) {
                if local == WINDOWS_X64 { "player.exe" } else { "player" }
            } else if selected.len > 0 { selected }
            else if arm_target(out.target) && file_exists(str(path_dir(exe),"/aarch64/player-bin")) {
                "aarch64/player-bin"
            } else { "player-bin" };
            path_join(path_dir(exe),name,out.runtime);
        }
        var player: u8[>..] = [];
        let size = image_header(out.runtime,player);
        if size < 0 { return package_error(str("cannot read CLI or player ",out.runtime)); }
        if !player_match(cli,player,out.target) { return false; }
        let platform = native_target(player,false);
        cross = platform.len > 0;
        if cross {
            if !package_cross(out,cli,size,platform,name,metadata,wasm) { return false; }
        } else {
            if out.bundle_id.len > 0 { return package_error("--bundle-id requires a macOS build"); }
            machine = binary::u16le(player,18);
            if machine == 183 {
                if out.target[..] == "aarch64-unknown-linux-musl" && (desktop || out.network || aot) {
                    return package_error("AArch64 desktop, network and guest AOT devices require aarch64-unknown-linux-gnu");
                }
                if desktop && (!package_arm_device(out,cli,"access") ||
                               !package_arm_device(out,cli,"window")) { return false; }
                if gpu && (!package_arm_device(out,cli,"window-gpu") ||
                           !package_arm_device(out,cli,"gpu-callbacks")) { return false; }
                if out.network && !package_arm_device(out,cli,"socket") { return false; }
                if aot && (!package_arm_device(out,cli,"guest") ||
                           !package_arm_device(out,cli,"callback")) { return false; }
                arm_devices = true;
            }
            if !package_player(out,cli,"pen",size) { return false; }
        }
    }
    if !out.loose {
        let license = str(out.resources,"LICENSE-RayDenoiser");
        if !package_member(out,license,embed_file("../LICENSE-RayDenoiser"),420) { return false; }
    }
    if desktop && !cross {
        if !arm_devices && (!package_file(out,str(path_dir(exe),"/pen-access"),"pen-access",true) ||
                            !package_file(out,str(path_dir(exe),"/pen-window"),"pen-window",true)) { return false; }
        if !package_file(out,str(path_dir(exe),"/access.sh"),"access.sh",false) { return false; }
        if gpu {
            if !arm_devices && (!package_file(out,str(path_dir(exe),"/pen-window-gpu"),"pen-window-gpu",true) ||
               !package_file(out,str(path_dir(exe),"/libpen-gpu-callbacks.so"),"libpen-gpu-callbacks.so",false) ||
               !package_file(out,str(path_dir(exe),"/libwgpu_native.so"),"libwgpu_native.so",false)) { return false; }
            if !package_file(out,str(path_dir(exe),"/LICENSE.WGPU"),"LICENSE.WGPU",false) { return false; }
        }
    }
    if out.network && !cross {
        if !arm_devices && !package_file(out,str(path_dir(exe),"/pen-socket"),"pen-socket",true) { return false; }
        if !package_file(out,str(path_dir(exe),"/link.sh"),"link.sh",false) { return false; }
    }
    if aot && !cross && !package_aot(out,path_dir(exe),wasm,machine) { return false; }
    if !aot && !package_file(out,wasm,"game/game.wasm",false) { return false; }

    if !web && !out.loose && !cross && (desktop || aot || out.network || arm_devices || reports.len > 0 || out.folder.len > 0) &&
       !package_launcher(out,path_dir(exe),name) { return false; }
    if out.deadlines {
        var marked = str("{\"worker_deadlines\":true");
        var reader = json::reader(metadata);
        json::each_member(reader) {
            let start = reader.pos;
            json::skip(reader);
            if it != "worker_deadlines" {
                marked.push(',');
                json::format_string(marked,it);
                marked.push(':');
                marked.append(metadata[start..reader.pos]);
            }
        }
        marked.append("}\n");
        metadata.clear();
        metadata.append(marked);
    }
    if !package_member(out,"game/game.json",metadata,420) { return false; }
    if reports.len > 0 && !package_member(out,"game/reports.json",reports,420) { return false; }
    let presets = str(base,"/presets.json");
    if file_exists(presets) && !package_file(out,presets,"game/presets.json",false) { return false; }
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
    var hints: u8[>..] = [];
    var needs = SceneNeeds {};
    let scanned = scene_probe(wasm,scene,catalog,needs,err);
    if scanned { scene_json(assets_dir,catalog,needs,hints); }
    // A catalog can contain unused meshes. Select WebGPU for full
    // exports when the opening frames actually need a scene pass.
    if web && scanned && needs.scene && !out.browser.compact && !out.browser.flat { out.gpu = true; }
    if web && out.gpu && !package_member(out,"webgpu","1",420) { return false; }
    if web && out.gpu && !out.browser.full {
        if out.browser.flat && needs.scene {
            return package_error("opening frames require scene rendering, use --web-features web-3d");
        }
        if out.browser.compact && scanned && !needs.scene && catalog.meshes.len == 0 && !file_exists(scene) {
            out.browser.flat = true;
        }
    }
    if !scanned {
        if checkout { return package_error(str("cannot inspect starting scene ",err)); }
        // External bundles may need live events before their first frame.
        write_stderr(str("build: skipping prefetch hints for this bundle (",err,")\n"));
    }
    if !package_assets(out,assets_dir,wasm) { return false; }
    if web && !file_exists(str(assets_dir,"/saved.json")) &&
       !package_member(out,"game/assets/saved.json","{\"format\":\"opaque\"}\n",420) { return false; }
    if scanned && !package_member(out,"game/assets/scenes.json",hints,420) { return false; }
    if out.folder.len > 0 {
        return out.loose || record_package(out.folder,name,out.store,out.entries,out.entry_pool,out.native_copy);
    }
    out.bytes.resize(out.bytes.len+1024,0);
    return package_flush(out);
}

// Export the browser filesystem index and the selected player.
fn export_site(host: const u8[:], dest: const u8[:], index: const u8[:], player: const u8[:], checks: bool) -> bool {
    write_stderr(str("build: browser host ",player,"\n"));
    var files: u8[>..] = [];
    if !list_dir(host,files) { return package_error(str("cannot list browser host ",host)); }
    if !write_file_atomic(str(dest,"/files.json"),index) { return package_error("cannot write game index"); }
    var start: i64 = 0;
    for i in files.len+1 {
        if i < files.len && files[i] != '\n' { continue; }
        let name = files[start..i];
        start = i+1;
        if name == "pen_web.js" || name == "pen_web_bg.wasm" {
            if !checks { continue; }
        } else if name != "index.html" && name != "LICENSE" && name != player && !ends_with(name,".js") { continue; }
        var bytes: u8[>..] = [];
        let target = if name == player { "player.wasm" } else { name };
        if !read_file(str(host,"/",name),bytes) { return package_error(str("cannot read ",name)); }
        if name == "index.html" {
            var page: u8[>..] = [];
            format_replaced(page,bytes,"<html lang=\"en\">","<html lang=\"en\" data-export>");
            bytes.clear();
            bytes.append(page);
        }
        if !write_file_atomic(str(dest,"/",target),bytes) {
            return package_error(str("cannot export ",name));
        }
    }
    return true;
}
