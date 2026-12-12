//! Optional in-process compiler for Linux x64. The host still loads an ordinary
//! ABI 8 library and verifies its imports. Only this module knows the plugin ABI.
use super::{FnCallExport, cache, parse_env_bool, toolchain};
use anyhow::{Context, Result, ensure};
use libloading::Library;
use std::ffi::c_void;
use std::path::Path;
use std::ptr;

type Compile = unsafe extern "C" fn(*const u8, usize, *const u8, usize, u64, *mut *mut c_void) -> i32;
type Attach = unsafe extern "C" fn(*const c_void, *mut c_void, usize) -> *mut c_void;
type Poll = unsafe extern "C" fn(*mut c_void, *mut usize) -> i32;
type Release = unsafe extern "C" fn(*mut c_void);

pub(super) struct Module {
    _plugin: Library,
    plan: *mut c_void,
    release: Release,
    attach: Attach,
    poll: Poll,
    drop_session: Release,
    trace: bool,
}

// SAFETY: the plugin shares immutable module data and creates a separate
// exclusive session per instance. Final drop is serialized by AotLibrary.
unsafe impl Send for Module {}
unsafe impl Sync for Module {}

impl Drop for Module {
    fn drop(&mut self) {
        // SAFETY: AotLibrary outlives all session handles. Plugin is still loaded.
        unsafe { (self.release)(self.plan) };
    }
}

pub(super) fn load(wasm: &[u8], dir: Option<&Path>) -> Result<(Library, Option<Module>)> {
    let normal = || cache::load_verified_so(wasm, dir).map(|lib| (lib, None));
    let Some(path) = std::env::var_os("PEN_WTIME_AOT_TIER_LIB").filter(|p| !p.is_empty()) else {
        return normal();
    };
    let config = cache::AotCompileConfig::from_env();
    ensure!(config.backend == "x64" && !config.baseline, "tiering requires x64 without PEN_WTIME_AOT_BASELINE");
    ensure!(
        std::env::var_os("PEN_WTIME_AOT_SO").is_none_or(|v| v.is_empty()),
        "cannot tier a prebuilt PEN_WTIME_AOT_SO"
    );
    toolchain::resolved_x64_isa_tag(&config.target_cpu)?;
    let timeout = u64::try_from(cache::build_timeout()?.as_nanos()).unwrap_or(u64::MAX);
    let input = cache::adapt_wasm_for_wtime_aot(wasm)?;
    let path = std::fs::canonicalize(path).context("resolving trusted PEN_WTIME_AOT_TIER_LIB")?;
    // SAFETY: explicit operator-selected native compiler, never a guest path.
    // Bind all v1 functions before allocating a plan.
    let plugin = unsafe { Library::new(path)? };
    let (compile, release, attach, poll, drop_session) = unsafe {
        (
            *plugin.get::<Compile>(b"wtime_tier_compile_v1\0")?,
            *plugin.get::<Release>(b"wtime_tier_module_drop_v1\0")?,
            *plugin.get::<Attach>(b"wtime_tier_attach_v1\0")?,
            *plugin.get::<Poll>(b"wtime_tier_poll_v1\0")?,
            *plugin.get::<Release>(b"wtime_tier_session_drop_v1\0")?,
        )
    };
    let cpu = config.target_cpu;
    let mut plan = ptr::null_mut();
    // SAFETY: both slices live through the synchronous call and plan is writable.
    let fd = unsafe { compile(input.as_ptr(), input.len(), cpu.as_ptr(), cpu.len(), timeout, &mut plan) };
    if fd == -2 {
        // Only a clean admission rejection may select the normal cached compiler.
        return normal();
    }
    ensure!(fd >= 0 && !plan.is_null(), "wtime tier compilation failed");
    let trace = parse_env_bool("PEN_WTIME_AOT_TIER_TRACE").unwrap_or(false);
    let module = Module { _plugin: plugin, plan, release, attach, poll, drop_session, trace };
    let path = format!("/proc/self/fd/{fd}");
    if trace {
        eprintln!("wtime tier baseline bytes={}", std::fs::metadata(&path)?.len());
    }
    // SAFETY: fresh sealed compiler output. Module keeps the fd open to avoid
    // path reuse on reload. No external artifact or mutable cache entry.
    let lib = unsafe { Library::new(path)? };
    Ok((lib, Some(module)))
}

pub(super) struct Session {
    raw: *mut c_void,
    poll: Poll,
    release: Release,
    ticks: u64,
    disabled: bool,
    trace: bool,
}

// SAFETY: an idle instance may change owner. Polling, invocation and
// destruction remain serialized on the instance's current owner thread.
unsafe impl Send for Session {}

impl Module {
    /// SAFETY: attach once to a live instance from this exact module. The
    /// caller must retain both libraries until after the session is dropped.
    pub(super) unsafe fn attach(&self, handle: *mut c_void, call: FnCallExport) -> Session {
        let raw = unsafe { (self.attach)(self.plan, handle, call as usize) };
        Session { raw, poll: self.poll, release: self.drop_session, ticks: 0, disabled: false, trace: self.trace }
    }
}

impl Session {
    /// SAFETY: no guest instructions executing. The plugin cannot call back
    /// into the host. Published code remains live through guest destruction.
    pub(super) unsafe fn tick(&mut self) {
        self.ticks = self.ticks.wrapping_add(1);
        if self.disabled || !self.ticks.is_multiple_of(4) {
            return;
        }
        let mut bytes = 0;
        let count = unsafe { (self.poll)(self.raw, &mut bytes) };
        if count < 0 {
            self.disabled = true;
            eprintln!("wtime tier stopped, keeping installed code");
        } else if count > 0 && self.trace {
            eprintln!("wtime tier tick={} promoted={count} bytes={bytes}", self.ticks);
        }
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // SAFETY: AotGuest releases its handle first, then drops this session
        // (joining any worker) while it still owns the Arc<AotLibrary>.
        unsafe { (self.release)(self.raw) };
    }
}
