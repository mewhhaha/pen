// The native loader accepts a single job at a time. Its private heap has
// no pointers into the host or the device. Only byte blocks cross queues.
import std;
import os;
import binary;
import gpu_wire;
import asset_data;
import texture;
import png;
import jpeg;
import geometry;
import mesh_transfer;
import mesh_pack;
import mesh_runtime;

// Fixed-size blocks keep queue encoding proportional to the block
// count. Only the last block can have padding.
const LOAD_BLOCK: i64 = 8192;
const LOADER_BUDGET: i64 = 64*1024*1024;
struct LoadBlock {
    bytes: u8[LOAD_BLOCK] = [0;LOAD_BLOCK],
}

fn load_blocks(out: LoadBlock[>..]&, src: const u8[:]) {
    var at: i64 = 0;
    while at < src.len {
        let n = min(src.len-at,LOAD_BLOCK);
        let i = out.len;
        out.push(LoadBlock {});
        copy_from(out[i].bytes[..n],src[at..at+n]);
        at += n;
    }
}

struct LoadJob {
    mesh: bool = false,
    size: i64 = 0,
    data: LoadBlock[>..] = [],
}

struct LoadedAsset {
    tex: TextureInfo = TextureInfo {},
    size: i64 = 0,
    data: LoadBlock[>..] = [],
}

struct Prepared {
    mesh: bool = false,
    start: i64 = 0,
    decoded: i64 = 0,
    end: i64 = 0,
    tex: TextureInfo = TextureInfo {},
}

struct AssetLoader {
    worker: i64 = 0,
    started: bool = false,
    pending: bool = false,
    filled: i64 = 0,
    hits: i64 = 0,
    cache: Prepared[G_PRELOAD_LIMIT] = [Prepared {};G_PRELOAD_LIMIT],
    bytes: u8[>..] = [],
}

fn decode_mesh(raw: const u8[:], out: u8[>..]&, prepare: bool) -> bool {
    var pool = AssetStore {};
    reset_geometry(pool,1);
    if !read_mesh(raw,pool,0) { return false; }
    var rec = pool.meshes[0];
    // A flat pass uses the same leaves when a hierarchy is present.
    // Avoid speculative simplification of oversized or animated meshes.
    if prepare && rec.joints < 0 && rec.targets == 0 && rec.instance_count == 0 &&
       rec.idx_count >= 384 && rec.idx_count <= 100000 && rec.clusters[0].count == 0 {
        let dag = rec.idx_count >= 768*3;
        var blocks: u8[>..] = [];
        mesh_bake(pool.positions,pool.indices[..rec.idx_count],0,dag,blocks);
        if load_cluster_block(rec,blocks,pool.clusters) {
            rec.tried_flat = true;
            rec.tried_dag = dag;
            pool.meshes[0] = rec;
        }
    }
    mesh_payload(pool,out);
    return out.len <= G_CHUNK;
}

// Only decode bounded images. GPU-specific compressed formats and
// procedural textures stay on the ordinary path.
fn preload_image(raw: const u8[:]) -> bool {
    if raw.len < 24 { return false; }
    if is_jpeg(raw) {
        var scratch: u8[>..] = [];
        let w,h,ok = jpeg_decode(raw,scratch,4194304,true);
        return ok;
    }
    var w: i64 = 0;
    var h: i64 = 0;
    if png_read_be32(raw,0) == 0x89504e47 && png_read_be32(raw,12) == 0x49484452 {
        w = png_read_be32(raw,16) as i64;
        h = png_read_be32(raw,20) as i64;
    } else if raw[..4] == "GTEX" && raw[4] == 2 {
        w = binary::u32le(raw,8) as i64;
        h = binary::u32le(raw,12) as i64;
    }
    return w > 0 && w <= 16384 && h > 0 && h <= 16384 && w*h <= 4194304;
}

thread_fn load_worker() {
    while true {
        let job = qget<LoadJob>();
        if job.size == 0 { return; }
        let raw = bytes_of(job.data[..])[..job.size];
        var out: u8[>..] = [];
        var result = LoadedAsset {};
        if job.mesh {
            if !decode_mesh(raw,out,true) { out.clear(); }
        } else if preload_image(raw) {
            result.tex = load_texture(raw,out,0);
            if result.tex.levels == 0 { out.clear(); }
        }
        result.size = out.len;
        load_blocks(result.data,out);
        qput(result);
    }
}

fn collect_asset(loader: AssetLoader&) {
    if !loader.pending { return; }
    let result,ok = qpoll<LoadedAsset>();
    if !ok { return; }
    loader.pending = false;
    let i = loader.filled;
    if result.size <= 0 || loader.bytes.len+result.size > LOADER_BUDGET {
        loader.bytes.resize(loader.cache[i].start,0);
        return;
    }
    loader.bytes.append(bytes_of(result.data[..])[..result.size]);
    loader.cache[i].end = loader.bytes.len;
    loader.cache[i].tex = result.tex;
    loader.filled += 1;
}

fn start_load(loader: AssetLoader&, input: const u8[:], mesh: bool) -> u32 {
    collect_asset(loader);
    if loader.pending { return 0; }
    if loader.filled == loader.cache.len || loader.bytes.len+input.len >= LOADER_BUDGET { return 2; }
    if input.len < G_PRELOAD_MIN || lookup_asset(loader,input,mesh) >= 0 { return 1; }
    if !loader.started {
        loader.worker = thread_spawn(load_worker);
        loader.started = true;
    }
    var job = LoadJob { mesh: mesh, size: input.len };
    load_blocks(job.data,input);
    let at = loader.bytes.len;
    loader.bytes.append(input);
    loader.cache[loader.filled] = Prepared { mesh:mesh, start:at, decoded:loader.bytes.len };
    loader.pending = true;
    qput(job);
    return 0;
}

fn lookup_asset(loader: const AssetLoader&, raw: const u8[:], mesh: bool) -> i64 {
    for i in loader.filled {
        let entry .= loader.cache[i];
        if entry.mesh == mesh && entry.decoded-entry.start == raw.len &&
           loader.bytes[entry.start..entry.decoded] == raw {
            return i;
        }
    }
    return -1;
}

fn prepared_asset(loader: AssetLoader&, raw: const u8[:], mesh: bool) -> i64 {
    collect_asset(loader);
    let i = lookup_asset(loader,raw,mesh);
    if i >= 0 { loader.hits += 1; }
    return i;
}

fn stop_loader(loader: AssetLoader&) {
    if !loader.started { return; }
    if loader.pending { let _ = qget<LoadedAsset>(); }
    qput(LoadJob {});
    thread_wait(loader.worker);
    loader.started = false;
    loader.pending = false;
    var log: u8[>..] = [];
    if env("PEN_FRAME_TIMES",log) {
        write_stderr(str("asset prefetch hits ",loader.hits," prepared ",loader.filled," bytes ",loader.bytes.len,"\n"));
    }
}
