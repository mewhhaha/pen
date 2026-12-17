//! Shared `service::KERNEL` (code 15) host protocol state machine and wire codec
//! (`squid-lang/tasks/CONCURRENCY_VNEXT.md` §5.3).
//!
//! Used verbatim by both the native (`pen`) and browser (`pen-web`) hosts so
//! upload sequencing, FNV-1a verification, LRU eviction, epoch fencing, reply
//! framing, and live-only `CAP` splicing cannot drift between platforms.

use std::collections::HashMap;
use std::sync::Arc;

use pen_protocol::boundary::{EVENT_FLOATS, FRAME_HEADER_FLOATS, MAX_EVENTS, MAX_SERVICE_DATA, event_tags, whole};
use pen_protocol::{ServiceRequest, kernel_op, service, service_status};

use crate::abi::{KernelManifest, ValueType, WireSchema, WireSchemaKind};

pub const REPLY_KIND_CTL: f32 = 1.0;
pub const REPLY_KIND_BATCH_ERR: f32 = 2.0;
pub const REPLY_KIND_BATCH_OK: f32 = 3.0;

pub const ERR_NONE: u32 = 0;
pub const ERR_UNKNOWN_OP: u32 = 1;
pub const ERR_UNKNOWN_KERNEL: u32 = 2;
pub const ERR_STALE_EPOCH: u32 = 3;
pub const ERR_INVALID_REQUEST: u32 = 4;
pub const ERR_UPLOAD_SEQUENCE: u32 = 5;
pub const ERR_UPLOAD_TOO_LARGE: u32 = 6;
pub const ERR_HASH_MISMATCH: u32 = 7;
pub const ERR_BINDING_MISMATCH: u32 = 8;
pub const ERR_CTX_EVICTED: u32 = 9;
pub const ERR_CTX_MISSING: u32 = 10;
pub const ERR_EXECUTION_FAILED: u32 = 11;
pub const ERR_OUTPUT_TOO_LARGE: u32 = 12;
pub const ERR_NONFINITE_OUTPUT: u32 = 13;
pub const ERR_TIMEOUT: u32 = 14;
pub const ERR_EVENT_BUDGET: u32 = 15;
pub const ERR_UNAVAILABLE: u32 = 16;

/// Aggregate active context upload byte ceiling across all kernels (4 MiB).
pub const MAX_AGGREGATE_UPLOAD_BYTES: usize = 4 * 1024 * 1024;
/// Maximum cached committed contexts per kernel.
pub const MAX_LRU_ENTRIES_PER_KERNEL: usize = 2;
/// Maximum total bytes across all cached committed contexts (4 MiB).
pub const MAX_LRU_TOTAL_BYTES: usize = 4 * 1024 * 1024;
/// Maximum kernel reply events spliced into a single live frame.
pub const MAX_KERNEL_REPLY_EVENTS: usize = 65_536;
/// Number of events in a live-only `CAP` announcement (`ServiceAnswer` + 2 `ServiceData`).
pub const CAP_EVENTS: usize = 3;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct CtxKey {
    kernel_id: u32,
    binding_hash: u64,
    geom_hash: u64,
}

struct ActiveUpload {
    host_epoch: u64,
    upload_seq: u32,
    binding_hash: u64,
    geom_hash: u64,
    total_chunks: u32,
    total_words: usize,
    next_chunk: u32,
    words: Vec<u32>,
}

struct LruEntry {
    key: CtxKey,
    words: Arc<[u32]>,
    revision: u64,
    committed_upload_key: (u64, u32, usize),
    last_used_tick: u64,
}

#[derive(Clone, Debug)]
pub struct KernelReply {
    pub request_id: u32,
    pub status: u32,
    pub kernel_id: u32,
    pub is_batch_ok: bool,
    pub values: Vec<f32>,
}

impl KernelReply {
    pub fn ctl(request_id: u32, status: u32, error_code: u32) -> Self {
        Self {
            request_id,
            status,
            kernel_id: 0,
            is_batch_ok: false,
            values: vec![REPLY_KIND_CTL, error_code as f32, 0.0],
        }
    }

    pub fn batch_err(request_id: u32, status: u32, error_code: u32, kernel_id: u32) -> Self {
        Self {
            request_id,
            status,
            kernel_id,
            is_batch_ok: false,
            values: vec![REPLY_KIND_BATCH_ERR, error_code as f32, kernel_id as f32],
        }
    }

