//! ABI 8 pure batches. Each lane runs on an isolated copy of the suspended
//! invocation. No guest pointer, capability or mutable store crosses threads.
use super::*;
use rayon::prelude::*;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicUsize, Ordering};
use wasmtime::{InstancePre, Ref};

const IMPORT: &str = "squid:par";
const DISPATCH: &str = "dispatch";
const RUN: &str = "squid:par_run";
const TABLE: &str = "pen:par:table";
const MEMORY: &str = "pen:par:memory";
const GLOBAL: &str = "pen:par:global:";
const MAX_COPIES: usize = 16 * 1024 * 1024;

#[cfg(feature = "compiler")]
pub(super) fn imported(wasm: &[u8]) -> Result<bool> {
    use wasmparser::{Parser, Payload};
    for section in Parser::new(0).parse_all(wasm) {
        match section? {
            Payload::ImportSection(imports) => {
                for import in imports.into_imports() {
                    let import = import?;
                    if import.module == IMPORT && import.name == DISPATCH {
                        return Ok(true);
                    }
                }
            }
            Payload::FunctionSection(_) | Payload::CodeSectionStart { .. } => break,
            _ => {}
        }
    }
    Ok(false)
}

// Squid keeps the worker table and runtime globals private. Expose them
// only inside the native artifact. Keep all function bodies and indices
// intact and derive the ABI, images and network fingerprint from the input.
#[cfg(feature = "compiler")]
pub(super) fn prepare(wasm: &[u8]) -> Result<std::borrow::Cow<'_, [u8]>> {
    use wasm_encoder::{ExportKind, ExportSection, RawSection, reencode::Reencode};
    use wasmparser::{Parser, Payload};
    if !imported(wasm)? {
        return Ok(wasm.into());
    }
    let mut globals = Vec::new();
    let mut table = false;
    let mut memory = false;
    let mut output = wasm_encoder::Module::new();
    for payload in Parser::new(0).parse_all(wasm) {
        let payload = payload?;
        match &payload {
            Payload::StartSection { .. } => return Ok(wasm.into()),
            Payload::TableSection(tables) => {
                if let Some(first) = tables.clone().into_iter().next() {
                    table = first?.ty.element_type.is_func_ref();
                }
            }
            Payload::MemorySection(section) => memory = section.count() == 1,
            Payload::GlobalSection(section) => {
                for (i, global) in section.clone().into_iter().enumerate() {
                    let ty = global?.ty;
                    if ty.mutable {
                        if ty.content_type.is_reference_type() {
                            return Ok(wasm.into());
                        }
                        globals.push(u32::try_from(i)?);
                    }
                }
            }
            Payload::ExportSection(section) if table && memory => {
                let mut exports = ExportSection::new();
                wasm_encoder::reencode::RoundtripReencoder.parse_export_section(&mut exports, section.clone())?;
                exports.export(TABLE, ExportKind::Table, 0).export(MEMORY, ExportKind::Memory, 0);
                for id in &globals {
                    exports.export(&format!("{GLOBAL}{id}"), ExportKind::Global, *id);
                }
                output.section(&exports);
                continue;
            }
            _ => {}
        }
        if let Some((id, range)) = payload.as_section() {
            output.section(&RawSection { id, data: &wasm[usize::try_from(range.start)?..usize::try_from(range.end)?] });
        }
    }
    Ok(output.finish().into())
}

pub(super) fn validate(module: &Module, import: &wasmtime::ImportType<'_>) -> Result<bool> {
    if import.module() != IMPORT || import.name() != DISPATCH {
        return Ok(false);
    }
    let matches = |ty: &FuncType| {
        ty.params().len() == 1
            && ty.params().next().unwrap().is_i32()
            && ty.results().len() == 1
            && ty.results().next().unwrap().is_i32()
    };
    ensure!(import.ty().func().is_some_and(matches), "invalid_abi: invalid parallel dispatch signature");
    ensure!(
        module.get_export(RUN).is_some_and(|ty| ty.func().is_some_and(matches)),
        "invalid_abi: missing or invalid squid:par_run"
    );
    Ok(true)
}

