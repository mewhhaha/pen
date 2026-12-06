//! Browser Pen `service::KERNEL` (code 15) host service (`squid-lang/tasks/CONCURRENCY_VNEXT.md` §5.3).
//!
//! Protocol state, upload framing, LRU caching, and live-frame reply splicing live
//! in `pen_runtime::kernels::KernelCore`. This module owns only the `./guest.js` /
//! `./kernels.js` `BrowserKernelPool` async worker dispatch.

use std::collections::HashMap;

use js_sys::{Object, Promise, Reflect, Uint8Array, Uint32Array};
use pen_protocol::{ServiceRequest, service_status};
pub use pen_runtime::kernels::{has_kernel_requests, strip_trailing_events};
use pen_runtime::kernels::{
    BatchJob, ERR_EXECUTION_FAILED, ERR_OUTPUT_TOO_LARGE, ERR_TIMEOUT, ERR_UNAVAILABLE, KernelCore, KernelReply,
    encode_outputs,
};
use wasm_bindgen::{JsCast, prelude::*};
use wasm_bindgen_futures::{JsFuture, spawn_local};

#[wasm_bindgen(raw_module = "./guest.js")]
extern "C" {
    #[wasm_bindgen(catch, js_name = compileKernelModuleLazy)]
    fn compile_kernel_module_lazy(bytes: &Uint8Array) -> Result<Promise, JsValue>;

    #[wasm_bindgen(catch, js_name = openKernelPoolLazy)]
    fn open_kernel_pool_lazy(source: &JsValue, name: &str, config: &JsValue) -> Result<Promise, JsValue>;
}

#[wasm_bindgen]
extern "C" {
    type BrowserKernelPool;

    #[wasm_bindgen(method, catch, js_name = setContext)]
    fn set_context(this: &BrowserKernelPool, revision: f64, bytes: &Uint8Array) -> Result<Promise, JsValue>;

    #[wasm_bindgen(method, catch, js_name = runFixed)]
    fn run_fixed(this: &BrowserKernelPool, items: &Uint32Array) -> Result<Promise, JsValue>;

    #[wasm_bindgen(method, catch, js_name = runVariable)]
    fn run_variable(this: &BrowserKernelPool, items: &Uint32Array) -> Result<Promise, JsValue>;

    #[wasm_bindgen(method)]
    fn close(this: &BrowserKernelPool) -> Promise;
}

const WEB_BATCH_DEADLINE_MS: f64 = 500.0;

struct WebPoolSlot {
    pool: BrowserKernelPool,
    installed_revision: Option<u64>,
}

fn words_to_u8(words: &[u32]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(words.len() * 4);
    for &w in words {
        bytes.extend_from_slice(&w.to_le_bytes());
    }
    bytes
}

fn js_error_code(err: &JsValue) -> Option<String> {
    Reflect::get(err, &"code".into()).ok().and_then(|v| v.as_string())
}

fn browser_worker_count() -> usize {
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "clamped browser hardware concurrency")]
    web_sys::window().map(|w| w.navigator().hardware_concurrency().clamp(1.0, 4.0) as usize).unwrap_or(2)
}

pub struct WebKernelService {
    receipt: JsValue,
    core: KernelCore,
    pending_batches: Vec<BatchJob>,
    pools: HashMap<u32, WebPoolSlot>,
}

impl WebKernelService {
    pub async fn maybe_new(wasm_bytes: &[u8]) -> Option<Self> {
        let abi = pen_runtime::abi::read_abi(wasm_bytes).ok()?;
        if abi.kernels.is_empty() {
            return None;
        }
        let promise = compile_kernel_module_lazy(&Uint8Array::from(wasm_bytes)).ok()?;
        let receipt = JsFuture::from(promise).await.ok()?;
        let core = KernelCore::new(abi.kernels, abi.transport_budget as usize, browser_worker_count());
        Some(Self { receipt, core, pending_batches: Vec::new(), pools: HashMap::new() })
    }

    #[cfg_attr(not(feature = "devtools"), allow(dead_code))]
    pub async fn reload(&mut self, wasm_bytes: &[u8]) {
        self.close_all_pools();
        if let Ok(abi) = pen_runtime::abi::read_abi(wasm_bytes)
            && !abi.kernels.is_empty()
            && let Ok(promise) = compile_kernel_module_lazy(&Uint8Array::from(wasm_bytes))
            && let Ok(receipt) = JsFuture::from(promise).await
        {
            self.receipt = receipt;
            self.core.set_manifest(abi.kernels, abi.transport_budget as usize);
        } else {
            self.core.set_manifest(Vec::new(), self.core.transport_budget);
        }
        self.fence();
    }

    fn close_all_pools(&mut self) {
        for (_, slot) in self.pools.drain() {
            let promise = slot.pool.close();
            spawn_local(async move {
                let _ = JsFuture::from(promise).await;
            });
        }
    }

    pub fn fence(&mut self) {
        self.core.fence();
        self.pending_batches.clear();
    }