    pub fn batch_ok(
        request_id: u32,
        kernel_id: u32,
        binding_hash: u64,
        geom_hash: u64,
        item_count: u32,
        outputs: Vec<f32>,
    ) -> Self {
        let [kid_lo, kid_hi] = pack_u32(kernel_id);
        let bh = pack_u64(binding_hash);
        let gh = pack_u64(geom_hash);
        let [cnt_lo, cnt_hi] = pack_u32(item_count);
        let mut values = Vec::with_capacity(13 + outputs.len());
        values.push(REPLY_KIND_BATCH_OK);
        values.push(kid_lo);
        values.push(kid_hi);
        values.extend_from_slice(&bh);
        values.extend_from_slice(&gh);
        values.push(cnt_lo);
        values.push(cnt_hi);
        values.extend_from_slice(&outputs);
        Self { request_id, status: service_status::OK, kernel_id, is_batch_ok: true, values }
    }

    pub fn event_count(&self) -> usize {
        1 + self.values.len().div_ceil(3)
    }

    pub fn encode_events(&self, out: &mut Vec<[f32; EVENT_FLOATS]>) {
        let len = self.values.len().min(MAX_SERVICE_DATA);
        out.push([event_tags::SERVICE_ANSWER as f32, self.status as f32, 0.0, self.request_id as f32, len as f32]);
        for chunk in self.values[..len].chunks(3) {
            let at = |i: usize| chunk.get(i).copied().filter(|v| v.is_finite()).unwrap_or(0.0);
            out.push([event_tags::SERVICE_DATA as f32, 0.0, at(0), at(1), at(2)]);
        }
    }
}

/// Validated `RUN_BATCH` job ready for platform execution.
pub struct BatchJob {
    pub epoch: u64,
    pub request_id: u32,
    pub kernel_id: u32,
    pub manifest: KernelManifest,
    pub binding_hash: u64,
    pub geom_hash: u64,
    pub item_count: u32,
    pub ctx: Option<(u64, Arc<[u32]>)>,
    pub items: Vec<u32>,
}

pub fn pack_u32(value: u32) -> [f32; 2] {
    [(value & 0xffff) as f32, (value >> 16) as f32]
}

pub fn unpack_u32(lo16: f32, hi16: f32) -> Option<u32> {
    let lo = whole(lo16).filter(|&v| v <= 0xffff)?;
    let hi = whole(hi16).filter(|&v| v <= 0xffff)?;
    Some(lo | (hi << 16))
}

pub fn pack_u64(value: u64) -> [f32; 4] {
    [
        (value & 0xffff) as f32,
        ((value >> 16) & 0xffff) as f32,
        ((value >> 32) & 0xffff) as f32,
        ((value >> 48) & 0xffff) as f32,
    ]
}

pub fn unpack_u64(words: &[f32]) -> Option<u64> {
    if words.len() < 4 {
        return None;
    }
    let mut out = 0u64;
    for (i, &lane) in words[..4].iter().enumerate() {
        let part = whole(lane).filter(|&v| v <= 0xffff)? as u64;
        out |= part << (i * 16);
    }
    Some(out)
}

pub fn fnv1a64_words(words: &[u32]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &word in words {
        for byte in word.to_le_bytes() {
            hash ^= u64::from(byte);
            hash = hash.wrapping_mul(0x00000100000001b3);
        }
    }
    hash
}

pub fn encode_cap_events(worker_count: usize, host_epoch: u64) -> [[f32; EVENT_FLOATS]; CAP_EVENTS] {
    let [e0, e1, e2, e3] = pack_u64(host_epoch);
    [
        [event_tags::SERVICE_ANSWER as f32, service_status::OK as f32, 0.0, 0.0, 6.0],
        [event_tags::SERVICE_DATA as f32, 0.0, MAX_SERVICE_DATA as f32, worker_count as f32, e0],
        [event_tags::SERVICE_DATA as f32, 0.0, e1, e2, e3],
    ]
}

pub fn has_kernel_requests(requests: &[ServiceRequest]) -> bool {
    requests.iter().any(|req| req.service == service::KERNEL)
}

/// Strips `strip` trailing events from a boundary-encoded guest input buffer.
pub fn strip_trailing_events(input: &mut Vec<f32>, strip: usize) {
    if strip == 0 {
        return;
    }
    let Some(count) = input.get(3).copied().and_then(whole) else {
        return;
    };
    let count = count as usize;
    if count < strip {
        return;
    }
    let end = FRAME_HEADER_FLOATS + count * EVENT_FLOATS;
    let start = end - strip * EVENT_FLOATS;
    if end <= input.len() {
        input.drain(start..end);
        input[3] = (count - strip) as f32;
    }
}