fn sequential(mut caller: Caller<'_, State>, pointer: i32) -> wasmtime::Result<i32> {
    run_local(&mut caller, pointer)
}

fn run_local(caller: &mut Caller<'_, State>, pointer: i32) -> wasmtime::Result<i32> {
    let run = caller
        .get_export(RUN)
        .and_then(|item| item.into_func())
        .ok_or_else(|| wasmtime::Error::msg("missing squid:par_run"))?;
    run.typed::<i32, i32>(&*caller)?.call(caller, pointer)
}

pub(super) fn link(linker: &mut Linker<State>, module: &Module, allow: bool) -> Result<()> {
    if !module.imports().any(|i| i.module() == IMPORT && i.name() == DISPATCH) {
        return Ok(());
    }
    let configured = std::env::var("SQUID_THREADS").ok().and_then(|n| n.parse::<usize>().ok());
    let threads =
        configured.unwrap_or_else(|| std::thread::available_parallelism().map_or(1, usize::from).min(8)).clamp(1, 32);
    if !allow || threads == 1 || module.engine().get_consume_fuel() || module.get_export(TABLE).is_none() {
        linker.func_wrap(IMPORT, DISPATCH, sequential)?;
        return Ok(());
    }
    static POOL: OnceLock<Option<rayon::ThreadPool>> = OnceLock::new();
    let Some(pool) = POOL.get_or_init(|| {
        rayon::ThreadPoolBuilder::new()
            .num_threads(threads)
            .stack_size(GUEST_STACK_BYTES + (2 << 20))
            .thread_name(|id| format!("squid-par-{id}"))
            .build()
            .ok()
    }) else {
        linker.func_wrap(IMPORT, DISPATCH, sequential)?;
        return Ok(());
    };
    let mut isolated = Linker::<State>::new(module.engine());
    isolated.func_wrap(IMPORT, DISPATCH, sequential)?;
    isolated.define_unknown_imports_as_traps(module)?;
    let template = isolated.instantiate_pre(module)?;
    let globals: Vec<_> =
        module.exports().filter(|e| e.name().starts_with(GLOBAL)).map(|e| e.name().to_owned()).collect();
    linker.func_wrap(IMPORT, DISPATCH, move |mut caller: Caller<'_, State>, pointer: i32| {
        let memory = caller
            .get_export(MEMORY)
            .and_then(|item| item.into_memory())
            .ok_or_else(|| wasmtime::Error::msg("missing parallel memory"))?;
        let mut header = [0; 16];
        memory.read(&caller, pointer.cast_unsigned() as usize, &mut header)?;
        let word = |i: usize| u32::from_le_bytes(header[i..i + 4].try_into().unwrap());
        let slot = word(0);
        let count = word(8) as usize;
        let threads = pool.current_num_threads().min(count);
        let size = memory.data_size(&caller);
        // Lazy-use workers have one chunk per expression. Keep range kernels
        // and reductions on the compiler's own partitioner.
        if !(2..=32).contains(&count)
            || word(4) != word(8)
            || size > MAX_COPIES / threads
            || caller.data().probe.is_some()
        {
            return sequential(caller, pointer);
        }
        let Some(plan) = Transfers::read(memory.data(&caller), pointer.cast_unsigned() as usize, word(12), count)
        else {
            return sequential(caller, pointer);
        };
        // A single call site can alternate between small and large inputs.
        // Compare wall times within the same transfer size class. Explicit
        // thread settings bypass both sampling and admission control.
        static BUSY: AtomicUsize = AtomicUsize::new(0);
        let mut lease = None;
        let replicas = &caller.data().parallel.replicas;
        let cold = replicas.len() < threads || replicas[0].memory.data_size(&replicas[0].store) != size;
        let sample = if configured.is_none() {
            let copied: usize = plan.inputs.iter().map(std::ops::Range::len).sum();
            let key = (slot, copied.max(1).ilog2());
            let overhead = Duration::from_micros(60 + (copied * threads / 4096) as u64);
            let timing = caller.data_mut().parallel.timing.entry(key).or_default();
            // The pool is already provisioned for this guest. A new size
            // class can try it after just one local measurement.
            timing.confirmed |= !cold;
            let dispatch = timing.dispatch(overhead, threads);
            if dispatch {
                lease = Lanes::acquire(&BUSY, threads, pool.current_num_threads());
            }
            if lease.is_none() {
                let started = Instant::now();
                let result = run_local(&mut caller, pointer)?;
                // A saturated pool says nothing about local execution cost.
                if !dispatch {
                    caller.data_mut().parallel.timing.get_mut(&key).unwrap().local(started.elapsed());
                }
                return Ok(result);
            }
            Some((key, Instant::now()))
        } else {
            None
        };
        let mut replicas = std::mem::take(&mut caller.data_mut().parallel.replicas);
        let batch = Batch::capture(&mut caller, memory, &globals, pointer, slot, count, threads)
            .map_err(wasmtime::Error::from_anyhow)?;
        let result = batch.run(&template, &globals, pool, &mut replicas, &plan);
        drop(lease);
        match result {
            Ok(()) => {
                plan.merge(memory.data_mut(&mut caller), &replicas[..threads]);
                if let Some((key, started)) = sample {
                    caller.data_mut().parallel.timing.get_mut(&key).unwrap().workers(started.elapsed(), cold);
                }
                caller.data_mut().parallel.replicas = replicas;
                Ok(0)
            }
            Err(error) if matches!(error.downcast_ref::<Trap>(), Some(Trap::Interrupt)) => {
                Err(wasmtime::Error::from_anyhow(error))
            }
            // The parent is pristine. Replay in source order for precise trap provenance.
            Err(_) => {
                if let Some((key, _)) = sample {
                    caller.data_mut().parallel.timing.get_mut(&key).unwrap().back_off();
                }
                sequential(caller, pointer)
            }
        }
    })?;
    Ok(())
}

