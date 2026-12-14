import std;
import os;
import binary;
import math_ext;
import protocol;
import text_util;
import packets;
import wasm_dec;
import wasm_vm;

// =========================================================================
// `#kernel` Worker Host (`service::KERNEL` code 15, matching pen_runtime::kernels)
// =========================================================================

const KERNEL_REPLY_CTL: f32 = 1.0;
const KERNEL_REPLY_BATCH_ERR: f32 = 2.0;
const KERNEL_REPLY_BATCH_OK: f32 = 3.0;

const KERR_NONE: u32 = 0;
const KERR_UNKNOWN_OP: u32 = 1;
const KERR_UNKNOWN_KERNEL: u32 = 2;
const KERR_STALE_EPOCH: u32 = 3;
const KERR_INVALID_REQUEST: u32 = 4;
const KERR_UPLOAD_SEQUENCE: u32 = 5;
const KERR_UPLOAD_TOO_LARGE: u32 = 6;
const KERR_HASH_MISMATCH: u32 = 7;
const KERR_BINDING_MISMATCH: u32 = 8;
const KERR_CTX_EVICTED: u32 = 9;
const KERR_CTX_MISSING: u32 = 10;
const KERR_EXECUTION_FAILED: u32 = 11;
const KERR_OUTPUT_TOO_LARGE: u32 = 12;
const KERR_NONFINITE_OUTPUT: u32 = 13;
const KERR_TIMEOUT: u32 = 14;
const KERR_EVENT_BUDGET: u32 = 15;
const KERR_UNAVAILABLE: u32 = 16;

const MAX_AGGREGATE_UPLOAD_BYTES: i64 = 4 * 1024 * 1024;
const MAX_LRU_ENTRIES_PER_KERNEL: i64 = 2;
const MAX_LRU_TOTAL_BYTES: i64 = 4 * 1024 * 1024;
const MAX_KERNEL_REPLY_EVENTS: i64 = 65536;
const KERNEL_CAP_EVENTS: i64 = 3;

fn k_pack_u32_lo(v: u32) -> f32 { return (v & 0xffff) as f32; }
fn k_pack_u32_hi(v: u32) -> f32 { return ((v >> 16) & 0xffff) as f32; }

fn k_unpack_u32(lo: f32, hi: f32) -> u32, bool {
    let a, ok0 = whole_nonneg(lo);
    let b, ok1 = whole_nonneg(hi);
    if !ok0 || !ok1 || a > 0xffff || b > 0xffff { return 0, false; }
    return (a as! u32) | ((b as! u32) << 16), true;
}

fn k_unpack_u64(vals: const f32[:], off: i64) -> u64, bool {
    if off + 4 > vals.len { return 0, false; }
    var out: u64 = 0;
    for i in 4 {
        let p, ok = whole_nonneg(vals[off + i]);
        if !ok || p > 0xffff { return 0, false; }
        out |= (p as! u64) << ((i * 16) as! u64);
    }
    return out, true;
}

fn k_push_u64(out: f32[>..]&, v: u64) {
    out.push((v & 0xffff) as f32);
    out.push(((v >> 16) & 0xffff) as f32);
    out.push(((v >> 32) & 0xffff) as f32);
    out.push(((v >> 48) & 0xffff) as f32);
}