fn encode_scalar_lane(tag: ValueType, lane: f32) -> Result<u32, u32> {
    match tag {
        ValueType::F32 => {
            if !lane.is_finite() {
                return Err(ERR_INVALID_REQUEST);
            }
            Ok(lane.to_bits())
        }
        ValueType::U32 => whole(lane).ok_or(ERR_INVALID_REQUEST),
        ValueType::Bool => whole(lane).filter(|&b| b <= 1).ok_or(ERR_INVALID_REQUEST),
        _ => Err(ERR_INVALID_REQUEST),
    }
}

fn decode_ctx_chunk(schema: &WireSchema, offset: usize, chunk: &[f32], out: &mut Vec<u32>) -> Result<(), u32> {
    match schema.kind {
        WireSchemaKind::VarF32 => {
            for &lane in chunk {
                if !lane.is_finite() {
                    return Err(ERR_INVALID_REQUEST);
                }
                out.push(lane.to_bits());
            }
            Ok(())
        }
        WireSchemaKind::VarU32 => {
            for &lane in chunk {
                out.push(whole(lane).ok_or(ERR_INVALID_REQUEST)?);
            }
            Ok(())
        }
        WireSchemaKind::FlatFixed => {
            for (i, &lane) in chunk.iter().enumerate() {
                let tag = schema.word_tags.get(offset + i).copied().ok_or(ERR_INVALID_REQUEST)?;
                out.push(encode_scalar_lane(tag, lane)?);
            }
            Ok(())
        }
        WireSchemaKind::Unit => {
            if chunk.is_empty() {
                Ok(())
            } else {
                Err(ERR_INVALID_REQUEST)
            }
        }
    }
}

fn decode_items(schema: &WireSchema, item_count: usize, lanes: &[f32]) -> Result<Vec<u32>, u32> {
    let stride = schema.stride as usize;
    if schema.kind != WireSchemaKind::FlatFixed || stride == 0 || schema.word_tags.len() != stride {
        return Err(ERR_INVALID_REQUEST);
    }
    let expected = item_count.checked_mul(stride).ok_or(ERR_INVALID_REQUEST)?;
    if lanes.len() != expected {
        return Err(ERR_INVALID_REQUEST);
    }
    let mut out = Vec::with_capacity(expected);
    for item in lanes.chunks_exact(stride) {
        for (&tag, &lane) in schema.word_tags.iter().zip(item.iter()) {
            out.push(encode_scalar_lane(tag, lane)?);
        }
    }
    Ok(out)
}

pub fn encode_outputs(schema: &WireSchema, item_count: usize, raw: &[u32]) -> Result<Vec<f32>, u32> {
    match schema.kind {
        WireSchemaKind::VarF32 => {
            let mut pos = 0usize;
            let mut out = Vec::with_capacity(raw.len());
            for _ in 0..item_count {
                let len = *raw.get(pos).ok_or(ERR_EXECUTION_FAILED)? as usize;
                pos += 1;
                if len > 16_777_215 || pos + len > raw.len() {
                    return Err(ERR_EXECUTION_FAILED);
                }
                out.push(len as f32);
                for &word in &raw[pos..pos + len] {
                    let f = f32::from_bits(word);
                    if !f.is_finite() {
                        return Err(ERR_NONFINITE_OUTPUT);
                    }
                    out.push(f);
                }
                pos += len;
            }
            if pos != raw.len() {
                return Err(ERR_EXECUTION_FAILED);
            }
            if 13 + out.len() > MAX_SERVICE_DATA {
                return Err(ERR_OUTPUT_TOO_LARGE);
            }
            Ok(out)
        }
        WireSchemaKind::VarU32 => {
            let mut pos = 0usize;
            let mut out = Vec::with_capacity(raw.len());
            for _ in 0..item_count {
                let len = *raw.get(pos).ok_or(ERR_EXECUTION_FAILED)? as usize;
                pos += 1;
                if len > 16_777_215 || pos + len > raw.len() {
                    return Err(ERR_EXECUTION_FAILED);
                }
                out.push(len as f32);
                for &word in &raw[pos..pos + len] {
                    if word > 16_777_215 {
                        return Err(ERR_OUTPUT_TOO_LARGE);
                    }
                    out.push(word as f32);
                }
                pos += len;
            }
            if pos != raw.len() {
                return Err(ERR_EXECUTION_FAILED);
            }
            if 13 + out.len() > MAX_SERVICE_DATA {
                return Err(ERR_OUTPUT_TOO_LARGE);
            }
            Ok(out)
        }
        WireSchemaKind::FlatFixed => {
            let stride = schema.stride as usize;
            if stride == 0 || schema.word_tags.len() != stride || raw.len() != item_count * stride {
                return Err(ERR_EXECUTION_FAILED);
            }
            if 13 + raw.len() > MAX_SERVICE_DATA {
                return Err(ERR_OUTPUT_TOO_LARGE);
            }
            let mut out = Vec::with_capacity(raw.len());
            for row in raw.chunks_exact(stride) {
                for (&tag, &word) in schema.word_tags.iter().zip(row.iter()) {
                    match tag {
                        ValueType::F32 => {
                            let f = f32::from_bits(word);
                            if !f.is_finite() {
                                return Err(ERR_NONFINITE_OUTPUT);
                            }
                            out.push(f);
                        }
                        ValueType::U32 | ValueType::Bool => {
                            if word > 16_777_215 {
                                return Err(ERR_OUTPUT_TOO_LARGE);
                            }
                            out.push(word as f32);
                        }
                        _ => return Err(ERR_EXECUTION_FAILED),
                    }
                }
            }
            Ok(out)
        }
        WireSchemaKind::Unit => Ok(Vec::new()),
    }
}