#[derive(Default)]
pub(super) struct Cache {
    replicas: Vec<Replica>,
    timing: std::collections::HashMap<(u32, u32), Timing>,
}

// Reserve a whole batch or execute locally. Never queue another guest
// behind a full pool. The counter protects no guest data.
struct Lanes<'a>(&'a AtomicUsize, usize);

impl<'a> Lanes<'a> {
    fn acquire(busy: &'a AtomicUsize, lanes: usize, capacity: usize) -> Option<Self> {
        busy.try_update(Ordering::Relaxed, Ordering::Relaxed, |used| (used + lanes <= capacity).then_some(used + lanes))
            .ok()
            .map(|_| Self(busy, lanes))
    }
}

impl Drop for Lanes<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(self.1, Ordering::Relaxed);
    }
}

#[derive(Default)]
struct Timing {
    serial: Duration,
    confirmed: bool,
    runs: u8,
    misses: u8,
    cooldown: u8,
}

impl Timing {
    fn dispatch(&self, overhead: Duration, threads: usize) -> bool {
        // Even perfect load balancing can save only (N - 1) / N of
        // serial work. Do not start replicas unless that pays for dispatch.
        let saving = self.serial - self.serial / u32::try_from(threads).expect("pool capped at 32 threads");
        self.confirmed && saving > overhead && self.cooldown == 0 && self.runs < 31
    }

    fn local(&mut self, elapsed: Duration) {
        self.runs = 0;
        self.cooldown = self.cooldown.saturating_sub(1);
        // One preempted first call should not pay for cold replicas on the next.
        self.serial = if self.serial.is_zero() {
            elapsed
        } else if !self.confirmed {
            self.confirmed = true;
            self.serial.min(elapsed)
        } else {
            (self.serial + elapsed.min(self.serial * 2)) / 2
        };
    }