fn k_fnv1a64_words(words: const u32[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for w in words {
        let b0 = (w & 0xff) as u64;
        let b1 = ((w >> 8) & 0xff) as u64;
        let b2 = ((w >> 16) & 0xff) as u64;
        let b3 = ((w >> 24) & 0xff) as u64;
        h = (h ^ b0) * 0x00000100000001b3;
        h = (h ^ b1) * 0x00000100000001b3;
        h = (h ^ b2) * 0x00000100000001b3;
        h = (h ^ b3) * 0x00000100000001b3;
    }
    return h;
}

struct KernelActiveUpload {
    kernel_id: u32,
    host_epoch: u64,
    upload_seq: u32,
    binding_hash: u64,
    geom_hash: u64,
    total_chunks: u32,
    total_words: i64,
    next_chunk: u32,
    words_start: i64,
    words_len: i64,
}

struct KernelLruEntry {
    kernel_id: u32,
    binding_hash: u64,
    geom_hash: u64,
    revision: u64,
    commit_epoch: u64,
    commit_seq: u32,
    commit_words: i64,
    last_used_tick: u64,
    words_start: i64,
    words_len: i64,
}

struct KernelReplyMeta {
    request_id: u32,
    status: i64,
    kernel_id: u32,
    is_batch_ok: bool,
    vals_start: i64,
    vals_len: i64,
}

root struct KernelHost {
    enabled: bool = false,
    worker_count: i64 = 1,
    pool: u8[>..] = [],
    pool_ready: bool = false,
    module_id: u64 = 0,
    next_job: u64 = 0,
    pending: PendingKernel[>..] = [],
    transport_budget: i64 = 2097152,
    host_epoch: u64 = 1,
    pending_cap: bool = false,
    last_seq_kid: u32[>..] = [],
    last_seq_val: u32[>..] = [],
    uploads: KernelActiveUpload[>..] = [],
    upload_words: u32[>..] = [],
    lru: KernelLruEntry[>..] = [],
    lru_words: u32[>..] = [],
    next_revision: u64 = 1,
    lru_clock: u64 = 0,
    ready: KernelReplyMeta[>..] = [],
    ready_vals: f32[>..] = [],
    // Isolated worker VM tracking
    worker_ready: bool = false,
    batch_budget_ns: i64 = 0,
    alloc_func: i64 = -1,
    reset_func: i64 = -1,
    finish_func: i64 = -1,
    installed_kid: i64 = -1,
    installed_rev: u64 = 0,
}

fn kernel_init(kh: KernelHost&, m: const WasmModule&, checking: bool = false) {
    kh.enabled = false;
    kh.pending_cap = false;
    kh.worker_ready = false;
    kh.pool_ready = false;
    kh.installed_kid = -1;
    kh.installed_rev = 0;
    if m.kernels.len == 0 { return; }
    var ev: u8[>..] = [];
    if !checking && env("PEN_KERNELS", ev) && (str_eq(ev, "0") || str_eq(ev, "false")) {
        return;
    }
    kh.enabled = true;
    kh.worker_count = 1;
    kh.transport_budget = m.transport_budget as i64;
    kh.lru.clear();
    kh.lru_words.clear();
    kh.pending_cap = true;
    kh.alloc_func = mod_find_export(m, "squid:allocate", 0);
    if kh.alloc_func < 0 { kh.alloc_func = mod_find_export(m, "pen:allocate", 0); }
    kh.reset_func = mod_find_export(m, "squid:reset", 0);
    kh.finish_func = mod_find_export(m, "squid:finish_invocation", 0);
}

fn kernel_fence(kh: KernelHost&) {
    if !kh.enabled { return; }
    // Queued workers that have not opened their snapshot can skip it.
    // A worker already running can finish, but its epoch is retired.
    for batch in kh.pending {
        if batch.epoch == kh.host_epoch { let _ = delete_file(str(kh.pool,"/",batch.seq,".job")); }
    }
    kh.host_epoch += 1;
    if kh.host_epoch == 0 { kh.host_epoch = 1; }
    kh.last_seq_kid.clear();
    kh.last_seq_val.clear();
    kh.uploads.clear();
    kh.upload_words.clear();
    kh.ready.clear();
    kh.ready_vals.clear();
    kh.pending_cap = true;
}

fn kh_push_ctl(kh: KernelHost&, req_id: u32, status: i64, err_code: u32) {
    let vs = kh.ready_vals.len;
    kh.ready_vals.push(KERNEL_REPLY_CTL);
    kh.ready_vals.push(err_code as f32);
    kh.ready_vals.push(0.0);
    kh.ready.push(KernelReplyMeta {
        request_id: req_id, status: status, kernel_id: 0,
        is_batch_ok: false, vals_start: vs, vals_len: 3,
    });
}

fn kh_push_batch_err(kh: KernelHost&, req_id: u32, status: i64, err_code: u32, kid: u32) {
    let vs = kh.ready_vals.len;
    kh.ready_vals.push(KERNEL_REPLY_BATCH_ERR);
    kh.ready_vals.push(err_code as f32);
    kh.ready_vals.push(kid as f32);
    kh.ready.push(KernelReplyMeta {
        request_id: req_id, status: status, kernel_id: kid,
        is_batch_ok: false, vals_start: vs, vals_len: 3,
    });
}

fn kh_push_batch_ok(
    kh: KernelHost&,
    req_id: u32,
    kid: u32,
    binding_hash: u64,
    geom_hash: u64,
    item_count: u32,
    outputs: const f32[:],
) {
    let vs = kh.ready_vals.len;
    kh.ready_vals.push(KERNEL_REPLY_BATCH_OK);
    kh.ready_vals.push(k_pack_u32_lo(kid));
    kh.ready_vals.push(k_pack_u32_hi(kid));
    k_push_u64(kh.ready_vals, binding_hash);
    k_push_u64(kh.ready_vals, geom_hash);
    kh.ready_vals.push(k_pack_u32_lo(item_count));
    kh.ready_vals.push(k_pack_u32_hi(item_count));
    for v in outputs { kh.ready_vals.push(v); }
    kh.ready.push(KernelReplyMeta {
        request_id: req_id, status: SERVICE_STATUS_OK, kernel_id: kid,
        is_batch_ok: true, vals_start: vs, vals_len: kh.ready_vals.len - vs,
    });
}

fn kh_encode_scalar(tag: u8, lane: f32) -> u32, u32 {
    if tag == VTYPE_F32 {
        if !is_finite_f32(lane) { return 0, KERR_INVALID_REQUEST; }
        return binary::bits_of_f32(lane), KERR_NONE;
    }
    if tag == VTYPE_U32 {
        let w, ok = whole_nonneg(lane);
        if !ok { return 0, KERR_INVALID_REQUEST; }
        return w as! u32, KERR_NONE;
    }
    if tag == VTYPE_BOOL {
        let w, ok = whole_nonneg(lane);
        if !ok || w > 1 { return 0, KERR_INVALID_REQUEST; }
        return w as! u32, KERR_NONE;
    }
    return 0, KERR_INVALID_REQUEST;
}

fn kh_decode_ctx_chunk(
    m: const WasmModule&,
    sc: WasmWireSchema,
    offset: i64,
    chunk: const f32[:],
    out: u32[>..]&,
) -> u32 {
    if sc.kind == WIRE_VAR_F32 {
        for v in chunk {
            if !is_finite_f32(v) { return KERR_INVALID_REQUEST; }
            out.push(binary::bits_of_f32(v));
        }
        return KERR_NONE;
    }
    if sc.kind == WIRE_VAR_U32 {
        for v in chunk {
            let w, ok = whole_nonneg(v);
            if !ok { return KERR_INVALID_REQUEST; }
            out.push(w as! u32);
        }
        return KERR_NONE;
    }
    if sc.kind == WIRE_FLAT_FIXED {
        for i in chunk.len {
            let ti = offset + i;
            if ti < 0 || ti >= sc.word_tags_len { return KERR_INVALID_REQUEST; }
            let tag = m.kernel_word_tags[sc.word_tags_start + ti];
            let w, ec = kh_encode_scalar(tag, chunk[i]);
            if ec != KERR_NONE { return ec; }
            out.push(w);
        }
        return KERR_NONE;
    }
    if chunk.len == 0 { return KERR_NONE; }
    return KERR_INVALID_REQUEST;
}

fn kh_decode_items(
    m: const WasmModule&,
    sc: WasmWireSchema,
    item_count: i64,
    lanes: const f32[:],
    out: u32[>..]&,
) -> u32 {
    out.clear();
    let stride = sc.stride as i64;
    if sc.kind != WIRE_FLAT_FIXED || stride <= 0 || sc.word_tags_len != stride {
        return KERR_INVALID_REQUEST;
    }
    if lanes.len != item_count * stride { return KERR_INVALID_REQUEST; }
    for it in item_count {
        let base = it * stride;
        for k in stride {
            let tag = m.kernel_word_tags[sc.word_tags_start + k];
            let w, ec = kh_encode_scalar(tag, lanes[base + k]);
            if ec != KERR_NONE { return ec; }
            out.push(w);
        }
    }
    return KERR_NONE;
}

fn kh_encode_outputs(
    m: const WasmModule&,
    sc: WasmWireSchema,
    item_count: i64,
    raw: const u32[:],
    out: f32[>..]&,
) -> u32 {
    out.clear();
    if sc.kind == WIRE_VAR_F32 {
        var pos: i64 = 0;
        for _ in item_count {
            if pos >= raw.len { return KERR_EXECUTION_FAILED; }
            let ln = raw[pos] as i64;
            pos += 1;
            if ln < 0 || ln > 16777215 || pos + ln > raw.len { return KERR_EXECUTION_FAILED; }
            out.push(ln as f32);
            for k in ln {
                let f = binary::f32_of_bits(raw[pos + k]);
                if !is_finite_f32(f) { return KERR_NONFINITE_OUTPUT; }
                out.push(f);
            }
            pos += ln;
        }
        if pos != raw.len { return KERR_EXECUTION_FAILED; }
        if 13 + out.len > MAX_SERVICE_DATA { return KERR_OUTPUT_TOO_LARGE; }
        return KERR_NONE;
    }
    if sc.kind == WIRE_VAR_U32 {
        var pos: i64 = 0;
        for _ in item_count {
            if pos >= raw.len { return KERR_EXECUTION_FAILED; }
            let ln = raw[pos] as i64;
            pos += 1;
            if ln < 0 || ln > 16777215 || pos + ln > raw.len { return KERR_EXECUTION_FAILED; }
            out.push(ln as f32);
            for k in ln {
                let w = raw[pos + k];
                if w > 16777215 { return KERR_OUTPUT_TOO_LARGE; }
                out.push(w as f32);
            }
            pos += ln;
        }
        if pos != raw.len { return KERR_EXECUTION_FAILED; }
        if 13 + out.len > MAX_SERVICE_DATA { return KERR_OUTPUT_TOO_LARGE; }
        return KERR_NONE;
    }
    if sc.kind == WIRE_FLAT_FIXED {
        let stride = sc.stride as i64;
        if stride <= 0 || sc.word_tags_len != stride || raw.len != item_count * stride {
            return KERR_EXECUTION_FAILED;
        }
        if 13 + raw.len > MAX_SERVICE_DATA { return KERR_OUTPUT_TOO_LARGE; }
        for it in item_count {
            let base = it * stride;
            for k in stride {
                let tag = m.kernel_word_tags[sc.word_tags_start + k];
                let w = raw[base + k];
                if tag == VTYPE_F32 {
                    let f = binary::f32_of_bits(w);
                    if !is_finite_f32(f) { return KERR_NONFINITE_OUTPUT; }
                    out.push(f);
                } else if tag == VTYPE_U32 || tag == VTYPE_BOOL {
                    if w > 16777215 { return KERR_OUTPUT_TOO_LARGE; }
                    out.push(w as f32);
                } else {
                    return KERR_EXECUTION_FAILED;
                }
            }
        }
        return KERR_NONE;
    }
    return KERR_NONE;
}

fn kh_write_u32_packet(
    vm: WasmVm&,
    m: const WasmModule&,
    alloc_func: i64,
    words: const u32[:],
) -> u64, bool {
    let total_bytes = ((words.len + 1) * 4) as! u64;
    let args: u64[1] = [total_bytes];
    var res: u64[>..] = [];
    let st = vm_call_nested(vm, m, alloc_func, args, res);
    if st != VM_DONE || res.len < 1 { return 0, false; }
    let ptr_u = res[0] & 0xffff_ffff;
    let addr = ptr_u as i64;
    if addr < 0 || (addr & 3) != 0 || addr + (total_bytes as i64) > vm.mem.len { return 0, false; }
    mem_w32(vm.mem, addr, words.len as! u32);
    var off = addr + 4;
    for w in words {
        mem_w32(vm.mem, off, w);
        off += 4;
    }
    return ptr_u, true;
}

fn kh_read_u32_packet(vm: const WasmVm&, ptr_u: u64, out: u32[>..]&) -> bool {
    out.clear();
    let addr = (ptr_u & 0xffff_ffff) as i64;
    if addr < 0 || (addr & 3) != 0 || addr + 4 > vm.mem.len { return false; }
    let cnt = mem_r32(vm.mem, addr) as i64;
    if cnt < 0 || addr + 4 + cnt * 4 > vm.mem.len { return false; }
    var off = addr + 4;
    for _ in cnt {
        out.push(mem_r32(vm.mem, off));
        off += 4;
    }
    return true;
}

// Keep each active upload in one reserved range. Chunks only copy their
// own words, even when multiple kernels have uploads in progress.
fn remove_words(pool: u32[>..]&, start: i64, size: i64) {
    if size == 0 { return; }
    for i in start + size..pool.len { pool[i - size] = pool[i]; }
    pool.resize(pool.len - size, 0);
}

fn kh_remove_upload(kh: KernelHost&, index: i64) {
    let up = kh.uploads[index];
    remove_words(kh.upload_words, up.words_start, up.total_words);
    kh.uploads[index] = kh.uploads[kh.uploads.len - 1];
    kh.uploads.resize(kh.uploads.len - 1, up);
    for i in kh.uploads.len {
        if kh.uploads[i].words_start >= up.words_start + up.total_words { kh.uploads[i].words_start -= up.total_words; }
    }
}

fn kh_evict(kh: KernelHost&, index: i64) {
    let old = kh.lru[index];
    remove_words(kh.lru_words, old.words_start, old.words_len);
    kh.lru[index] = kh.lru[kh.lru.len - 1];
    kh.lru.resize(kh.lru.len - 1, old);
    for i in kh.lru.len {
        if kh.lru[i].words_start >= old.words_start + old.words_len { kh.lru[i].words_start -= old.words_len; }
    }
}

fn kh_insert_lru(
    kh: KernelHost&,
    kid: u32,
    bh: u64,
    gh: u64,
    words: const u32[:],
    ce: u64,
    cs: u32,
    cw: i64,
) -> u32 {
    let nbytes = words.len * 4;
    if nbytes > MAX_LRU_TOTAL_BYTES { return KERR_UPLOAD_TOO_LARGE; }
    for i in kh.lru.len {
        let e = kh.lru[i];
        if e.kernel_id == kid && e.binding_hash == bh && e.geom_hash == gh {
            if e.words_len != words.len { return KERR_HASH_MISMATCH; }
            for k in words.len {
                if kh.lru_words[e.words_start + k] != words[k] { return KERR_HASH_MISMATCH; }
            }
            kh.lru_clock += 1;
            kh.lru[i].commit_epoch = ce;
            kh.lru[i].commit_seq = cs;
            kh.lru[i].commit_words = cw;
            kh.lru[i].last_used_tick = kh.lru_clock;
            return KERR_NONE;
        }
    }
    // Evict per-kernel LRU limit
    loop {
        var kcnt: i64 = 0;
        var vic: i64 = -1;
        var vic_tick: u64 = 0xffff_ffff_ffff_ffff;
        for i in kh.lru.len {
            if kh.lru[i].kernel_id == kid {
                kcnt += 1;
                if kh.lru[i].last_used_tick < vic_tick {
                    vic_tick = kh.lru[i].last_used_tick;
                    vic = i;
                }
            }
        }
        if kcnt < MAX_LRU_ENTRIES_PER_KERNEL || vic < 0 { break; }
        kh_evict(kh, vic);
    }
    // Evict total bytes limit
    loop {
        var tot: i64 = 0;
        var vic: i64 = -1;
        var vic_tick: u64 = 0xffff_ffff_ffff_ffff;
        for i in kh.lru.len {
            tot += kh.lru[i].words_len * 4;
            if kh.lru[i].last_used_tick < vic_tick {
                vic_tick = kh.lru[i].last_used_tick;
                vic = i;
            }
        }
        if tot + nbytes <= MAX_LRU_TOTAL_BYTES || vic < 0 { break; }
        kh_evict(kh, vic);
    }
    let ws = kh.lru_words.len;
    for w in words { kh.lru_words.push(w); }
    kh.lru_clock += 1;
    let rev = kh.next_revision;
    kh.next_revision += 1;
    kh.lru.push(KernelLruEntry {
        kernel_id: kid, binding_hash: bh, geom_hash: gh,
        revision: rev, commit_epoch: ce, commit_seq: cs, commit_words: cw,
        last_used_tick: kh.lru_clock, words_start: ws, words_len: words.len,
    });
    return KERR_NONE;
}

fn kh_failure(vm: const WasmVm&) -> u32 {
    if vm.deadline_ns > 0 && starts_with(vm.trap_msg,"execution deadline exceeded") { return KERR_TIMEOUT; }
    return KERR_EXECUTION_FAILED;
}

// On a failed lifecycle call discard the entire isolated VM, including
// any context it installed. The next request must get a fresh instance.
fn kh_hook(kh: KernelHost&, m: const WasmModule&, vm: WasmVm&, idx: i64, req_id: u32, kid: u32) -> bool {
    if vm_hook(vm, m, idx, 0) { return true; }
    kh.worker_ready = false;
    kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(vm), kid);
    return false;
}