/// Platform-independent `service::KERNEL` state machine (epochs, context uploads,
/// byte-verified LRU cache, reply queue, and live-frame event splicing).
pub struct KernelCore {
    pub kernels: Vec<KernelManifest>,
    pub transport_budget: usize,
    pub worker_count: usize,
    pub host_epoch: u64,
    pub pending_cap_announcement: bool,
    last_accepted_upload_seq: HashMap<u32, u32>,
    active_uploads: HashMap<u32, ActiveUpload>,
    lru: Vec<LruEntry>,
    next_revision: u64,
    lru_clock: u64,
    pub ready_replies: Vec<KernelReply>,
}

impl KernelCore {
    pub fn new(kernels: Vec<KernelManifest>, transport_budget: usize, worker_count: usize) -> Self {
        let has_kernels = !kernels.is_empty();
        Self {
            kernels,
            transport_budget,
            worker_count,
            host_epoch: 1,
            pending_cap_announcement: has_kernels,
            last_accepted_upload_seq: HashMap::new(),
            active_uploads: HashMap::new(),
            lru: Vec::new(),
            next_revision: 1,
            lru_clock: 0,
            ready_replies: Vec::new(),
        }
    }

    pub fn clear_lru(&mut self) {
        self.lru.clear();
    }

    pub fn set_manifest(&mut self, kernels: Vec<KernelManifest>, transport_budget: usize) {
        self.kernels = kernels;
        self.transport_budget = transport_budget;
        self.lru.clear();
    }

    /// Advances `host_epoch`, aborts partial uploads (preserving LRU), clears queued
    /// replies, and schedules a fresh live-only `CAP` announcement.
    pub fn fence(&mut self) -> u64 {
        self.host_epoch = self.host_epoch.wrapping_add(1).max(1);
        self.last_accepted_upload_seq.clear();
        self.active_uploads.clear();
        self.ready_replies.clear();
        self.pending_cap_announcement = !self.kernels.is_empty();
        self.host_epoch
    }

    fn max_ctx_bytes(&self) -> usize {
        self.transport_budget.saturating_sub(4)
    }

    fn manifest(&self, kernel_id: u32) -> Option<&KernelManifest> {
        self.kernels.get(kernel_id as usize).filter(|k| k.id == kernel_id)
    }

    fn aggregate_upload_bytes_excluding(&self, kernel_id: u32) -> usize {
        self.active_uploads
            .iter()
            .filter(|&(&id, _)| id != kernel_id)
            .map(|(_, up)| up.total_words.saturating_mul(4))
            .sum()
    }

    fn touch_lru(&mut self, idx: usize) {
        self.lru_clock += 1;
        self.lru[idx].last_used_tick = self.lru_clock;
    }