    fn workers(&mut self, elapsed: Duration, cold: bool) {
        self.runs += 1;
        // Allow one replica setup per sampling period. Repeated memory
        // growth is a real cost and participates in the comparison.
        if cold && self.runs == 1 {
            return;
        }
        // Require a margin over serial and tolerate a single slow wakeup.
        if elapsed < self.serial - self.serial / 20 {
            self.misses = 0;
        } else {
            self.misses += 1;
            if self.misses == 2 {
                self.back_off();
            }
        }
    }

    fn back_off(&mut self) {
        self.misses = 0;
        self.cooldown = 16;
    }
}

struct Batch<'a> {
    bytes: &'a [u8],
    globals: Vec<Val>,
    pointer: i32,
    slot: u32,
    count: usize,
    threads: usize,
    resumed: Option<Instant>,
    deadline: Option<DeadlineMode>,
}

struct Replica {
    store: Store<State>,
    memory: Memory,
    table: wasmtime::Table,
    globals: Vec<Global>,
}

impl Replica {
    fn new(template: &InstancePre<State>, names: &[String], bytes: usize) -> Result<Self> {
        let mut store = Store::new(
            template.module().engine(),
            State { limiter: MemoryTrackerLimiter::new(Some(Limits { memory: bytes })), ..State::default() },
        );
        store.limiter(|s| &mut s.limiter);
        store.epoch_deadline_callback(deadline_reached);
        store.set_epoch_deadline(1);
        let instance = template.instantiate(&mut store)?;
        let memory = instance.get_memory(&mut store, MEMORY).context("missing parallel memory")?;
        let pages = u64::try_from(bytes / 65536)?;
        let initial = memory.size(&store);
        if pages > initial {
            memory.grow(&mut store, pages - initial)?;
        }
        let globals = names
            .iter()
            .map(|name| instance.get_global(&mut store, name).context("missing parallel global"))
            .collect::<Result<_>>()?;
        let table = instance.get_table(&mut store, TABLE).context("missing worker table")?;
        Ok(Self { store, memory, globals, table })
    }

    fn run(&mut self, batch: &Batch<'_>, lane: usize, plan: &Transfers) -> Result<()> {
        self.store.data_mut().resumed = batch.resumed;
        self.store.data_mut().deadline_mode = batch.deadline;
        self.store.set_epoch_deadline(1);
        let dest = self.memory.data_mut(&mut self.store);
        for range in &plan.inputs {
            dest[range.clone()].copy_from_slice(&batch.bytes[range.clone()]);
        }
        for (global, value) in self.globals.iter().zip(&batch.globals) {
            global.set(&mut self.store, *value)?;
        }
        let Some(Ref::Func(Some(func))) = self.table.get(&mut self.store, u64::from(batch.slot)) else {
            bail!("invalid parallel worker slot");
        };
        let worker = func.typed::<(i32, i32, i32, i32), i32>(&self.store)?;
        for index in (lane..batch.count).step_by(batch.threads) {
            let k = i32::try_from(index)?;
            ensure!(worker.call(&mut self.store, (k, k, k + 1, batch.pointer))? == 0, "parallel worker failed");
        }
        Ok(())
    }
}

impl<'a> Batch<'a> {
    fn capture(
        caller: &'a mut Caller<'_, State>,
        memory: Memory,
        names: &[String],
        pointer: i32,
        slot: u32,
        count: usize,
        threads: usize,
    ) -> Result<Self> {
        let mut globals = Vec::with_capacity(names.len());
        for name in names {
            let global = caller.get_export(name).and_then(|item| item.into_global()).context("missing global")?;
            globals.push(global.get(&mut *caller));
        }
        Ok(Self {
            bytes: memory.data(&*caller),
            globals,
            pointer,
            slot,
            count,
            threads,
            resumed: caller.data().resumed,
            deadline: caller.data().deadline_mode,
        })
    }