fn kh_exec_batch(
    kh: KernelHost&,
    m: const WasmModule&,
    kwm: WasmVm&,
    req_id: u32,
    km: WasmKernelEntry,
    bh: u64,
    gh: u64,
    item_count: u32,
    lru_idx: i64,
    items: const u32[:],
) {
    if kh.alloc_func < 0 {
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_UNAVAILABLE, KERR_UNAVAILABLE, km.id);
        return;
    }
    // Give each batch a new deadline, including any lifecycle hooks and
    // context installation. A timeout invalidates the isolated VM.
    if kh.batch_budget_ns > 0 {
        kwm.deadline_ns = clock_ns()+kh.batch_budget_ns;
        kwm.next_poll = kwm.steps+1;
    }
    if !kh.worker_ready {
        if !vm_instantiate(kwm, m) {
            kh_push_batch_err(kh, req_id, SERVICE_STATUS_UNAVAILABLE, KERR_UNAVAILABLE, km.id);
            return;
        }
        kh.installed_kid = -1;
        kh.worker_ready = true;
    }
    var er: u64[>..] = [];
    // Install prepared context if needed
    if km.has_ctx && lru_idx >= 0 {
        let entry = kh.lru[lru_idx];
        if kh.installed_kid != (km.id as i64) || kh.installed_rev != entry.revision {
            // Clear old context if switching
            if kh.installed_kid >= 0 && kh.installed_kid < m.kernels.len {
                let prev = m.kernels[kh.installed_kid];
                if prev.has_ctx {
                    let clr_fn = mod_find_export(m, mod_str(m, prev.clear_export_span), 0);
                    if clr_fn >= 0 {
                        if !kh_hook(kh, m, kwm, kh.reset_func, req_id, km.id) { return; }
                        if !kh_hook(kh, m, kwm, clr_fn, req_id, km.id) { return; }
                        if !kh_hook(kh, m, kwm, kh.finish_func, req_id, km.id) { return; }
                    }
                }
            }
            let ctx_fn = mod_find_export(m, mod_str(m, km.ctx_export_span), 0);
            if ctx_fn < 0 {
                kh_push_batch_err(kh, req_id, SERVICE_STATUS_UNAVAILABLE, KERR_UNAVAILABLE, km.id);
                return;
            }
            if !kh_hook(kh, m, kwm, kh.reset_func, req_id, km.id) { return; }
            let ctx_words = kh.lru_words[entry.words_start..entry.words_start + entry.words_len];
            var c_arg: u64 = 0;
            if km.ctx_schema.wire_tag == VTYPE_ARRAY_U32 || km.ctx_schema.wire_tag == VTYPE_ARRAY_F32 {
                let ptr_u, okw = kh_write_u32_packet(kwm, m, kh.alloc_func, ctx_words);
                if !okw {
                    kh.worker_ready = false;
                    kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(kwm), km.id);
                    return;
                }
                c_arg = ptr_u;
            } else if ctx_words.len > 0 {
                c_arg = ctx_words[0] as u64;
            }
            let cargs: u64[1] = [c_arg];
            let cst = vm_call_nested(kwm, m, ctx_fn, cargs, er);
            if cst != VM_DONE {
                kh.worker_ready = false;
                kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(kwm), km.id);
                return;
            }
            if !kh_hook(kh, m, kwm, kh.finish_func, req_id, km.id) { return; }
            if !kh_hook(kh, m, kwm, kh.reset_func, req_id, km.id) { return; }
            kh.installed_kid = km.id as i64;
            kh.installed_rev = entry.revision;
        }
    }

    if item_count == 0 {
        var empty_out: f32[>..] = [];
        kh_push_batch_ok(kh, req_id, km.id, bh, gh, 0, empty_out);
        return;
    }

    let kfn = mod_find_export(m, mod_str(m, km.name_span), 0);
    if kfn < 0 {
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_UNAVAILABLE, KERR_UNAVAILABLE, km.id);
        return;
    }
    if !kh_hook(kh, m, kwm, kh.reset_func, req_id, km.id) { return; }
    let in_ptr, okp = kh_write_u32_packet(kwm, m, kh.alloc_func, items);
    if !okp {
        kh.worker_ready = false;
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(kwm), km.id);
        return;
    }
    let kargs: u64[1] = [in_ptr];
    var kres: u64[>..] = [];
    let kst = vm_call_nested(kwm, m, kfn, kargs, kres);
    if kst != VM_DONE || kres.len < 1 {
        kh.worker_ready = false;
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(kwm), km.id);
        return;
    }
    var raw_out: u32[>..] = [];
    if !kh_read_u32_packet(kwm, kres[0], raw_out) {
        kh.worker_ready = false;
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, kh_failure(kwm), km.id);
        return;
    }
    if !kh_hook(kh, m, kwm, kh.finish_func, req_id, km.id) { return; }
    if !kh_hook(kh, m, kwm, kh.reset_func, req_id, km.id) { return; }

    var encoded: f32[>..] = [];
    let ec = kh_encode_outputs(m, km.out_schema, item_count as i64, raw_out, encoded);
    if ec != KERR_NONE {
        kh_push_batch_err(kh, req_id, SERVICE_STATUS_FAILED, ec, km.id);
        return;
    }
    kh_push_batch_ok(kh, req_id, km.id, bh, gh, item_count, encoded);
}

