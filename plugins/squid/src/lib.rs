//! pen's Squid compiler plugin: a component of wit/pen-plugin.wit's
//! `compiler-plugin` world that compiles a program with the Squid compiler,
//! `squidc serve-project` (squid-lang's `docs/compiler/PROJECT_PROTOCOL.md`). Each
//! session is one compiler process, which keeps the program open between
//! builds and reuses what did not change; a protocol failure kills it, and
//! pen opens a new session. It also lays out the checkout's Squid tests for
//! pen ([`find_tests`]: `tests/`, `tests/traps/`, `tests/rejected/`). The
//! client and the layout are plain Rust ([`Session`], over any [`Child`];
//! [`find_tests`], over any [`Files`]), which `cargo test` checks natively
//! against a real compiler; only the component's bindings (`component.rs`)
//! are Wasm-only.
//!
//! The compiler runs as the program the checkout grants the plugin under
//! `squidc`, with only `SQUID_CACHE_DIR` in its environment (the plugin's cache
//! directory, where it keeps its restart cache).
//!
//! # Settings
//!
//! A program's `settings` in the checkout's `pen.json`, all of them
//! optional. Relative paths are from the program's root.
//!
//! ```json
//! {
//!   "program": "squidc",
//!   "imports": { "gdev/": "packages/" },
//!   "std": "../squid-lang/std",
//!   "prelude": "../squid-lang/std/prelude.sq",
//!   "dependencies": null,
//!   "codegenTier": "optimized",
//!   "semanticWorkers": 4,
//!   "expectedIdentity": "<64 lowercase hex digits>"
//! }
//! ```
//!
//! - `inferenceBudget`: positive U32 work limit for module inference and
//!   associated evidence, passed to `squidc --inference-budget`; absent uses
//!   the compiler default.
//! - `parallelDispatch` (default true): set false for hosts such as Goose Pen
//!   0.2.x that only support the game exchange import. Requires a compiler
//!   with `serve-project --no-parallel-dispatch`. Pure batches run locally.
//! - `runtimeIndexChecks`: let the Wasm emitter check unproven indexed accesses
//!   at runtime. Strict static proofs remain the default.
//! - `storage`: optional object of `temporaryBytes`, `growerBytes`,
//!   `persistentBytes`, `transportBytes` and `ownerCapacity`, forwarded to the
//!   project-open request. Byte budgets must be positive U32 multiples of 16;
//!   owner capacity must be positive U32. Omitted fields use compiler defaults.
//!   Grower budgets apply to each simultaneously live growable region; they
//!   are not a single shared application allowance.
//! - `program`: the name the compiler is granted under (`squidc`).
//! - `imports`: import prefixes, each ending in `/`, and the directories
//!   behind them.
//! - `std`: the directory behind `std/`. Without it there is no `std/`.
//! - `prelude`: the module every module sees: `prelude.sq` in `std` unless
//!   given, and none when null.
//! - `dependencies`: a `.sqdep` bundle of `squid dependencies`, read once
//!   when the session opens.
//! - `codegenTier`: `optimized` (the compiler's default) or `development`,
//!   which skips the optional scalar and vector passes.
//! - `semanticWorkers`: 1 to 16 workers for semantic jobs; serial without.
//! - `testMode`: export first-class tests and their metadata (default false).
//! - `expectedIdentity`: the only compiler identity to accept, from its
//!   hello.
//! - `generators`: optional array of Stage-0 Squid virtual module rules
//!   (`{ "module", "input", "generator", "exportName"?, "inputMode"? }` or
//!   `{ "match": "dir/*.ext", "generator", "exportName"?, "inputMode"? }`).
//!   Each generator runs as pure, zero-import ABI 8 Wasm with two-level SHA-256
//!   caching and emits virtual `.sq` overlays for Stage 1.
//! - `tests`: optional `entry` (a virtual file shared by test modules) and
//!   `files` (the default module paths, overridden by explicit CLI files).
//!   For libraries, `{"entry":"tests/test_fixture.sq"}` keeps relative
//!   imports beside the tests; the virtual file need not exist on disk.
//!
//! A session watches the entry's directory, every import's directory, the
//! standard library's and the prelude.
mod generators;
mod session;
mod settings;
mod suite;

#[cfg(target_arch = "wasm32")]
mod component;
#[cfg(not(target_arch = "wasm32"))]
pub mod native;

pub use session::{Child, ReadError, Session};
pub use settings::{CodegenTier, GeneratorInputMode, GeneratorRule, PROGRAM, Settings, TestSettings};
pub use suite::{Expectation, Files, TestModule, find as find_tests};

/// Decoded `squid:traps` v1 provenance attached to a Stage-0 runtime trap.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuestTrapInfo {
    pub kind: String,
    pub message: String,
    pub unit: u32,
    pub start: u32,
    pub end: u32,
}

/// Why running a compiled Stage-0 guest module failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GuestCallError {
    Invalid(String),
    Trapped(String, Option<GuestTrapInfo>),
    Timeout,
}

/// Runs a pure, zero-import Squid ABI 8 `Array U32 -> Array U32` Wasm guest
/// (implemented by pen's `guest` WIT import in the Wasm component).
pub trait GuestRunner {
    fn run_u32_packet(&mut self, wasm: &[u8], export_name: &str, input: &[u32]) -> Result<Vec<u32>, GuestCallError>;
}

/// A program of the checkout's: its root, its entry file (absolute) and its
/// settings, as JSON text ("{}" when none).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Program {
    pub root: String,
    pub entry: String,
    pub settings: String,
}

/// A source file for one build: its absolute path and its contents, or none
/// to hide the file on disk for this build.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Overlay {
    pub path: String,
    pub contents: Option<String>,
}

/// A problem a build found in a program.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Diagnostic {
    /// The absolute path of the file it is in, as the compiler has it (with
    /// symbolic links resolved).
    pub file: String,
    /// Where the compiler found it: `parse`, `check`, `emit`...
    pub stage: String,
    /// A stable name for the problem.
    pub code: String,
    /// UTF-8 byte offsets in `file`; both 0 when it has no place.
    pub start: u32,
    pub end: u32,
    pub message: String,
    /// Toolchain-specific explanation, as text or encoded JSON.
    pub details: Option<String>,
    /// Optional language-specific fix suggestion.
    pub fix: Option<String>,
    /// Optional language-specific documentation pointer.
    pub doc: Option<String>,
}

/// Generates Squid protocol bindings (`pen/*.sq`, plus `pen/extensions.sq`)
/// from pen's `protocol/schema.json` and the checkout's `pen.json` `protocol` block.
pub fn generate_bindings(schema_json: &str, extensions_json: &str) -> Result<pen_codegen::EmittedBindings, String> {
    pen_codegen::emit_squid_files(schema_json, extensions_json).map_err(|error| format!("{error:#}"))
}

/// What a build made.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Build {
    /// The program's Wasm module.
    Built(Vec<u8>),
    /// Why it does not compile: at least one diagnostic.
    Rejected(Vec<Diagnostic>),
}