    fn run(
        &self,
        template: &InstancePre<State>,
        names: &[String],
        pool: &rayon::ThreadPool,
        replicas: &mut Vec<Replica>,
        plan: &Transfers,
    ) -> Result<()> {
        if replicas.first().is_some_and(|r| r.memory.data_size(&r.store) != self.bytes.len()) {
            replicas.clear();
        }
        while replicas.len() < self.threads {
            replicas.push(Replica::new(template, names, self.bytes.len())?);
        }
        let results = &mut replicas[..self.threads];
        pool.install(|| results.par_iter_mut().enumerate().try_for_each(|(i, r)| r.run(self, i, plan)))
    }
}

// Squid SQ2 layout, emitted by direct/function_batch.goose. All offsets are
// relative to the suspended descriptor. Resolve handles afresh on each call.
// Invalid plans leave the parent untouched and take the serial helper.
struct Transfers {
    inputs: Vec<std::ops::Range<usize>>,
    results: Vec<std::ops::Range<usize>>,
}

impl Transfers {
    fn read(bytes: &[u8], base: usize, layout: u32, count: usize) -> Option<Self> {
        if layout >> 16 != 0x5312 {
            return None;
        }
        let word = |at: usize| {
            let raw = bytes.get(at..)?.first_chunk::<4>()?;
            Some(u32::from_le_bytes(*raw) as usize)
        };
        let end = base.checked_add((layout & 0xffff) as usize)?;
        let directory = word(end)?;
        let spans = word(end.checked_add(4)?)?;
        let mut cursor = end.checked_add(8)?;
        let mut offsets = Vec::with_capacity(count + 1);
        for _ in 0..count {
            let offset = word(cursor)?;
            if offset < 16 || offset % 8 != 0 {
                return None;
            }
            offsets.push(base.checked_add(offset)?);
            cursor += 4;
        }
        offsets.push(end);
        let mut results = Vec::with_capacity(count);
        for pair in offsets.windows(2) {
            if pair[0] >= pair[1] {
                return None;
            }
            results.push(pair[0]..pair[1]);
        }
        let mut inputs = Vec::new();
        if spans == u32::MAX as usize {
            inputs.push(0..bytes.len());
        } else if spans > 32 {
            return None;
        } else {
            inputs.push(base..end);
            for _ in 0..spans {
                let capture = base.checked_add(word(cursor)?)?;
                let step = word(cursor + 4)?;
                cursor += 8;
                let view = step & 0x8000_0000 != 0;
                let stride = step & 0x7fff_ffff;
                if stride == 0 || capture < base + 16 || capture.checked_add(if view { 16 } else { 8 })? > offsets[0] {
                    return None;
                }
                // A handle holds the place of its owner entry in bytes: the
                // directory has the 4 KiB block, which has the 16-byte entry.
                // The worker checks the generation and bounds using these
                // same copied words.
                let slot = word(capture)?;
                let dir = directory.checked_add((slot >> 12) * 4)?;
                let owner = word(dir)?.checked_add(slot & 0xff0)?;
                let data = word(owner)?;
                let length = word(owner + 4)?;
                if word(owner + 12)? != word(capture + 4)? {
                    return None;
                }
                let (start, len) = if view { (word(capture + 8)?, word(capture + 12)?) } else { (0, length) };
                if start.checked_add(len)? > length {
                    return None;
                }
                let first = data.checked_add(start.checked_mul(stride)?)?;
                let last = first.checked_add(len.checked_mul(stride)?)?;
                bytes.get(first..last)?;
                inputs.extend([dir..dir + 4, owner..owner + 16, first..last]);
            }
        }
        // Views can overlap, or share an owner. Copy the union only once.
        inputs.sort_unstable_by_key(|r| r.start);
        inputs.dedup_by(|next, prev| {
            if next.start > prev.end {
                return false;
            }
            prev.end = prev.end.max(next.end);
            true
        });
        Some(Self { inputs, results })
    }