fn kernel_submit(
    kh: KernelHost&,
    m: const WasmModule&,
    module_bytes: const u8[:],
    local_code: WasmModule&,
    kwm: WasmVm&,
    pkt: const f32[:],
    lay: const PacketLayout&,
) {
    if !kh.enabled || !lay.valid || lay.services_count <= 0 { return; }
    var cur = lay.services_start;
    for _ in lay.services_count {
        let r = service_request(pkt, cur);
        cur = r.vals_start + r.vals_len;
        if r.service != SERVICE_KERNEL { continue; }
        let rv = pkt[r.vals_start..cur];
        if r.operation == KERNEL_OP_CTX_BEGIN {
            let kid_i, ok0 = whole_nonneg(r.a);
            let useq, ok1 = k_unpack_u32(r.b, r.d);
            let tchunks_i, ok2 = whole_nonneg(r.c);
            if !ok0 || !ok1 || !ok2 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            let kid = kid_i as! u32;
            let tchunks = tchunks_i as! u32;
            let is_patch = rv.len != 14;
            if is_patch && (tchunks != 0 || rv.len < 20 || rv.len > MAX_SERVICE_DATA || (rv.len & 1) != 0) {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            let rep, e0 = k_unpack_u64(rv, 0);
            let gh, e1 = k_unpack_u64(rv, 4);
            let bh, e2 = k_unpack_u64(rv, 8);
            let tw_u32, e3 = k_unpack_u32(rv[12], rv[13]);
            if !e0 || !e1 || !e2 || !e3 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            if rep != kh.host_epoch {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_STALE_EPOCH);
                continue;
            }
            if kid_i >= m.kernels.len {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UNKNOWN_KERNEL);
                continue;
            }
            let km = m.kernels[kid_i];
            if !km.has_ctx {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            if km.binding_hash != bh {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_BINDING_MISMATCH);
                continue;
            }
            var last_s: u32 = 0;
            var seq_idx: i64 = -1;
            for si in kh.last_seq_kid.len {
                if kh.last_seq_kid[si] == kid { last_s = kh.last_seq_val[si]; seq_idx = si; break; }
            }
            if useq == 0 || useq <= last_s {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UPLOAD_SEQUENCE);
                continue;
            }
            let tw = tw_u32 as i64;
            let tbytes = tw * 4;
            let max_ctx = kh.transport_budget - 4;
            var agg: i64 = 0;
            for up in kh.uploads {
                if up.kernel_id != kid { agg += up.total_words * 4; }
            }
            if tbytes > max_ctx || agg + tbytes > MAX_AGGREGATE_UPLOAD_BYTES {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UPLOAD_TOO_LARGE);
                continue;
            }
            if (!is_patch && tw > 0 && tchunks == 0) || (is_patch && km.ctx_schema.kind != WIRE_VAR_F32) {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            var patch: u32[>..] = [];
            var wlen: i64 = 0;
            if is_patch {
                let base_gh, bgo = k_unpack_u64(rv, 14);
                if !bgo {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                    continue;
                }
                var base_idx: i64 = -1;
                for li in kh.lru.len {
                    let le = kh.lru[li];
                    if le.kernel_id == kid && le.binding_hash == bh && le.geom_hash == base_gh {
                        base_idx = li; break;
                    }
                }
                if base_idx < 0 {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_CTX_MISSING);
                    continue;
                }
                let be = kh.lru[base_idx];
                if be.words_len != tw {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                    continue;
                }
                for k in tw { patch.push(kh.lru_words[be.words_start + k]); }
                var pok = true;
                var pi: i64 = 18;
                while pi + 1 < rv.len {
                    let at, ako = whole_nonneg(rv[pi]);
                    let nv = rv[pi + 1];
                    if !ako || at >= tw || !is_finite_f32(nv) { pok = false; break; }
                    patch[at] = binary::bits_of_f32(nv);
                    pi += 2;
                }
                if !pok {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                    continue;
                }
                wlen = tw;
            }
            if seq_idx >= 0 { kh.last_seq_val[seq_idx] = useq; }
            else { kh.last_seq_kid.push(kid); kh.last_seq_val.push(useq); }
            var found_up: i64 = -1;
            for ui in kh.uploads.len {
                if kh.uploads[ui].kernel_id == kid { found_up = ui; break; }
            }
            if found_up >= 0 { kh_remove_upload(kh, found_up); }
            let wstart = kh.upload_words.len;
            if is_patch { kh.upload_words.append(patch); }
            else { kh.upload_words.resize(wstart + tw, 0); }
            let nup = KernelActiveUpload {
                kernel_id: kid, host_epoch: rep, upload_seq: useq,
                binding_hash: bh, geom_hash: gh, total_chunks: tchunks,
                total_words: tw, next_chunk: 0, words_start: wstart, words_len: wlen,
            };
            kh.uploads.push(nup);
            kh_push_ctl(kh, r.request_id, SERVICE_STATUS_OK, KERR_NONE);
        } else if r.operation == KERNEL_OP_CTX_CHUNK {
            let kid_i, ok0 = whole_nonneg(r.a);
            let useq, ok1 = k_unpack_u32(r.b, r.d);
            let cidx_i, ok2 = whole_nonneg(r.c);
            if !ok0 || !ok1 || !ok2 || rv.len < 4 || rv.len > MAX_SERVICE_DATA {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            let rep, e0 = k_unpack_u64(rv, 0);
            if !e0 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            if rep != kh.host_epoch {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_STALE_EPOCH);
                continue;
            }
            if kid_i >= m.kernels.len || !m.kernels[kid_i].has_ctx {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UNKNOWN_KERNEL);
                continue;
            }
            let kid = kid_i as! u32;
            var ui: i64 = -1;
            for k in kh.uploads.len {
                if kh.uploads[k].kernel_id == kid { ui = k; break; }
            }
            if ui < 0 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            let up = kh.uploads[ui];
            let plen = rv.len - 4;
            if up.host_epoch != rep || up.upload_seq != useq || up.next_chunk != (cidx_i as! u32) ||
               (cidx_i as! u32) >= up.total_chunks || up.words_len + plen > up.total_words {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            var tmp: u32[>..] = [];
            let ec = kh_decode_ctx_chunk(m, m.kernels[kid_i].ctx_schema, up.words_len, rv[4..rv.len], tmp);
            if ec != KERR_NONE {
                kh_remove_upload(kh, ui);
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, ec);
                continue;
            }
            for k in tmp.len { kh.upload_words[up.words_start + up.words_len + k] = tmp[k]; }
            kh.uploads[ui].words_len += tmp.len;
            kh.uploads[ui].next_chunk += 1;
            kh_push_ctl(kh, r.request_id, SERVICE_STATUS_OK, KERR_NONE);
        } else if r.operation == KERNEL_OP_CTX_COMMIT {
            let kid_i, ok0 = whole_nonneg(r.a);
            let useq, ok1 = k_unpack_u32(r.b, r.d);
            let tchunks_i, ok2 = whole_nonneg(r.c);
            if !ok0 || !ok1 || !ok2 || rv.len != 14 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            let rep, e0 = k_unpack_u64(rv, 0);
            let gh, e1 = k_unpack_u64(rv, 4);
            let bh, e2 = k_unpack_u64(rv, 8);
            let ew_u32, e3 = k_unpack_u32(rv[12], rv[13]);
            if !e0 || !e1 || !e2 || !e3 {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                continue;
            }
            if rep != kh.host_epoch {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_STALE_EPOCH);
                continue;
            }
            if kid_i >= m.kernels.len {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UNKNOWN_KERNEL);
                continue;
            }
            let km = m.kernels[kid_i];
            if km.binding_hash != bh {
                kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_BINDING_MISMATCH);
                continue;
            }
            let kid = kid_i as! u32;
            let ew = ew_u32 as i64;
            var ui: i64 = -1;
            for k in kh.uploads.len {
                if kh.uploads[k].kernel_id == kid && kh.uploads[k].host_epoch == rep && kh.uploads[k].upload_seq == useq {
                    ui = k; break;
                }
            }
            if ui >= 0 {
                let up = kh.uploads[ui];
                if up.total_chunks != (tchunks_i as! u32) || up.next_chunk != (tchunks_i as! u32) ||
                   up.total_words != ew || up.words_len != ew || up.geom_hash != gh || up.binding_hash != bh {
                    kh_remove_upload(kh, ui);
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST);
                    continue;
                }
                var cwords: u32[>..] = [];
                for k in up.words_len { cwords.push(kh.upload_words[up.words_start + k]); }
                kh_remove_upload(kh, ui);
                if k_fnv1a64_words(cwords) != gh {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_HASH_MISMATCH);
                    continue;
                }
                let iec = kh_insert_lru(kh, kid, bh, gh, cwords, rep, useq, ew);
                if iec == KERR_NONE { kh_push_ctl(kh, r.request_id, SERVICE_STATUS_OK, KERR_NONE); }
                else { kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, iec); }
            } else {
                var hit: i64 = -1;
                for li in kh.lru.len {
                    let le = kh.lru[li];
                    if le.kernel_id == kid && le.binding_hash == bh && le.geom_hash == gh &&
                       le.commit_epoch == rep && le.commit_seq == useq && le.commit_words == ew {
                        hit = li; break;
                    }
                }
                if hit >= 0 {
                    kh.lru_clock += 1;
                    kh.lru[hit].last_used_tick = kh.lru_clock;
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_OK, KERR_NONE);
                } else {
                    kh_push_ctl(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_CTX_EVICTED);
                }
            }
        } else if r.operation == KERNEL_OP_RUN_BATCH {
            let kid_i, ok0 = whole_nonneg(r.a);
            let cnt_i, ok1 = whole_nonneg(r.c);
            if !ok0 || !ok1 {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST, 0);
                continue;
            }
            let kid = kid_i as! u32;
            if rv.len < 8 {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST, kid);
                continue;
            }
            let bh, e0 = k_unpack_u64(rv, 0);
            let gh, e1 = k_unpack_u64(rv, 4);
            if !e0 || !e1 {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_INVALID_REQUEST, kid);
                continue;
            }
            if kid_i >= m.kernels.len {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_UNKNOWN_KERNEL, kid);
                continue;
            }
            let km = m.kernels[kid_i];
            if km.binding_hash != bh {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_BINDING_MISMATCH, kid);
                continue;
            }
            var items: u32[>..] = [];
            let iec = kh_decode_items(m, km.in_schema, cnt_i, rv[8..rv.len], items);
            if iec != KERR_NONE {
                kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, iec, kid);
                continue;
            }
            var lru_idx: i64 = -1;
            if km.has_ctx {
                for li in kh.lru.len {
                    let le = kh.lru[li];
                    if le.kernel_id == kid && le.binding_hash == bh && le.geom_hash == gh {
                        lru_idx = li; break;
                    }
                }
                if lru_idx < 0 {
                    kh_push_batch_err(kh, r.request_id, SERVICE_STATUS_FAILED, KERR_CTX_MISSING, kid);
                    continue;
                }
                kh.lru_clock += 1;
                kh.lru[lru_idx].last_used_tick = kh.lru_clock;
            }
            if kh.pool_ready && cnt_i > 0 {
                kernel_dispatch(kh,r.request_id,km,bh,gh,cnt_i as! u32,lru_idx,items);
            } else {
                var code: const WasmModule& = m;
                if m.metadata_only {
                    if !local_code.ok && !decode_wasm_module(module_bytes,local_code) {
                        kh_push_batch_err(kh,r.request_id,SERVICE_STATUS_UNAVAILABLE,KERR_UNAVAILABLE,km.id);
                        continue;
                    }
                    code .= local_code;
                }
                kh_exec_batch(kh,code,kwm,r.request_id,km,bh,gh,cnt_i as! u32,lru_idx,items);
            }
        } else {
            kh_push_ctl(kh, r.request_id, SERVICE_STATUS_UNKNOWN, KERR_UNKNOWN_OP);
        }
    }
}

