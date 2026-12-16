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

// Later frames speculate on a single image. Reserve procedural recipes
// for the materials actually referenced by the opening scene.
fn preload_image(raw: const u8[:]) -> bool {
    if raw.len >= 5 && raw[..4] == "GTEX" && raw[4] != 2 { return false; }
    return opening_space(raw) != 0;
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

// Opening images use independent copied jobs. Match the bytes again before
// consuming an answer, even during startup, because an editor may save a
// new version of the same file while the GPU is opening.
struct OpeningJob {
    id: i64 = 0,
    size: i64 = 0,
    data: LoadBlock[>..] = [],
}

struct OpeningImage {
    id: i64 = 0,
    size: i64 = 0,
    tex: TextureInfo = TextureInfo {},
    data: LoadBlock[>..] = [],
}

struct OpeningEntry {
    start: i64 = 0,
    end: i64 = 0,
    bytes: i64 = 0,
    available: bool = false,
    tex: TextureInfo = TextureInfo {},
    pixels: i64 = 0,
}

struct OpeningBatch {
    workers: i64[3] = [0;3],
    count: i64 = 0,
    pending: i64 = 0,
    total: i64 = 0,
    hits: i64 = 0,
    jobs: OpeningEntry[G_OPEN_LIMIT] = [OpeningEntry {};G_OPEN_LIMIT],
    filled: i64 = 0,
    input_bytes: i64 = 0,
    raw: u8[>..] = [],
}

thread_fn opening_worker() {
    while true {
        let job = qget<OpeningJob>();
        if job.size == 0 { return; }
        let raw = bytes_of(job.data[..])[..job.size];
        var out: u8[>..] = [];
        var result = OpeningImage {id:job.id};
        result.tex = load_texture(raw,out,0);
        result.size = out.len;
        load_blocks(result.data,out);
        qput(result);
    }
}

// Limit both the number of requests and their total decoded storage.
// KTX2 has device-dependent variants. Keep it on the ordinary path.
fn opening_space(raw: const u8[:]) -> i64 {
    if raw.len < 24 { return 0; }
    var w: i64 = 0;
    var h: i64 = 0;
    if png_read_be32(raw,0) == 0x89504e47 && png_read_be32(raw,12) == 0x49484452 {
        w = png_read_be32(raw,16) as i64;
        h = png_read_be32(raw,20) as i64;
    } else if raw[..4] == "GTEX" {
        w = binary::u32le(raw,8) as i64;
        h = binary::u32le(raw,12) as i64;
    } else if is_jpeg(raw) {
        var scratch: u8[>..] = [];
        let width,height,ok = jpeg_decode(raw,scratch,4194304,true);
        if !ok { return 0; }
        w = width;
        h = height;
    }
    if w < 1 || h < 1 || w > 16384 || h > 16384 || w*h > 4194304 { return 0; }
    if raw[..4] == "GTEX" {
        if raw[4] != 2 && raw[4] != 3 { return 0; }
        if raw[7] > 1 { return w*h*8; }
    }
    return w*h*4;
}

fn opening_find(batch: const OpeningBatch&, raw: const u8[:]) -> i64 {
    for entry,i in batch.jobs[..batch.filled] {
        if entry.end-entry.start == raw.len && batch.raw[entry.start..entry.end] == raw { return i; }
    }
    return -1;
}

fn opening_submit(batch: OpeningBatch&, raw: const u8[:]) {
    if batch.filled >= batch.jobs.len || raw.len < G_PRELOAD_MIN ||
       batch.input_bytes+raw.len > G_OPEN_BYTES || opening_find(batch,raw) >= 0 { return; }
    let bytes = opening_space(raw);
    if bytes == 0 || batch.total+bytes > LOADER_BUDGET { return; }
    if batch.count < min(batch.workers.len,hardware_threads()-1) {
        batch.workers[batch.count] = thread_spawn(opening_worker);
        batch.count += 1;
    }
    if batch.count == 0 { return; }
    var job = OpeningJob {id:batch.filled,size:raw.len};
    load_blocks(job.data,raw);
    batch.jobs[batch.filled] = OpeningEntry {start:batch.raw.len,end:batch.raw.len+raw.len};
    batch.filled += 1;
    batch.input_bytes += raw.len;
    batch.raw.append(raw);
    batch.pending += 1;
    batch.total += bytes;
    qput(job);
}

fn opening_take(batch: OpeningBatch&, raw: const u8[:], tex: TextureInfo&, pixels: u8[>..]&) -> bool {
    let id = opening_find(batch,raw);
    if id < 0 { return false; }
    while !batch.jobs[id].available {
        let result = qget<OpeningImage>();
        batch.pending -= 1;
        var job = batch.jobs[result.id];
        job.available = true;
        job.tex = result.tex;
        job.pixels = batch.raw.len;
        job.bytes = result.size;
        batch.raw.append(bytes_of(result.data[..])[..result.size]);
        batch.jobs[result.id] = job;
    }
    let job = batch.jobs[id];
    tex = job.tex;
    pixels.append(batch.raw[job.pixels..job.pixels+job.bytes]);
    batch.hits += 1;
    return true;
}

fn opening_stop(batch: OpeningBatch&) {
    if batch.count == 0 { return; }
    while batch.pending != 0 {
        let _ = qget<OpeningImage>();
        batch.pending -= 1;
    }
    for i in batch.count { qput(OpeningJob {}); }
    for i in batch.count { thread_wait(batch.workers[i]); }
    var log: u8[>..] = [];
    if env("PEN_FRAME_TIMES",log) {
        write_stderr(str("opening images ",batch.hits," hits from ",batch.filled," bytes ",batch.total," workers ",batch.count,"\n"));
    }
    batch = OpeningBatch {};
}