    fn merge(&self, output: &mut [u8], replicas: &[Replica]) {
        for (i, range) in self.results.iter().enumerate() {
            let lane = &replicas[i % replicas.len()];
            output[range.clone()].copy_from_slice(&lane.memory.data(&lane.store)[range.clone()]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_batches_need_enough_parallel_savings_even_after_a_slow_first_call() {
        let us = Duration::from_micros;
        let mut cost = Timing::default();
        cost.local(us(5000));
        assert!(!cost.dispatch(us(60), 2));
        cost.local(us(100));
        assert!(!cost.dispatch(us(60), 2));
        assert!(cost.dispatch(us(60), 4));
    }

    #[test]
    fn slow_workers_back_off_and_retry_without_penalizing_cold_start_or_one_stall() {
        let us = Duration::from_micros;
        let mut cost = Timing::default();
        assert!(!cost.dispatch(us(60), 2));
        cost.local(us(200));
        cost.local(us(200));
        assert!(cost.dispatch(us(60), 2));
        cost.workers(us(4000), true);
        cost.workers(us(240), false);
        assert!(cost.dispatch(us(60), 2));
        cost.workers(us(120), false);
        cost.workers(us(220), false);
        assert!(cost.dispatch(us(60), 2));
        cost.workers(us(210), false);
        for _ in 0..16 {
            assert!(!cost.dispatch(us(60), 2));
            cost.local(us(200));
        }
        for _ in 0..31 {
            assert!(cost.dispatch(us(60), 2));
            cost.workers(us(120), false);
        }
        assert!(!cost.dispatch(us(60), 2));
        cost.local(us(30));
        cost.local(us(30));
        cost.local(us(30));
        assert!(!cost.dispatch(us(60), 2));
    }

    #[test]
    fn concurrent_guests_only_reserve_available_lanes() {
        let used = AtomicUsize::new(0);
        let first = Lanes::acquire(&used, 3, 5).unwrap();
        assert!(Lanes::acquire(&used, 3, 5).is_none());
        let second = Lanes::acquire(&used, 2, 5).unwrap();
        assert!(Lanes::acquire(&used, 2, 5).is_none());
        drop(first);
        assert!(Lanes::acquire(&used, 3, 5).is_some());
        drop(second);
        assert_eq!(used.load(Ordering::Relaxed), 0);
    }

    #[test]
    fn overlapping_views_transfer_only_required_words_and_distinct_result_slots() {
        let mut bytes = vec![0u8; 65536];
        // Two views of the entry at byte 257 * 16, generation 9, with ranges 2..6 and 4..8.
        for (addr, value) in [
            (16, 4112u32),
            (20, 9),
            (24, 2),
            (28, 4),
            (32, 4112),
            (36, 9),
            (40, 4),
            (44, 4),
            (72, 1024),
            (76, 2),
            (80, 48),
            (84, 56),
            (88, 16),
            (92, 0x8000_0004),
            (96, 32),
            (100, 0x8000_0004),
            (1028, 4096),
            (4112, 8192),
            (4116, 32),
            (4124, 9),
        ] {
            bytes[addr..addr + 4].copy_from_slice(&value.to_le_bytes());
        }
        let layout = 0x5312_0000 | 72;
        let plan = Transfers::read(&bytes, 0, layout, 2).unwrap();
        assert_eq!(plan.inputs, [0..72, 1028..1032, 4112..4128, 8200..8224]);
        assert_eq!(plan.results, [48..56, 56..72]);
        // SQ1 had the number of the entry instead of its place.
        assert!(Transfers::read(&bytes, 0, 0x5311_0000 | 72, 2).is_none());
        bytes[44..48].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Transfers::read(&bytes, 0, layout, 2).is_none());
        assert!(Transfers::read(&bytes[..100], 0, layout, 2).is_none());
    }
}