    fn insert_lru(
        &mut self,
        key: CtxKey,
        words: Arc<[u32]>,
        committed_upload_key: (u64, u32, usize),
    ) -> Result<(), u32> {
        let new_bytes = words.len().saturating_mul(4);
        if new_bytes > MAX_LRU_TOTAL_BYTES {
            return Err(ERR_UPLOAD_TOO_LARGE);
        }
        if let Some(pos) = self.lru.iter().position(|entry| entry.key == key) {
            if self.lru[pos].words.as_ref() != words.as_ref() {
                return Err(ERR_HASH_MISMATCH);
            }
            self.lru[pos].committed_upload_key = committed_upload_key;
            self.touch_lru(pos);
            return Ok(());
        }
        while self.lru.iter().filter(|e| e.key.kernel_id == key.kernel_id).count() >= MAX_LRU_ENTRIES_PER_KERNEL {
            let victim = self
                .lru
                .iter()
                .enumerate()
                .filter(|(_, e)| e.key.kernel_id == key.kernel_id)
                .min_by_key(|(_, e)| e.last_used_tick)
                .map(|(i, _)| i);
            if let Some(idx) = victim {
                self.lru.remove(idx);
            } else {
                break;
            }
        }
        while self.lru.iter().map(|e| e.words.len() * 4).sum::<usize>() + new_bytes > MAX_LRU_TOTAL_BYTES {
            let victim = self.lru.iter().enumerate().min_by_key(|(_, e)| e.last_used_tick).map(|(i, _)| i);
            if let Some(idx) = victim {
                self.lru.remove(idx);
            } else {
                break;
            }
        }
        self.lru_clock += 1;
        let revision = self.next_revision;
        self.next_revision += 1;
        self.lru.push(LruEntry { key, words, revision, committed_upload_key, last_used_tick: self.lru_clock });
        Ok(())
    }

    /// Processes `service::KERNEL` requests: handles `CTX_*` synchronously and yields
    /// validated `BatchJob`s to `on_batch` for platform execution.
    pub fn submit(&mut self, requests: &[ServiceRequest], mut on_batch: impl FnMut(BatchJob)) {
        for req in requests {
            if req.service != service::KERNEL {
                continue;
            }
            match req.operation {
                kernel_op::CTX_BEGIN => self.handle_ctx_begin(req),
                kernel_op::CTX_CHUNK => self.handle_ctx_chunk(req),
                kernel_op::CTX_COMMIT => self.handle_ctx_commit(req),
                kernel_op::RUN_BATCH => {
                    if let Some(job) = self.prepare_run_batch(req) {
                        on_batch(job);
                    }
                }
                _ => {
                    self.ready_replies.push(KernelReply::ctl(req.request, service_status::UNKNOWN, ERR_UNKNOWN_OP));
                }
            }
        }
    }

    // A zero-chunk begin can carry a sparse revision of a committed F32
    // context. Keep the old image immutable while jobs still reference it.
    // The usual commit verifies the entire reconstructed image before use.
    fn patched_words(&self, key: CtxKey, total: usize, patch: &[f32]) -> Result<Vec<u32>, u32> {
        let base_hash = unpack_u64(&patch[..4]).ok_or(ERR_INVALID_REQUEST)?;
        let base = CtxKey { geom_hash: base_hash, ..key };
        let row = self.lru.iter().find(|r| r.key == base).ok_or(ERR_CTX_MISSING)?;
        if row.words.len() != total {
            return Err(ERR_INVALID_REQUEST);
        }
        let mut words = row.words.to_vec();
        for &[index, value] in patch[4..].as_chunks::<2>().0 {
            let at = whole(index).ok_or(ERR_INVALID_REQUEST)? as usize;
            if !value.is_finite() {
                return Err(ERR_INVALID_REQUEST);
            }
            *words.get_mut(at).ok_or(ERR_INVALID_REQUEST)? = value.to_bits();
        }
        Ok(words)
    }

