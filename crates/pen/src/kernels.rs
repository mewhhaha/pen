//! Native Pen `service::KERNEL` (code 15) host service (`squid-lang/tasks/CONCURRENCY_VNEXT.md` §5.3).
//!
//! Protocol state, upload framing, LRU caching, and live-frame reply splicing live
//! in `pen_runtime::kernels::KernelCore`. This module owns only the Wasmtime
//! background runner thread and per-kernel `KernelPool` lifecycle.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

#[cfg(all(test, feature = "compiler"))]
use pen_protocol::boundary::{EVENT_FLOATS, FRAME_HEADER_FLOATS};
use pen_protocol::{ServiceRequest, service_status};
#[cfg(all(test, feature = "compiler"))]
use pen_protocol::{kernel_op, service};
use pen_runtime::kernels::{
    BatchJob, ERR_EXECUTION_FAILED, ERR_OUTPUT_TOO_LARGE, ERR_TIMEOUT, ERR_UNAVAILABLE, KernelCore, KernelReply,
    encode_outputs,
};
#[cfg(all(test, feature = "compiler"))]
pub use pen_runtime::kernels::{
    CAP_EVENTS, ERR_NONE, ERR_STALE_EPOCH, REPLY_KIND_BATCH_OK, REPLY_KIND_CTL, fnv1a64_words,
};
pub use pen_runtime::kernels::{has_kernel_requests, strip_trailing_events};
#[cfg(test)]
use pen_runtime::kernels::{pack_u32, pack_u64, unpack_u32, unpack_u64};
use squid_host::GuestModule;
use squid_host::kernels::{KernelConfig, KernelError, KernelPool};

/// Per-batch deadline when running on an epoch-enabled worker engine (`dev_engine` / `--worker-deadlines`).
const BOUNDED_BATCH_DEADLINE: Duration = Duration::from_millis(500);

struct PoolSlot {
    pool: KernelPool,
    installed_revision: Option<u64>,
}

struct RunnerState {
    worker_engine: wasmtime::Engine,
    worker_module: GuestModule,
    worker_count: usize,
    has_deadlines: bool,
    module_generation: u64,
    pending_jobs: VecDeque<BatchJob>,
    active_jobs: usize,
    completed: Vec<(u64, KernelReply)>,
    shutdown: bool,
}

struct RunnerShared {
    active_epoch: AtomicU64,
    state: Mutex<RunnerState>,
    cvar: Condvar,
}

fn runner_loop(shared: Arc<RunnerShared>) {
    let mut pools: HashMap<u32, PoolSlot> = HashMap::new();
    let mut pools_generation = 0u64;
    loop {
        let (job, engine, module, worker_count, has_deadlines, generation) = {
            let mut state = shared.state.lock().unwrap();
            loop {
                if state.shutdown {
                    return;
                }
                if let Some(job) = state.pending_jobs.pop_front() {
                    state.active_jobs += 1;
                    break (
                        job,
                        state.worker_engine.clone(),
                        state.worker_module.clone(),
                        state.worker_count,
                        state.has_deadlines,
                        state.module_generation,
                    );
                }
                state = shared.cvar.wait(state).unwrap();
            }
        };
        if pools_generation != generation {
            pools.clear();
            pools_generation = generation;
        }
        let reply = if job.epoch != shared.active_epoch.load(Ordering::Acquire) {
            None
        } else {
            Some(execute_batch_job(&mut pools, &engine, &module, worker_count, has_deadlines, &job))
        };
        let mut state = shared.state.lock().unwrap();
        state.active_jobs -= 1;
        if let Some(reply) = reply
            && job.epoch == shared.active_epoch.load(Ordering::Acquire)
        {
            state.completed.push((job.epoch, reply));
        }
        shared.cvar.notify_all();
    }
}