fn kh_encode_reply_events(kh: const KernelHost&, rep: KernelReplyMeta, out: EventRecord[>..]&) {
    var ln = rep.vals_len;
    if ln > MAX_SERVICE_DATA { ln = MAX_SERVICE_DATA; }
    // Kernel channel uses request=0.0 in lane 2 and request_id in lane 3 (matching pen_runtime::kernels).
    out.push(ev_make(EV_SERVICE_ANSWER, rep.status as f32, 0.0, rep.request_id as f32, ln as f32));
    var i: i64 = 0;
    while i < ln {
        let v0 = kh.ready_vals[rep.vals_start + i];
        let v1 = if i + 1 < ln { kh.ready_vals[rep.vals_start + i + 1] } else { 0.0 };
        let v2 = if i + 2 < ln { kh.ready_vals[rep.vals_start + i + 2] } else { 0.0 };
        out.push(ev_make(EV_SERVICE_DATA, 0.0, v0, v1, v2));
        i += 3;
    }
}

// Splices kernel replies + live-only CAP into encoded input packet AFTER mods.
// Returns count of trailing CAP events (0 or 3) to strip before recording (Law #6).
fn kernel_splice_live_events(kh: KernelHost&, input: f32[>..]&) -> i64 {
    if kh.pending.len > 0 { kernel_collect(kh); }
    if !kh.enabled || input.len < FRAME_HEADER_FLOATS { return 0; }
    let base_cnt, ok = whole_nonneg(input[3]);
    if !ok {
        kh.ready.clear();
        kh.ready_vals.clear();
        return 0;
    }
    let avail = MAX_EVENTS - base_cnt;
    let cap_res: i64 = if kh.pending_cap && avail >= KERNEL_CAP_EVENTS { KERNEL_CAP_EVENTS } else { 0 };
    var budget = avail - cap_res;
    if budget > MAX_KERNEL_REPLY_EVENTS { budget = MAX_KERNEL_REPLY_EVENTS; }
    var extra: EventRecord[>..] = [];
    var used: i64 = 0;
    for rep in kh.ready {
        let needed = 1 + (rep.vals_len + 2) / 3;
        if used + needed <= budget {
            kh_encode_reply_events(kh, rep, extra);
            used += needed;
        } else if rep.is_batch_ok && used + 2 <= budget {
            extra.push(ev_make(EV_SERVICE_ANSWER, SERVICE_STATUS_FAILED as f32, 0.0, rep.request_id as f32, 3.0));
            extra.push(ev_make(EV_SERVICE_DATA, 0.0, KERNEL_REPLY_BATCH_ERR, KERR_EVENT_BUDGET as f32, rep.kernel_id as f32));
            used += 2;
        }
    }
    kh.ready.clear();
    kh.ready_vals.clear();
    if cap_res == KERNEL_CAP_EVENTS {
        let ep = kh.host_epoch;
        let e0 = (ep & 0xffff) as f32;
        let e1 = ((ep >> 16) & 0xffff) as f32;
        let e2 = ((ep >> 32) & 0xffff) as f32;
        let e3 = ((ep >> 48) & 0xffff) as f32;
        extra.push(ev_make(EV_SERVICE_ANSWER, SERVICE_STATUS_OK as f32, 0.0, 0.0, 6.0));
        extra.push(ev_make(EV_SERVICE_DATA, 0.0, MAX_SERVICE_DATA as f32, kh.worker_count as f32, e0));
        extra.push(ev_make(EV_SERVICE_DATA, 0.0, e1, e2, e3));
        kh.pending_cap = false;
    }
    if extra.len > 0 {
        splice_input_events(input, extra);
    }
    return cap_res;
}