    fn handle_ctx_begin(&mut self, req: &ServiceRequest) {
        let (Some(kernel_id), Some(upload_seq), Some(total_chunks)) =
            (whole(req.a), unpack_u32(req.b, req.d), whole(req.c))
        else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        let patch = req.values.len() != 14;
        if patch
            && (total_chunks != 0
                || !(20..=MAX_SERVICE_DATA).contains(&req.values.len())
                || !req.values.len().is_multiple_of(2))
        {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        let (Some(req_epoch), Some(geom_hash), Some(binding_hash), Some(total_words_u32)) = (
            unpack_u64(&req.values[0..4]),
            unpack_u64(&req.values[4..8]),
            unpack_u64(&req.values[8..12]),
            unpack_u32(req.values[12], req.values[13]),
        ) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if req_epoch != self.host_epoch {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_STALE_EPOCH));
            return;
        }
        let Some(manifest) = self.manifest(kernel_id) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_UNKNOWN_KERNEL));
            return;
        };
        if !manifest.has_context() {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        if manifest.binding_hash != binding_hash {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_BINDING_MISMATCH));
            return;
        }
        let last_seq = self.last_accepted_upload_seq.get(&kernel_id).copied().unwrap_or(0);
        if upload_seq == 0 || upload_seq <= last_seq {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_UPLOAD_SEQUENCE));
            return;
        }
        let total_words = total_words_u32 as usize;
        let total_bytes = total_words.saturating_mul(4);
        if total_bytes > self.max_ctx_bytes()
            || self.aggregate_upload_bytes_excluding(kernel_id) + total_bytes > MAX_AGGREGATE_UPLOAD_BYTES
        {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_UPLOAD_TOO_LARGE));
            return;
        }
        let max_chunks = u32::try_from((self.max_ctx_bytes() / 4).div_ceil(16_380).max(1)).unwrap_or(u32::MAX);
        if (!patch && total_words > 0 && total_chunks == 0)
            || total_chunks > max_chunks
            || (patch && !matches!(manifest.ctx_schema.as_ref().map(|s| s.kind), Some(WireSchemaKind::VarF32)))
        {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        let words = if patch {
            match self.patched_words(CtxKey { kernel_id, binding_hash, geom_hash }, total_words, &req.values[14..]) {
                Ok(words) => words,
                Err(code) => {
                    self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, code));
                    return;
                }
            }
        } else {
            Vec::with_capacity(total_words)
        };
        self.last_accepted_upload_seq.insert(kernel_id, upload_seq);
        self.active_uploads.insert(
            kernel_id,
            ActiveUpload {
                host_epoch: req_epoch,
                upload_seq,
                binding_hash,
                geom_hash,
                total_chunks,
                total_words,
                next_chunk: 0,
                words,
            },
        );
        self.ready_replies.push(KernelReply::ctl(req.request, service_status::OK, ERR_NONE));
    }

    fn handle_ctx_chunk(&mut self, req: &ServiceRequest) {
        let (Some(kernel_id), Some(upload_seq), Some(chunk_index)) =
            (whole(req.a), unpack_u32(req.b, req.d), whole(req.c))
        else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if req.values.len() < 4 || req.values.len() > MAX_SERVICE_DATA {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        let Some(req_epoch) = unpack_u64(&req.values[0..4]) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if req_epoch != self.host_epoch {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_STALE_EPOCH));
            return;
        }
        let Some(ctx_schema) = self.manifest(kernel_id).and_then(|m| m.ctx_schema.clone()) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_UNKNOWN_KERNEL));
            return;
        };
        let payload = &req.values[4..];
        let Some(active) = self.active_uploads.get_mut(&kernel_id) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if active.host_epoch != req_epoch
            || active.upload_seq != upload_seq
            || active.next_chunk != chunk_index
            || chunk_index >= active.total_chunks
            || active.words.len().saturating_add(payload.len()) > active.total_words
        {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        let offset = active.words.len();
        if let Err(code) = decode_ctx_chunk(&ctx_schema, offset, payload, &mut active.words) {
            self.active_uploads.remove(&kernel_id);
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, code));
            return;
        }
        active.next_chunk += 1;
        self.ready_replies.push(KernelReply::ctl(req.request, service_status::OK, ERR_NONE));
    }

    fn handle_ctx_commit(&mut self, req: &ServiceRequest) {
        let (Some(kernel_id), Some(upload_seq), Some(total_chunks)) =
            (whole(req.a), unpack_u32(req.b, req.d), whole(req.c))
        else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if req.values.len() != 14 {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        }
        let (Some(req_epoch), Some(geom_hash), Some(binding_hash), Some(expected_words_u32)) = (
            unpack_u64(&req.values[0..4]),
            unpack_u64(&req.values[4..8]),
            unpack_u64(&req.values[8..12]),
            unpack_u32(req.values[12], req.values[13]),
        ) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
            return;
        };
        if req_epoch != self.host_epoch {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_STALE_EPOCH));
            return;
        }
        let Some(manifest) = self.manifest(kernel_id) else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_UNKNOWN_KERNEL));
            return;
        };
        if manifest.binding_hash != binding_hash {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_BINDING_MISMATCH));
            return;
        }
        let expected_words = expected_words_u32 as usize;
        let key = CtxKey { kernel_id, binding_hash, geom_hash };
        let commit_key = (req_epoch, upload_seq, expected_words);
        let has_matching = self
            .active_uploads
            .get(&kernel_id)
            .is_some_and(|up| up.host_epoch == req_epoch && up.upload_seq == upload_seq);
        if has_matching {
            let active = self.active_uploads.remove(&kernel_id).unwrap();
            if active.total_chunks != total_chunks
                || active.next_chunk != total_chunks
                || active.total_words != expected_words
                || active.words.len() != expected_words
                || active.geom_hash != geom_hash
                || active.binding_hash != binding_hash
            {
                self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_INVALID_REQUEST));
                return;
            }
            if fnv1a64_words(&active.words) != geom_hash {
                self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_HASH_MISMATCH));
                return;
            }
            match self.insert_lru(key, Arc::from(active.words), commit_key) {
                Ok(()) => self.ready_replies.push(KernelReply::ctl(req.request, service_status::OK, ERR_NONE)),
                Err(code) => self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, code)),
            }
            return;
        }
        if let Some(pos) =
            self.lru.iter().position(|entry| entry.key == key && entry.committed_upload_key == commit_key)
        {
            self.touch_lru(pos);
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::OK, ERR_NONE));
        } else {
            self.ready_replies.push(KernelReply::ctl(req.request, service_status::FAILED, ERR_CTX_EVICTED));
        }
    }

    fn prepare_run_batch(&mut self, req: &ServiceRequest) -> Option<BatchJob> {
        let (Some(kernel_id), Some(item_count)) = (whole(req.a), whole(req.c)) else {
            self.ready_replies.push(KernelReply::batch_err(
                req.request,
                service_status::FAILED,
                ERR_INVALID_REQUEST,
                0,
            ));
            return None;
        };
        if req.values.len() < 8 {
            self.ready_replies.push(KernelReply::batch_err(
                req.request,
                service_status::FAILED,
                ERR_INVALID_REQUEST,
                kernel_id,
            ));
            return None;
        }
        let (Some(binding_hash), Some(geom_hash)) = (unpack_u64(&req.values[0..4]), unpack_u64(&req.values[4..8]))
        else {
            self.ready_replies.push(KernelReply::batch_err(
                req.request,
                service_status::FAILED,
                ERR_INVALID_REQUEST,
                kernel_id,
            ));
            return None;
        };
        let Some(manifest) = self.manifest(kernel_id).cloned() else {
            self.ready_replies.push(KernelReply::batch_err(
                req.request,
                service_status::FAILED,
                ERR_UNKNOWN_KERNEL,
                kernel_id,
            ));
            return None;
        };
        if manifest.binding_hash != binding_hash {
            self.ready_replies.push(KernelReply::batch_err(
                req.request,
                service_status::FAILED,
                ERR_BINDING_MISMATCH,
                kernel_id,
            ));
            return None;
        }
        let items = match decode_items(&manifest.in_schema, item_count as usize, &req.values[8..]) {
            Ok(items) => items,
            Err(code) => {
                self.ready_replies.push(KernelReply::batch_err(req.request, service_status::FAILED, code, kernel_id));
                return None;
            }
        };
        let ctx = if manifest.has_context() {
            let key = CtxKey { kernel_id, binding_hash, geom_hash };
            let Some(pos) = self.lru.iter().position(|e| e.key == key) else {
                self.ready_replies.push(KernelReply::batch_err(
                    req.request,
                    service_status::FAILED,
                    ERR_CTX_MISSING,
                    kernel_id,
                ));
                return None;
            };
            self.touch_lru(pos);
            let entry = &self.lru[pos];
            Some((entry.revision, entry.words.clone()))
        } else {
            None
        };
        Some(BatchJob {
            epoch: self.host_epoch,
            request_id: req.request,
            kernel_id,
            manifest,
            binding_hash,
            geom_hash,
            item_count,
            ctx,
            items,
        })
    }

    /// Splices bounded `request == 0` replies into `input` and appends live-only `CAP` at the tail.
    /// Returns the number of trailing live-only `CAP` events (`0` or `3`) to strip via
    /// [`strip_trailing_events`] before constructing `Recorded`.
    pub fn splice_replies(&mut self, input: &mut Vec<f32>) -> usize {
        let Some(base_count) = input.get(3).copied().and_then(whole).map(|v| v as usize) else {
            self.ready_replies.clear();
            return 0;
        };
        let end = FRAME_HEADER_FLOATS + base_count * EVENT_FLOATS;
        if end > input.len() {
            self.ready_replies.clear();
            return 0;
        }
        let available = MAX_EVENTS.saturating_sub(base_count);
        let cap_reserve = if self.pending_cap_announcement && available >= CAP_EVENTS { CAP_EVENTS } else { 0 };
        let reply_budget = available.saturating_sub(cap_reserve).min(MAX_KERNEL_REPLY_EVENTS);
        let mut events: Vec<[f32; EVENT_FLOATS]> = Vec::new();
        let mut used = 0usize;
        for reply in self.ready_replies.drain(..) {
            let needed = reply.event_count();
            if used + needed <= reply_budget {
                reply.encode_events(&mut events);
                used += needed;
            } else if reply.is_batch_ok && used + 2 <= reply_budget {
                let downgraded =
                    KernelReply::batch_err(reply.request_id, service_status::FAILED, ERR_EVENT_BUDGET, reply.kernel_id);
                downgraded.encode_events(&mut events);
                used += 2;
            }
        }
        if cap_reserve == CAP_EVENTS {
            events.extend_from_slice(&encode_cap_events(self.worker_count, self.host_epoch));
            self.pending_cap_announcement = false;
        }
        if !events.is_empty() {
            input.splice(end..end, events.iter().flatten().copied());
            input[3] = (base_count + events.len()) as f32;
        }
        cap_reserve
    }
}

