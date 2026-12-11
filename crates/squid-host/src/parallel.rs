//! ABI 8 pure batches. Each lane runs on an isolated copy of the suspended
//! invocation. No guest pointer, capability or mutable store crosses threads.
use super::*;
use rayon::prelude::*;
use std::sync::OnceLock;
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
            || word(12) != 0
            || size > MAX_COPIES / threads
            || caller.data().probe.is_some()
        {
            return sequential(caller, pointer);
        }
        // Measure the first invocation of each worker. Cheap jobs stay local.
        // Recheck periodically as the inputs and cost of replication change.
        if configured.is_none() {
            let remaining = caller.data_mut().parallel.budget.entry(slot).or_default();
            if *remaining == 0 {
                let started = Instant::now();
                let result = run_local(&mut caller, pointer)?;
                let overhead = Duration::from_micros(60 + (size * threads / 4096) as u64);
                if started.elapsed() > overhead {
                    caller.data_mut().parallel.budget.insert(slot, 31);
                }
                return Ok(result);
            }
            *remaining -= 1;
        }
        let mut replicas = std::mem::take(&mut caller.data_mut().parallel.replicas);
        let batch = Batch::capture(&mut caller, memory, &globals, pointer, slot, count, threads)
            .map_err(wasmtime::Error::from_anyhow)?;
        let result = batch.run(&template, &globals, pool, &mut replicas);
        match result {
            Ok(()) => {
                merge(memory.data_mut(&mut caller), &replicas[..threads]);
                caller.data_mut().parallel.replicas = replicas;
                Ok(0)
            }
            Err(error) if matches!(error.downcast_ref::<Trap>(), Some(Trap::Interrupt)) => {
                Err(wasmtime::Error::from_anyhow(error))
            }
            // The parent is pristine. Replay in source order for precise trap provenance.
            Err(_) => sequential(caller, pointer),
        }
    })?;
    Ok(())
}

#[derive(Default)]
pub(super) struct Cache {
    replicas: Vec<Replica>,
    budget: std::collections::HashMap<u32, u8>,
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

    fn run(&mut self, batch: &Batch<'_>, lane: usize) -> Result<()> {
        self.store.data_mut().resumed = batch.resumed;
        self.store.data_mut().deadline_mode = batch.deadline;
        self.store.set_epoch_deadline(1);
        self.memory.write(&mut self.store, 0, batch.bytes)?;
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
    ) -> Result<()> {
        if replicas.first().is_some_and(|r| r.memory.data_size(&r.store) != self.bytes.len()) {
            replicas.clear();
        }
        while replicas.len() < self.threads {
            replicas.push(Replica::new(template, names, self.bytes.len())?);
        }
        let results = &mut replicas[..self.threads];
        pool.install(|| results.par_iter_mut().enumerate().try_for_each(|(i, r)| r.run(self, i)))
    }
}

fn merge(output: &mut [u8], results: &[Replica]) {
    // Workers write disjoint result slots. Compare blocks against the
    // original so unchanged lanes never overwrite another worker's result.
    let inputs: Vec<_> = results.iter().map(|r| r.memory.data(&r.store)).collect();
    for (block, output) in output.as_chunks_mut::<256>().0.iter_mut().enumerate() {
        let original = *output;
        for bytes in &inputs {
            let src = &bytes[block * 256..][..256];
            if src != original {
                for (i, byte) in src.iter().enumerate() {
                    if *byte != original[i] {
                        output[i] = *byte;
                    }
                }
            }
        }
    }
}