// An immutable job carries a complete context snapshot. Slots process
// contiguous item ranges. They return only the encoded lanes for that
// range, which the main host joins in item order before publishing.
struct PendingKernel {
    seq: u64,
    epoch: u64,
    request: u32,
    kid: u32,
    binding: u64,
    geometry: u64,
    count: u32,
    lanes: i64,
    failed: bool = false,
}

fn kernel_devices(kh: KernelHost&, module: const u8[:]) {
    // Keep the directory until old completions are drained, even when
    // a reload replaces the game with one that does not use kernels.
    if kh.pool.len > 0 { let _ = delete_file(str(kh.pool,"/module-",kh.module_id)); }
    if !kh.enabled { return; }
    var setting: u8[>..] = [];
    if !env("PEN_KERNEL_WORKERS",setting) { return; }
    let count,valid = parse_int(setting);
    if !valid || count < 0 { return; }
    if count == 0 { kh.worker_count = 0; return; }
    var root: u8[>..] = [];
    if !env("PEN_KERNEL_DIR",root) || root.len == 0 { return; }
    kh.module_id += 1;
    if !write_file_atomic(str(root,"/module-",kh.module_id),module) {
        write_stderr("kernel workers unavailable, using local execution\n");
        return;
    }
    kh.pool.clear();
    kh.pool.append(root);
    kh.worker_count = min(count,16);
    kh.pool_ready = true;
}