fn execute_batch_job(
    pools: &mut HashMap<u32, PoolSlot>,
    engine: &wasmtime::Engine,
    module: &GuestModule,
    worker_count: usize,
    has_deadlines: bool,
    job: &BatchJob,
) -> KernelReply {
    let slot = match pools.entry(job.kernel_id) {
        std::collections::hash_map::Entry::Occupied(entry) => entry.into_mut(),
        std::collections::hash_map::Entry::Vacant(entry) => {
            let cfg = KernelConfig {
                workers: worker_count,
                deadline: if has_deadlines { Some(BOUNDED_BATCH_DEADLINE) } else { None },
                max_total_output_bytes: 2 << 20,
                max_physical_output_bytes: 4 << 20,
                ..KernelConfig::default()
            };
            match KernelPool::open(engine, module, &job.manifest.name, cfg) {
                Ok(pool) => entry.insert(PoolSlot { pool, installed_revision: None }),
                Err(_) => {
                    return KernelReply::batch_err(
                        job.request_id,
                        service_status::UNAVAILABLE,
                        ERR_UNAVAILABLE,
                        job.kernel_id,
                    );
                }
            }
        }
    };
    if let Some((revision, ref words)) = job.ctx
        && slot.installed_revision != Some(revision)
    {
        match slot.pool.set_context(revision, words) {
            Ok(()) => slot.installed_revision = Some(revision),
            Err(KernelError::Timeout) => {
                return KernelReply::batch_err(job.request_id, service_status::FAILED, ERR_TIMEOUT, job.kernel_id);
            }
            Err(_) => {
                return KernelReply::batch_err(
                    job.request_id,
                    service_status::FAILED,
                    ERR_EXECUTION_FAILED,
                    job.kernel_id,
                );
            }
        }
    }
    let raw = if job.manifest.variable_output() {
        slot.pool.run_variable(&job.items)
    } else {
        slot.pool.run_fixed(&job.items)
    };
    match raw {
        Ok(words) => match encode_outputs(&job.manifest.out_schema, job.item_count as usize, &words) {
            Ok(outputs) => KernelReply::batch_ok(
                job.request_id,
                job.kernel_id,
                job.binding_hash,
                job.geom_hash,
                job.item_count,
                outputs,
            ),
            Err(code) => KernelReply::batch_err(job.request_id, service_status::FAILED, code, job.kernel_id),
        },
        Err(KernelError::Timeout) => {
            KernelReply::batch_err(job.request_id, service_status::FAILED, ERR_TIMEOUT, job.kernel_id)
        }
        Err(KernelError::OutputBudgetExceeded { .. } | KernelError::SingleItemOutputOverflow { .. }) => {
            KernelReply::batch_err(job.request_id, service_status::FAILED, ERR_OUTPUT_TOO_LARGE, job.kernel_id)
        }
        Err(_) => KernelReply::batch_err(job.request_id, service_status::FAILED, ERR_EXECUTION_FAILED, job.kernel_id),
    }
}

fn default_worker_count() -> usize {
    if let Ok(raw) = std::env::var("PEN_KERNEL_WORKERS")
        && let Ok(parsed) = raw.trim().parse::<usize>()
    {
        return parsed.min(16);
    }
    std::thread::available_parallelism().map_or(2, |n| n.get().clamp(1, 8))
}

fn env_kernels_enabled() -> bool {
    std::env::var_os("PEN_KERNELS").is_none_or(|v| v != "0" && v != "false")
}

pub struct KernelService {
    core: KernelCore,
    runner_shared: Arc<RunnerShared>,
    runner_thread: Option<JoinHandle<()>>,
}

impl KernelService {
    /// Creates a `KernelService` iff `PEN_KERNELS != 0` and `worker_module` declares
    /// at least one `#kernel`.
    pub fn maybe_new(worker_engine: wasmtime::Engine, worker_module: GuestModule, has_deadlines: bool) -> Option<Self> {
        if !env_kernels_enabled() {
            return None;
        }
        let abi = worker_module.abi();
        if abi.kernels.is_empty() {
            return None;
        }
        let worker_count = default_worker_count();
        Some(Self::new_with_workers(worker_engine, worker_module, has_deadlines, worker_count))
    }

    pub fn new_with_workers(
        worker_engine: wasmtime::Engine,
        worker_module: GuestModule,
        has_deadlines: bool,
        worker_count: usize,
    ) -> Self {
        let abi = worker_module.abi();
        let core = KernelCore::new(abi.kernels.clone(), abi.transport_budget as usize, worker_count);
        let runner_shared = Arc::new(RunnerShared {
            active_epoch: AtomicU64::new(core.host_epoch),
            state: Mutex::new(RunnerState {
                worker_engine,
                worker_module,
                worker_count,
                has_deadlines,
                module_generation: 1,
                pending_jobs: VecDeque::new(),
                active_jobs: 0,
                completed: Vec::new(),
                shutdown: false,
            }),
            cvar: Condvar::new(),
        });
        let runner_for_thread = runner_shared.clone();
        let runner_thread = std::thread::Builder::new()
            .name("pen-kernel-service".to_owned())
            .spawn(move || runner_loop(runner_for_thread))
            .ok();
        Self { core, runner_shared, runner_thread }
    }