    pub fn submit(&mut self, requests: &[ServiceRequest]) {
        let pending = &mut self.pending_batches;
        self.core.submit(requests, |job| pending.push(job));
    }

    async fn ensure_pool(&mut self, kernel_id: u32, name: &str) -> Result<(), u32> {
        if self.pools.contains_key(&kernel_id) {
            return Ok(());
        }
        let config = Object::new();
        let workers_u32 = u32::try_from(self.core.worker_count).unwrap_or(1);
        let _ = Reflect::set(&config, &"workers".into(), &JsValue::from(workers_u32));
        let _ = Reflect::set(&config, &"deadlineMs".into(), &JsValue::from(WEB_BATCH_DEADLINE_MS));
        let _ = Reflect::set(&config, &"maxTotalOutputBytes".into(), &JsValue::from((2u32 << 20) as f64));
        let _ = Reflect::set(&config, &"maxPhysicalOutputBytes".into(), &JsValue::from((4u32 << 20) as f64));
        let promise = open_kernel_pool_lazy(&self.receipt, name, &config.into()).map_err(|_| ERR_UNAVAILABLE)?;
        let value = JsFuture::from(promise).await.map_err(|_| ERR_UNAVAILABLE)?;
        let pool: BrowserKernelPool = value.unchecked_into();
        self.pools.insert(kernel_id, WebPoolSlot { pool, installed_revision: None });
        Ok(())
    }

    async fn execute_batch(&mut self, job: BatchJob) -> KernelReply {
        if let Err(code) = self.ensure_pool(job.kernel_id, &job.manifest.name).await {
            return KernelReply::batch_err(job.request_id, service_status::UNAVAILABLE, code, job.kernel_id);
        }
        let mut faulted = false;
        let result: Result<Vec<u32>, u32> = async {
            if let Some((revision, ref words)) = job.ctx {
                let needs_install =
                    self.pools.get(&job.kernel_id).is_some_and(|s| s.installed_revision != Some(revision));
                if needs_install {
                    let bytes = words_to_u8(words);
                    let u8_arr = Uint8Array::from(bytes.as_slice());
                    let promise = self
                        .pools
                        .get(&job.kernel_id)
                        .unwrap()
                        .pool
                        .set_context(revision as f64, &u8_arr)
                        .map_err(|_| ERR_EXECUTION_FAILED)?;
                    if let Err(err) = JsFuture::from(promise).await {
                        let code = match js_error_code(&err).as_deref() {
                            Some("timeout") => ERR_TIMEOUT,
                            _ => ERR_EXECUTION_FAILED,
                        };
                        faulted = true;
                        return Err(code);
                    }
                    if let Some(slot) = self.pools.get_mut(&job.kernel_id) {
                        slot.installed_revision = Some(revision);
                    }
                }
            }
            let items_arr = Uint32Array::from(job.items.as_slice());
            let pool = &self.pools.get(&job.kernel_id).unwrap().pool;
            let promise =
                if job.manifest.variable_output() { pool.run_variable(&items_arr) } else { pool.run_fixed(&items_arr) }
                    .map_err(|_| ERR_EXECUTION_FAILED)?;
            match JsFuture::from(promise).await {
                Ok(val) => {
                    let arr = val.dyn_into::<Uint32Array>().unwrap_or_else(|v| Uint32Array::new(&v));
                    Ok(arr.to_vec())
                }
                Err(err) => {
                    let code = match js_error_code(&err).as_deref() {
                        Some("timeout") => {
                            faulted = true;
                            ERR_TIMEOUT
                        }
                        Some("output_budget_exceeded" | "single_item_output_overflow") => ERR_OUTPUT_TOO_LARGE,
                        _ => {
                            faulted = true;
                            ERR_EXECUTION_FAILED
                        }
                    };
                    Err(code)
                }
            }
        }
        .await;
        if faulted && let Some(slot) = self.pools.remove(&job.kernel_id) {
            let promise = slot.pool.close();
            spawn_local(async move {
                let _ = JsFuture::from(promise).await;
            });
        }
        match result {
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
            Err(code) => KernelReply::batch_err(job.request_id, service_status::FAILED, code, job.kernel_id),
        }
    }

    /// Awaits pending browser kernel batches for the current epoch, splices completed replies
    /// atomically within `MAX_EVENTS` and `65_536`, and appends live-only `CAP` at the tail.
    pub async fn join_live_kernels_async(&mut self, input: &mut Vec<f32>) -> usize {
        let batches = std::mem::take(&mut self.pending_batches);
        for batch in batches {
            let expected_epoch = batch.epoch;
            if crate::policy::kernel_epoch_valid(expected_epoch, self.core.host_epoch) {
                let reply = self.execute_batch(batch).await;
                if crate::policy::kernel_epoch_valid(expected_epoch, self.core.host_epoch) {
                    self.core.ready_replies.push(reply);
                }
            }
        }
        self.core.splice_replies(input)
    }
}

impl Drop for WebKernelService {
    fn drop(&mut self) {
        self.close_all_pools();
    }
}