fn kernel_dispatch(kh: KernelHost&, request: u32, km: WasmKernelEntry, bh: u64, gh: u64, count: u32,
                   index: i64, items: const u32[:]) {
    // Limit both outstanding work and wakeups in each FIFO.
    if kh.pending.len >= 64 || file_exists(str(kh.pool,"/failed")) {
        kh_push_batch_err(kh,request,SERVICE_STATUS_UNAVAILABLE,KERR_UNAVAILABLE,km.id);
        return;
    }
    if kh.next_job == 0 && !write_file(str(kh.pool,"/start"),"start\n") {
        kh_push_batch_err(kh,request,SERVICE_STATUS_UNAVAILABLE,KERR_UNAVAILABLE,km.id);
        return;
    }
    kh.next_job += 1;
    var batch = PendingKernel {seq:kh.next_job, epoch:kh.host_epoch, request:request, kid:km.id,
                               binding:bh, geometry:gh, count:count, lanes:min(kh.worker_count,count as i64)};
    var job: u8[>..] = [];
    binary::write_u64le(job,kh.module_id);
    binary::write_u64le(job,kh.batch_budget_ns as u64);
    binary::write_u32le(job,km.id);
    binary::write_u32le(job,count);
    binary::write_u32le(job,batch.lanes as u32);
    if index >= 0 {
        let entry = kh.lru[index];
        binary::write_u32le(job,entry.words_len as u32);
        binary::write_u64le(job,entry.revision);
        job.append(bytes_of(kh.lru_words[entry.words_start..entry.words_start+entry.words_len]));
    } else {
        binary::write_u32le(job,0);
        binary::write_u64le(job,0);
    }
    job.append(bytes_of(items));
    if !write_file_atomic(str(kh.pool,"/",batch.seq,".job"),job) {
        kh_push_batch_err(kh,request,SERVICE_STATUS_UNAVAILABLE,KERR_UNAVAILABLE,km.id);
        return;
    }
    var wake: u8[>..] = [];
    binary::write_u64le(wake,batch.seq);
    for lane in batch.lanes {
        if !write_file(str(kh.pool,"/wake-",lane),wake) {
            batch.failed = true;
            batch.lanes = lane;
            break;
        }
    }
    kh.pending.push(batch);
}