    #[cfg(all(test, feature = "compiler"))]
    pub fn host_epoch(&self) -> u64 {
        self.core.host_epoch
    }

    /// Replaces the worker module after a hot reload or packaged-worker upgrade.
    pub fn reload(&mut self, worker_engine: wasmtime::Engine, worker_module: GuestModule, has_deadlines: bool) {
        self.core.set_manifest(worker_module.abi().kernels.clone(), worker_module.abi().transport_budget as usize);
        {
            let mut state = self.runner_shared.state.lock().unwrap();
            state.worker_engine = worker_engine;
            state.worker_module = worker_module;
            state.has_deadlines = has_deadlines;
            state.module_generation += 1;
            state.pending_jobs.clear();
            state.completed.clear();
        }
        self.fence();
    }

    /// Fences all ephemeral kernel state without touching canonical services.
    pub fn fence(&mut self) {
        let epoch = self.core.fence();
        self.runner_shared.active_epoch.store(epoch, Ordering::Release);
        let mut state = self.runner_shared.state.lock().unwrap();
        state.pending_jobs.clear();
        state.completed.clear();
    }

    /// Processes a live frame's `service::KERNEL` requests: `CTX_*` synchronously and
    /// `RUN_BATCH` dispatched onto the background runner thread (overlapping GPU render).
    pub fn submit(&mut self, requests: &[ServiceRequest]) {
        let mut batch_jobs = Vec::new();
        self.core.submit(requests, |job| batch_jobs.push(job));
        if !batch_jobs.is_empty() {
            let mut state = self.runner_shared.state.lock().unwrap();
            state.pending_jobs.extend(batch_jobs);
            self.runner_shared.cvar.notify_all();
        }
    }

    fn join_in_flight(&mut self) {
        let mut state = self.runner_shared.state.lock().unwrap();
        while !state.pending_jobs.is_empty() || state.active_jobs > 0 {
            state = self.runner_shared.cvar.wait(state).unwrap();
        }
        let epoch = self.core.host_epoch;
        for (reply_epoch, reply) in state.completed.drain(..) {
            if reply_epoch == epoch {
                self.core.ready_replies.push(reply);
            }
        }
    }

    /// Joins completed current-epoch `RUN_BATCH` replies, atomically splices bounded `request == 0`
    /// replies into `input` AFTER `mods.frame`, and appends live-only `CAP` at the tail when due.
    pub fn splice_live_events(&mut self, input: &mut Vec<f32>) -> usize {
        self.join_in_flight();
        self.core.splice_replies(input)
    }
}

impl Drop for KernelService {
    fn drop(&mut self) {
        self.runner_shared.active_epoch.fetch_add(1, Ordering::Release);
        {
            let mut state = self.runner_shared.state.lock().unwrap();
            state.shutdown = true;
            state.pending_jobs.clear();
            self.runner_shared.cvar.notify_all();
        }
        if let Some(handle) = self.runner_thread.take() {
            let _ = handle.join();
        }
    }
}