#[cfg(test)]
mod revisions {
    use super::*;

    #[test]
    fn patches_are_isolated_and_commit_only_after_full_hash_validation() {
        let schema = WireSchema {
            kind: WireSchemaKind::VarF32,
            wire_tag: ValueType::F32,
            stride: 1,
            word_tags: vec![],
            schema_hash: 0,
        };
        let manifest = KernelManifest {
            id: 0,
            name: "test".into(),
            flags: crate::abi::KERNEL_FLAG_HAS_CONTEXT,
            in_schema: schema.clone(),
            out_schema: schema.clone(),
            ctx_schema: Some(schema),
            io_schema_hash: 0,
            impl_hash: 0,
            binding_hash: 7,
            ctx_export: None,
            clear_export: None,
        };
        let mut core = KernelCore::new(vec![manifest], 4096, 1);
        let old = [1.0f32, 2.0, 3.0].map(f32::to_bits);
        let new = [1.0f32, 4.0, 3.0].map(f32::to_bits);
        let base = fnv1a64_words(&old);
        let target = fnv1a64_words(&new);
        let key = CtxKey { kernel_id: 0, binding_hash: 7, geom_hash: base };
        core.insert_lru(key, Arc::from(old), (1, 1, 3)).unwrap();
        let held = core.lru[0].words.clone();
        let send = |core: &mut KernelCore, op, seq, hash, extra: &[f32]| {
            let mut values = pack_u64(1).to_vec();
            values.extend(pack_u64(hash));
            values.extend(pack_u64(7));
            values.extend(pack_u32(3));
            values.extend(extra);
            let request = ServiceRequest {
                request: 1,
                service: service::KERNEL,
                operation: op,
                a: 0.,
                b: seq,
                c: 0.,
                d: 0.,
                value_count: u32::try_from(values.len()).unwrap(),
                values,
            };
            core.submit(&[request], |_| unreachable!());
            whole(core.ready_replies.pop().unwrap().values[1]).unwrap()
        };
        let mut patch = pack_u64(base).to_vec();
        patch.extend([1., 4.]);
        assert_eq!(send(&mut core, kernel_op::CTX_BEGIN, 2., target, &patch), ERR_NONE);
        assert_eq!(core.lru.len(), 1);
        assert_eq!(send(&mut core, kernel_op::CTX_COMMIT, 2., target, &[]), ERR_NONE);
        assert_eq!(core.lru[1].words.as_ref(), new);
        assert_eq!(held.as_ref(), old);
        assert_eq!(send(&mut core, kernel_op::CTX_BEGIN, 3., 11, &patch), ERR_NONE);
        assert_eq!(send(&mut core, kernel_op::CTX_COMMIT, 3., 11, &[]), ERR_HASH_MISMATCH);
        assert_eq!(core.lru.len(), 2);
        patch[4] = 3.;
        assert_eq!(send(&mut core, kernel_op::CTX_BEGIN, 4., target, &patch), ERR_INVALID_REQUEST);
        patch[4] = 1.;
        core.clear_lru();
        assert_eq!(send(&mut core, kernel_op::CTX_BEGIN, 5., target, &patch), ERR_CTX_MISSING);
    }
}