// A seek or reload advances host_epoch. Retire results in submission
// order even if faster workers have already completed the next batch.
fn kernel_collect(kh: KernelHost&) {
    let failed = file_exists(str(kh.pool,"/failed"));
    var consumed: i64 = 0;
    for batch in kh.pending {
        let base = str(kh.pool,"/",batch.seq);
        var complete = true;
        for lane in batch.lanes {
            if !file_exists(str(base,".",lane)) { complete = false; break; }
        }
        if !complete && !failed { break; }
        consumed += 1;
        let current = batch.epoch == kh.host_epoch;
        var error: u32 = if batch.failed || !complete { KERR_UNAVAILABLE } else { KERR_NONE };
        var values: f32[>..] = [];
        for lane in batch.lanes {
            let path = str(base,".",lane);
            if current && error == KERR_NONE {
                var response: u8[>..] = [];
                if !read_file(path,response) || response.len < 4 || response.len%4 != 0 {
                    error = KERR_EXECUTION_FAILED;
                } else {
                    error = binary::u32le(response,0);
                    if response.len/4-1+values.len+13 > MAX_SERVICE_DATA { error = KERR_OUTPUT_TOO_LARGE; }
                    if error == KERR_NONE {
                        for i in 1..response.len/4 { values.push(binary::f32_of_bits(binary::u32le(response,i*4))); }
                    }
                }
            }
            let _ = delete_file(path);
        }
        let _ = delete_file(str(base,".job"));
        if !current { continue; }
        if error == KERR_NONE {
            kh_push_batch_ok(kh,batch.request,batch.kid,batch.binding,batch.geometry,batch.count,values);
        } else {
            let status = if error == KERR_UNAVAILABLE { SERVICE_STATUS_UNAVAILABLE } else { SERVICE_STATUS_FAILED };
            kh_push_batch_err(kh,batch.request,status,error,batch.kid);
        }
    }
    if consumed > 0 {
        let left = kh.pending.len-consumed;
        for i in left { kh.pending[i] = kh.pending[i+consumed]; }
        kh.pending.resize(left,kh.pending[0]);
    }
}