#[cfg(all(test, feature = "compiler"))]
#[path = "kernels_law6_tests.rs"]
mod kernels_law6_tests;

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "compiler")]
    use pen_protocol::boundary::encode_frame;
    #[cfg(feature = "compiler")]
    use pen_protocol::{Frame, Viewport};

    #[cfg(feature = "compiler")]
    fn dummy_service_from_squid(source: &str) -> Option<KernelService> {
        let squid_root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../squid-lang");
        let squidc = std::env::var_os("SQUIDC")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| squid_root.join("compiler-goose/build/squidc-goose"));
        let prelude = squid_root.join("std/prelude.sq");
        if !squidc.is_file() || !prelude.is_file() {
            crate::fixtures::missing("kernel service Squid test needs squidc-goose and sibling squid-lang checkout");
            return None;
        }
        let tmp = std::env::temp_dir().join(format!("pen-kernel-svc-test-{}.sq", std::process::id()));
        let wasm_path = tmp.with_extension("wasm");
        std::fs::write(&tmp, source).unwrap();
        let status = std::process::Command::new(&squidc)
            .args(["build", tmp.to_str().unwrap(), wasm_path.to_str().unwrap(), "--prelude", prelude.to_str().unwrap()])
            .status()
            .unwrap();
        assert!(status.success(), "squidc failed");
        let wasm = std::fs::read(&wasm_path).unwrap();
        let _ = std::fs::remove_file(&tmp);
        let _ = std::fs::remove_file(&wasm_path);
        let engine = squid_host::engine().unwrap();
        let module = GuestModule::new(&engine, &wasm, None).unwrap();
        Some(KernelService::new_with_workers(engine, module, false, 2))
    }

    #[cfg(feature = "compiler")]
    fn req(id: u32, op: u32, a: f32, b: f32, c: f32, d: f32, values: Vec<f32>) -> ServiceRequest {
        ServiceRequest {
            request: id,
            service: service::KERNEL,
            operation: op,
            a,
            b,
            c,
            d,
            value_count: u32::try_from(values.len()).unwrap(),
            values,
        }
    }

    #[test]
    fn pack_unpack_round_trips_full_u32_and_u64_ranges() {
        for seq in [1u32, 0xffff, 0x1_0000, 16_777_215, 16_777_216, 0xdead_beef, u32::MAX] {
            let [lo, hi] = pack_u32(seq);
            assert_eq!(unpack_u32(lo, hi), Some(seq));
        }
        for hash in [0u64, 1, 0xcbf29ce484222325, 0x1234_5678_9abc_def0, u64::MAX] {
            let words = pack_u64(hash);
            assert_eq!(unpack_u64(&words), Some(hash));
        }
    }

    #[cfg(feature = "compiler")]
    #[test]
    fn context_upload_lru_retry_fence_and_cap_strip_contract() {
        let src = r#"
func prep (ctx: #[F32]): #[F32] =>
  if ctx.length >= 2:
    return #[ctx[0], ctx[1]]
  return #[0.0, 0.0]
func run_item (ctx: #[F32]) -> (x: F32): #[F32] =>
  if ctx.length >= 2:
    return #[x + ctx[0], x + ctx[1]]
  return #[x, x]
#kernel const scale_ctx: Kernel [#[F32], F32, #[F32]] = { prepare: prep, run: run_item }
"#;
        let Some(mut svc) = dummy_service_from_squid(src) else {
            return;
        };
        let manifest = svc.core.kernels[0].clone();
        let frame = Frame { timestamp: 0.0, viewport: Viewport { width: 640, height: 480 }, events: vec![] };
        let mut input0 = encode_frame(&frame, 1.0 / 60.0, &[]).unwrap();
        let cap = svc.splice_live_events(&mut input0);
        assert_eq!(cap, CAP_EVENTS);
        assert_eq!(input0[3], 3.0);
        assert_eq!(input0[FRAME_HEADER_FLOATS + 2], 0.0, "CAP uses request == 0");
        assert_eq!(input0[FRAME_HEADER_FLOATS + 3], 0.0, "CAP uses value == 0.0");
        strip_trailing_events(&mut input0, cap);
        assert_eq!(input0[3], 0.0, "live-only CAP stripped before Recorded");
        assert_eq!(input0.len(), FRAME_HEADER_FLOATS);

        // Upload context under high 32-bit upload_seq (> 16,777,215!)
        let ctx_floats = vec![10.0f32, 20.0f32];
        let ctx_words: Vec<u32> = ctx_floats.iter().map(|f| f.to_bits()).collect();
        let geom_hash = fnv1a64_words(&ctx_words);
        let seq = 0x0102_0304u32;
        let [seq_lo, seq_hi] = pack_u32(seq);
        let [w_lo, w_hi] = pack_u32(u32::try_from(ctx_floats.len()).unwrap());
        let epoch_w = pack_u64(svc.host_epoch());
        let geom_w = pack_u64(geom_hash);
        let bind_w = pack_u64(manifest.binding_hash);
        let mut begin_vals = Vec::new();
        begin_vals.extend_from_slice(&epoch_w);
        begin_vals.extend_from_slice(&geom_w);
        begin_vals.extend_from_slice(&bind_w);
        begin_vals.extend_from_slice(&[w_lo, w_hi]);
        let mut chunk_vals = epoch_w.to_vec();
        chunk_vals.extend_from_slice(&ctx_floats);
        svc.submit(&[
            req(1, kernel_op::CTX_BEGIN, 0.0, seq_lo, 1.0, seq_hi, begin_vals.clone()),
            req(2, kernel_op::CTX_CHUNK, 0.0, seq_lo, 0.0, seq_hi, chunk_vals),
            req(3, kernel_op::CTX_COMMIT, 0.0, seq_lo, 1.0, seq_hi, begin_vals.clone()),
            // Idempotent lost-ack CTX_COMMIT retry while live in LRU:
            req(4, kernel_op::CTX_COMMIT, 0.0, seq_lo, 1.0, seq_hi, begin_vals),
        ]);
        let mut input1 = encode_frame(&frame, 1.0 / 60.0, &[]).unwrap();
        assert_eq!(svc.splice_live_events(&mut input1), 0);
        // 4 CTL replies * 2 events each = 8 events
        assert_eq!(input1[3], 8.0);
        for i in 0..4 {
            let base = FRAME_HEADER_FLOATS + i * 2 * EVENT_FLOATS;
            assert_eq!(input1[base + 1], service_status::OK as f32, "reply {i} status OK");
            assert_eq!(input1[base + 2], 0.0, "request == 0");
            assert_eq!(input1[base + 3], (i + 1) as f32, "value == kernel_req_id");
            assert_eq!(input1[base + EVENT_FLOATS + 2], REPLY_KIND_CTL);
            assert_eq!(input1[base + EVENT_FLOATS + 3], ERR_NONE as f32);
        }

        // RUN_BATCH with 2 items -> [1.0, 2.0] => [[11.0, 21.0], [12.0, 22.0]]
        let mut run_vals = Vec::new();
        run_vals.extend_from_slice(&bind_w);
        run_vals.extend_from_slice(&geom_w);
        run_vals.extend_from_slice(&[1.0, 2.0]);
        svc.submit(&[req(5, kernel_op::RUN_BATCH, 0.0, 0.0, 2.0, 0.0, run_vals)]);
        let mut input2 = encode_frame(&frame, 1.0 / 60.0, &[]).unwrap();
        assert_eq!(svc.splice_live_events(&mut input2), 0);
        // Header (13) + row0 (1+2=3) + row1 (1+2=3) = 19 floats => 1 + ceil(19/3) = 8 events
        assert_eq!(input2[3], 8.0);
        assert_eq!(input2[FRAME_HEADER_FLOATS + 1], service_status::OK as f32);
        assert_eq!(input2[FRAME_HEADER_FLOATS + 3], 5.0);
        assert_eq!(input2[FRAME_HEADER_FLOATS + 4], 19.0);
        let mut unpacked = Vec::new();
        for ev in 1..8 {
            let off = FRAME_HEADER_FLOATS + ev * EVENT_FLOATS;
            unpacked.extend_from_slice(&input2[off + 2..off + 5]);
        }
        unpacked.truncate(19);
        assert_eq!(unpacked[0], REPLY_KIND_BATCH_OK);
        assert_eq!(unpack_u64(&unpacked[3..7]), Some(manifest.binding_hash));
        assert_eq!(unpack_u64(&unpacked[7..11]), Some(geom_hash));
        assert_eq!(unpack_u32(unpacked[11], unpacked[12]), Some(2));
        assert_eq!(&unpacked[13..], &[2.0, 11.0, 21.0, 2.0, 12.0, 22.0]);

        // Fence bumps epoch, re-arms CAP, rejects stale epoch CTX_BEGIN while keeping LRU!
        svc.fence();
        assert_eq!(svc.host_epoch(), 2);
        let mut stale_vals = Vec::new();
        stale_vals.extend_from_slice(&epoch_w); // old epoch 1
        stale_vals.extend_from_slice(&geom_w);
        stale_vals.extend_from_slice(&bind_w);
        stale_vals.extend_from_slice(&[w_lo, w_hi]);
        svc.submit(&[req(6, kernel_op::CTX_BEGIN, 0.0, 1.0, 1.0, 0.0, stale_vals)]);
        let mut input3 = encode_frame(&frame, 1.0 / 60.0, &[]).unwrap();
        let cap3 = svc.splice_live_events(&mut input3);
        assert_eq!(cap3, CAP_EVENTS);
        assert_eq!(input3[3], 5.0); // 2 CTL + 3 CAP
        assert_eq!(input3[FRAME_HEADER_FLOATS + 1], service_status::FAILED as f32);
        assert_eq!(input3[FRAME_HEADER_FLOATS + EVENT_FLOATS + 3], ERR_STALE_EPOCH as f32);
        strip_trailing_events(&mut input3, cap3);
        assert_eq!(input3[3], 2.0);
    }
}
