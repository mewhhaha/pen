// A launch remembers large assets first needed after the opening scene.
// Indexes only influence preparation order. The frame still opens the
// current file itself, and the device compares its bytes before reuse.
import os;
import std;
import binary;
import sha256;
import text_util;
import protocol;
import asset_data;
import asset_cache;
import assets;
import recipe_wire;
import gpu_wire;
import window_wire;

const IMAGE_HINT: u32 = 0x80000000;

struct Preload {
    initialized: bool = false,
    active: bool = false,
    busy: bool = false,
    dirty: bool = false,
    key: Sha256Digest = Sha256Digest { bytes:[0;32] },
    entries: u32[G_PRELOAD_LIMIT] = [0;G_PRELOAD_LIMIT],
    count: i64 = 0,
    cursor: i64 = 0,
    // New discoveries are for the next launch only.
    previous: i64 = 0,
}

fn remember_load(p: Preload&, key: u32) {
    if !p.active || p.count == G_PRELOAD_LIMIT { return; }
    for value in p.entries[..p.count] { if value == key { return; } }
    p.entries[p.count] = key;
    p.count += 1;
    p.dirty = true;
}

fn preload_path(p: const Preload&, path: u8[>..]&, create: bool) -> bool {
    if !platform_cache_root(path) { return false; }
    path.append("/assets/preload-v1");
    if create && !ensure_directory(path) { return false; }
    path.push('/');
    append_sha256_hex(path,p.key);
    return true;
}

fn start_preload(p: Preload&, cat: const Catalog&, assets: const AssetStore&) {
    p = Preload { initialized:true };
    var mode: u8[>..] = [];
    if env("PEN_ASSET_PREFETCH",mode) && mode == "0" { return; }
    var data: u8[>..] = [];
    for span in cat.meshes {
        binary::write_u32le(data,span.len as u32);
        data.append(catalog_str(cat,span));
    }
    binary::write_u32le(data,0xffffffff);
    for span in assets.dependencies {
        binary::write_u32le(data,span.len as u32);
        data.append(assets.dependency_names[span.start..span.start+span.len]);
    }
    p.key = sha256_bytes(data);
    var path: u8[>..] = [];
    if !preload_path(p,path,false) { return; }
    p.active = true;
    var hints: u8[>..] = [];
    let n = read_file(path,0,G_PRELOAD_LIMIT*4+1,hints);
    if n > 0 && n%4 == 0 {
        for i in n/4 {
            let key = binary::u32le(hints,4*i);
            let count = if (key&IMAGE_HINT) == 0 { cat.meshes.len } else { assets.dependencies.len };
            if ((key & ~IMAGE_HINT) as i64) < count { remember_load(p,key); }
        }
        p.previous = p.count;
    }
    p.dirty = false;
}

fn save_preload(p: Preload&) {
    if !p.dirty { return; }
    p.dirty = false;
    var path: u8[>..] = [];
    if !preload_path(p,path,true) { return; }
    var data: u8[>..] = [];
    for key in p.entries[..p.count] { binary::write_u32le(data,key); }
    let _ = write_file_atomic(path,data);
}

// At most one file read per picture. An empty request checks whether
// the worker has finished its bounded job, without waiting for it.
fn advance_preload(p: Preload&, cat: const Catalog&, assets: const AssetStore&, dir: const u8[:]) -> bool {
    if !p.busy && p.cursor == p.previous { return true; }
    var op = G_PREPARE_IMAGE;
    var raw: u8[>..] = [];
    if !p.busy {
        let key = p.entries[p.cursor];
        p.cursor += 1;
        let i = (key & ~IMAGE_HINT) as i64;
        var path: u8[>..] = [];
        if (key & IMAGE_HINT) != 0 {
            if i >= assets.dependencies.len { return true; }
            let span = assets.dependencies[i];
            let name = assets.dependency_names[span.start..span.start+span.len];
            if !safe_relative(name) { return true; }
            path_join(dir,name,path);
        } else {
            if i >= cat.meshes.len || i >= assets.meshes.len || assets.meshes[i].attempted { return true; }
            let name = catalog_str(cat,cat.meshes[i]);
            if !safe_relative(name) { return true; }
            path_join(dir,name,path);
            op = G_PREPARE_MESH;
        }
        let n = read_file(path,0,G_CHUNK+1,raw);
        if n < G_PRELOAD_MIN || n > G_CHUNK { return true; }
    }
    send_word(WINDOW_GPU);
    send_asset(op,raw);
    var reply: u8[>..] = [];
    if !read_exact(reply,4) { return false; }
    let state = binary::u32le(reply,0);
    p.busy = state == 0;
    if state == 2 { p.cursor = p.previous; }
    return state <= 2;
}
