//! Runs one long-lived `main(host)`. The program owns its state;
//! snapshots cross the boundary only for persistence, undo history and the
//! moments time travel and replays restore.
//!
//! A frame is sent and received separately, so the guest can compute one
//! frame while the host draws the one before (`Session`'s pipeline).
use std::sync::Arc;
use web_time::Instant;

use anyhow::{Result, bail, ensure};
use pen_protocol::boundary::{decode_frame, decode_into, encode_frame, validate_state};
use pen_protocol::{Catalog, Frame, GameEvent, RenderFrame, Viewport};

use crate::instances::RetainedDelta;
use crate::program::{Backend, Operation, Program, Unresponsive};
use crate::snapshot::SavedState;
use crate::state::{self, StateAdapter};

pub use crate::instances::RetainedDelta as FrameRetainedDelta;

const HISTORY_LIMIT: usize = 200;

/// What the runtime needs from the application around it.
pub trait Host {
    fn viewport(&self) -> Viewport;
    /// Rejects a frame the renderer could not draw.
    fn validate(&self, frame: &RenderFrame) -> Result<()>;
    /// Incremental validation: unchanged retained draws inside `retained.range`
    /// already passed validation on prior frames, so only immediate draws and
    /// `retained.dirty_slots` need transform/parameter validation when `!topology_changed`.
    fn validate_incremental(&self, frame: &RenderFrame, retained: Option<RetainedDelta<'_>>) -> Result<()> {
        let _ = retained;
        self.validate(frame)
    }
    /// Draws (and plays) a frame whose asset IDs index `catalog`.
    fn render(&mut self, frame: &RenderFrame, catalog: &Catalog) -> Result<()>;
    fn report(&mut self, message: &str);
    /// The game's world was replaced (a load, scene load, undo, redo or
    /// reload): replay the player's preferences, over whatever ones the
    /// restored state held, and drop what was held for the world replaced.
    fn restored(&mut self) {}
    /// Optional format-specific tooling; ordinary saves need no adapter.
    fn state_adapter(&self) -> Arc<dyn StateAdapter> {
        state::opaque()
    }
}

/// A host that draws, plays and says nothing: frames run again to reach a
/// moment (a rewind) are computed but never shown. Their preference events
/// are in the recorded frames already, so a restore replays none.
pub struct Quiet<'a>(pub &'a dyn Host);

impl Host for Quiet<'_> {
    fn viewport(&self) -> Viewport {
        self.0.viewport()
    }

    fn validate(&self, frame: &RenderFrame) -> Result<()> {
        self.0.validate(frame)
    }

    fn validate_incremental(&self, frame: &RenderFrame, retained: Option<RetainedDelta<'_>>) -> Result<()> {
        self.0.validate_incremental(frame, retained)
    }

    fn render(&mut self, _frame: &RenderFrame, _catalog: &Catalog) -> Result<()> {
        Ok(())
    }

    fn report(&mut self, _message: &str) {}

    fn state_adapter(&self) -> Arc<dyn StateAdapter> {
        self.0.state_adapter()
    }
}

/// What became of a new build of the game.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReloadResult {
    /// It runs now, with the game's state carried over.
    Activated,
    /// It failed to start or to take the state; the old build keeps running.
    Rejected,
    /// Its state schema differs, so the running state cannot move to it;
    /// only a restart starts the new one.
    Incompatible,
}

/// Output rejected before renderer publication. Simulation already advanced.
#[derive(Debug)]
pub struct InvalidFrame;

impl std::fmt::Display for InvalidFrame {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("invalid game frame")
    }
}

/// Non-overlapping host drawing phases, in wall-clock milliseconds.
/// These are call durations, not GPU execution times or thread CPU time.
#[derive(Clone, Copy, Debug, Default)]
pub struct DrawTimings {
    /// Rendering, uploads, queue submission and overlays, excluding the phases below.
    /// Driver stalls inside queue submission still count here.
    pub render_ms: f64,
    /// Acquiring a surface image, including any wait for it to become available.
    pub acquire_ms: f64,
    /// Presenting the surface image, including any wait inside that call.
    pub present_ms: f64,
    /// Explicit browser waits for GPU backpressure and the next repaint.
    /// Native event-loop pacing happens outside the measured frame.
    pub pace_ms: f64,
}

impl DrawTimings {
    pub fn total_ms(self) -> f64 {
        self.render_ms + self.acquire_ms + self.present_ms + self.pace_ms
    }
}

/// Host wall times, in milliseconds. Guest includes simulation, render prep and bridge.
#[derive(Clone, Copy, Debug, Default)]
pub struct FrameTimings {
    /// From sending the frame's input to the guest sending its packet.
    pub guest_ms: f64,
    /// How long the host waited for the packet: the guest time that
    /// overlapping frames did not hide (all of it without overlap).
    pub wait_ms: f64,
    pub decode_ms: f64,
    pub validate_ms: f64,
    pub draw: DrawTimings,
    pub housekeeping_ms: f64,
    pub total_ms: f64,
    pub packet_bytes: usize,
}

impl FrameTimings {
    /// The timings once the host drew the frame: `draw` drawing and waiting,
    /// `total_ms` in all, and what the phases leave unaccounted,
    /// housekeeping.
    pub fn completed(mut self, draw: DrawTimings, total_ms: f64) -> FrameTimings {
        self.draw = draw;
        self.total_ms = total_ms;
        self.housekeeping_ms = (total_ms - self.wait_ms - self.decode_ms - self.validate_ms - draw.total_ms()).max(0.0);
        self
    }
}

/// The edit history the host keeps for undo: scenes, and which is current.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Edits {
    pub scenes: Vec<Arc<[f32]>>,
    pub step: Option<usize>,
}

/// Everything later frames depend on besides their input: the game's state
/// and the host's edit history (a frame may ask to undo into it).
#[derive(Clone, Debug, PartialEq)]
pub struct Moment {
    pub saved: Arc<SavedState>,
    pub edits: Edits,
}

struct Game<P: Program> {
    program: P,
    schema: u32,
    instances: crate::instances::Scene,
    pending_undo: Option<crate::instances::SceneRollback>,
}

pub struct GameRuntime<B: Backend> {
    engine: B,
    module: B::Module,
    catalog: Catalog,
    active: Game<B::Program>,
    /// True after an in-place restore failed without succeeding in fresh
    /// recovery: prevents reusing a potentially half-mutated guest instance.
    poisoned: bool,
    snapshot: Option<Arc<SavedState>>,
    edits: Edits,
    previous_timestamp: Option<f64>,
    measuring: bool,
    last_timings: Option<FrameTimings>,
    /// When the frame in flight was sent.
    sent: Option<Instant>,
    /// Hash each packet, for determinism checks.
    hashing: bool,
    packet_hash: u64,
    /// The last packet's length in lanes.
    packet_lanes: usize,
    /// Keep a copy of the last frame received: tests say how two differ.
    keeping: bool,
    received: Option<RenderFrame>,
    /// A frame the host is done with, for the next to be decoded into.
    spare: Option<RenderFrame>,
    /// The last frame the runtime drew (or, starting, computed) itself:
    /// starting, loading or reloading, until taken.
    drawn: Option<RenderFrame>,
}

async fn open_game<B: Backend>(engine: &B, module: &B::Module) -> Result<Game<B::Program>> {
    let program = engine.start(module).await?;
    let schema = program.schema();
    Ok(Game { program, schema, instances: Default::default(), pending_undo: None })
}

impl<P: Program> Game<P> {
    fn accept(&mut self) {
        self.program.accept();
        if let Some(undo) = self.pending_undo.take() {
            self.instances.commit(undo);
        }
    }

    fn discard_pending(&mut self) {
        if let Some(undo) = self.pending_undo.take() {
            self.instances.rollback(undo);
        }
    }
}

async fn state_request<P: Program>(game: &mut Game<P>, operation: Operation, payload: &[f32]) -> Result<Vec<f32>> {
    game.discard_pending();
    let state = game.program.request(operation, payload).await?;
    validate_state(&state)?;
    game.accept();
    Ok(state)
}

/// The guest restores first. An explicit adapter may propose one migration
/// retry in a fresh instance; the runtime never decodes either payload.
async fn restore<B: Backend>(
    engine: &B,
    module: &B::Module,
    game: &mut Game<B::Program>,
    state: &[f32],
    host: &dyn Host,
) -> Result<Option<String>> {
    let adapter = host.state_adapter();
    adapter.validate()?;
    let answer = state_request(game, Operation::Restore, state).await?;
    let Some(migration) = adapter.migrate(state, &answer)? else { return Ok(adapter.report(&answer)) };
    validate_state(migration.state())?;
    let mut fresh = open_game(engine, module).await?;
    let answer = match state_request(&mut fresh, Operation::Restore, migration.state()).await {
        Ok(answer) => answer,
        Err(error) => {
            fresh.program.close().await;
            return Err(error);
        }
    };
    let mut replaced = std::mem::replace(game, fresh);
    replaced.program.close().await;
    Ok(migration.report(&answer))
}

fn validation_frame(host: &dyn Host) -> Frame {
    Frame { timestamp: 0.0, viewport: host.viewport(), events: Vec::new() }
}

/// A frame for checking a program: it runs, but is not accepted until the
/// caller does so.
async fn evaluate<P: Program>(game: &mut Game<P>, catalog: &Catalog, host: &dyn Host) -> Result<RenderFrame> {
    evaluate_with_frame(game, catalog, host, &validation_frame(host)).await
}

async fn evaluate_with_frame<P: Program>(
    game: &mut Game<P>,
    catalog: &Catalog,
    host: &dyn Host,
    frame: &Frame,
) -> Result<RenderFrame> {
    let packet = game.program.request(Operation::Frame, &encode_frame(frame, 0.0, &[])?).await?;
    let mut next = decode_frame(&packet, game.schema, catalog)?;
    ensure!(next.state.is_empty(), "program frame must keep its state inside the guest");
    game.discard_pending();
    let undo = game.instances.apply(&mut next.render)?;
    if let Err(error) = host.validate_incremental(&next.render, game.instances.delta()) {
        game.instances.rollback(undo);
        return Err(error);
    }
    game.pending_undo = Some(undo);
    Ok(next.render)
}

fn ms(duration: std::time::Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// Append an adapter's description, if it supplied one.
fn with_report(message: &str, report: Option<&str>) -> String {
    match report {
        Some(changes) => format!("{message}; {changes}"),
        None => message.to_owned(),
    }
}

/// FNV-1a over a packet's lanes, bit for bit.
pub fn hash_lanes(lanes: &[f32]) -> u64 {
    let mut hash = 0xcbf29ce484222325u64;
    for lane in lanes {
        for byte in lane.to_bits().to_le_bytes() {
            hash = (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3);
        }
    }
    hash
}

/// FNV-1a over a canonical render packet's lanes, normalizing the restore-only
/// `exposure.cut` presentation hint so replays, spectating, and netplay rollbacks
/// hash identically to a straight run.
pub fn hash_render_packet(packet: &[f32]) -> u64 {
    pen_protocol::boundary::hash_canonical_render_packet(packet)
}

/// FNV-1a over a resolved retained frame so a live retained delta and a
/// post-restore retained reset that produce the exact same scene hash identically,
/// while preserving `exposure.cut` normalization and ephemeral `service::KERNEL` filtering.
#[cfg(any(feature = "replay", feature = "semantic", feature = "netplay", not(target_arch = "wasm32")))]
fn hash_resolved_frame(frame: &mut RenderFrame, schema: u32) -> u64 {
    let saved_cut = frame.exposure.cut;
    frame.exposure.cut = false;
    let has_kernel = frame.services.iter().any(|request| request.service == pen_protocol::service::KERNEL);
    let saved_services = has_kernel.then(|| {
        let original = std::mem::take(&mut frame.services);
        frame.services =
            original.iter().filter(|request| request.service != pen_protocol::service::KERNEL).cloned().collect();
        original
    });
    let hash = pen_protocol::boundary::hash_canonical_render(frame, schema, &[]);
    frame.exposure.cut = saved_cut;
    if let Some(original) = saved_services {
        frame.services = original;
    }
    hash
}

impl<B: Backend> GameRuntime<B> {
    pub async fn new(
        engine: &B,
        module: B::Module,
        catalog: Catalog,
        host: &mut dyn Host,
        initial_save: Option<SavedState>,
        initial_scene: Option<SavedState>,
    ) -> Result<GameRuntime<B>> {
        host.state_adapter().validate()?;
        let mut active = open_game(engine, &module).await?;
        if let Some(saved) = &initial_save
            && saved.schema != active.schema
        {
            host.report("quicksave state schema changed; starting fresh");
        }
        let initial_save = initial_save.filter(|saved| saved.schema == active.schema);
        let restored = u32::from(initial_save.is_some());
        match initial_save {
            Some(saved) => {
                let restored = restore(engine, &module, &mut active, &saved.state, host).await?;
                host.report(&with_report("resuming the saved state", restored.as_deref()));
            }
            None => {
                state_request(&mut active, Operation::Create, &[]).await?;
                if let Some(scene) = initial_scene {
                    if scene.schema == active.schema {
                        let loaded = state_request(&mut active, Operation::LoadScene, &scene.state).await?;
                        host.report(&with_report(
                            "loaded the saved scene",
                            host.state_adapter().report(&loaded).as_deref(),
                        ));
                    } else {
                        host.report("scene state schema changed; seeding from source");
                    }
                }
            }
        }
        let mut first_input = validation_frame(host);
        first_input.events.push(GameEvent::SessionStarted { restored });
        let first = evaluate_with_frame(&mut active, &catalog, host, &first_input).await?;
        active.accept();
        let mut runtime = GameRuntime {
            engine: engine.clone(),
            module,
            catalog,
            active,
            poisoned: false,
            snapshot: None,
            edits: Edits::default(),
            previous_timestamp: None,
            measuring: false,
            last_timings: None,
            sent: None,
            hashing: false,
            packet_hash: 0,
            packet_lanes: 0,
            keeping: false,
            received: None,
            spare: None,
            drawn: Some(first),
        };
        runtime.record().await?;
        Ok(runtime)
    }

    /// Disabled by default; ordinary frames take no profiling timestamps.
    pub fn measure_frames(&mut self, enabled: bool) {
        self.measuring = enabled;
        self.last_timings = None;
    }

    /// Whether per-frame host profiling timestamps are enabled.
    pub fn is_measuring(&self) -> bool {
        self.measuring
    }

    /// The guest, decode and validate times of the last frame received.
    pub fn last_timings(&self) -> Option<FrameTimings> {
        self.last_timings
    }

    /// Hash every packet received (`packet_hash`).
    pub fn hash_packets(&mut self, enabled: bool) {
        self.hashing = enabled;
    }

    /// The hash of the last packet received, when hashing.
    pub fn packet_hash(&self) -> u64 {
        self.packet_hash
    }

    /// The last packet received's length in lanes.
    pub fn packet_lanes(&self) -> usize {
        self.packet_lanes
    }

    /// Keep a copy of every frame received (`received`).
    pub fn keep_received(&mut self, enabled: bool) {
        self.keeping = enabled;
        self.received = None;
    }

    /// The last frame received, when keeping them.
    pub fn received(&self) -> Option<&RenderFrame> {
        self.received.as_ref()
    }

    /// Takes back a frame the host is done with: the next one is decoded
    /// into its vectors.
    pub fn recycle(&mut self, frame: RenderFrame) {
        self.spare = Some(frame);
    }

    /// Delta metadata for the most recently accepted retained scene, if active.
    pub fn retained_delta(&self) -> Option<RetainedDelta<'_>> {
        self.active.instances.delta()
    }

    async fn record(&mut self) -> Result<()> {
        if !self.active.program.scenes() {
            return Ok(());
        }
        let scene: Arc<[f32]> = state_request(&mut self.active, Operation::Scene, &[]).await?.into();
        if let Some(step) = self.edits.step
            && self.edits.scenes[step] == scene
        {
            return Ok(());
        }
        let keep = self.edits.step.map_or(0, |step| step + 1);
        self.edits.scenes.truncate(keep);
        self.edits.scenes.push(scene);
        if self.edits.scenes.len() > HISTORY_LIMIT {
            self.edits.scenes.remove(0);
        }
        self.edits.step = Some(self.edits.scenes.len() - 1);
        Ok(())
    }

    /// Restores are validated in another program instance, so malformed
    /// saves and traps cannot poison the running one. The program draws a
    /// frame to prove it works. Keeping that validation frame preserves its
    /// mutations (loads/undo); exact moment restore explicitly restores the
    /// checkpoint again after validation. Renderer rejection never rolls back
    /// a live simulation. Also returns what the
    /// restore (or the scene load) answered: what it made of each section.
    async fn replace_state(
        &mut self,
        host: &mut dyn Host,
        state: &[f32],
        scene: Option<&[f32]>,
        show: bool,
        commit: bool,
    ) -> Result<(RenderFrame, Option<String>)> {
        let mut candidate = open_game(&self.engine, &self.module).await?;
        let prepared: Result<(RenderFrame, Option<String>)> = async {
            let mut answer = restore(&self.engine, &self.module, &mut candidate, state, host).await?;
            if let Some(scene) = scene {
                let response = state_request(&mut candidate, Operation::LoadScene, scene).await?;
                answer = host.state_adapter().report(&response);
            }
            let rendered = evaluate(&mut candidate, &self.catalog, host).await?;
            if show {
                host.render(&rendered, &self.catalog)?;
            }
            if commit {
                candidate.accept();
            } else {
                // Version 2 has no implicit candidate rollback. Netplay/time travel
                // require an explicit second Restore so the next input begins at
                // exactly the checkpoint, without the validation frame's mutations.
                restore(&self.engine, &self.module, &mut candidate, state, host).await?;
                if let Some(scene) = scene {
                    state_request(&mut candidate, Operation::LoadScene, scene).await?;
                }
            }
            Ok((rendered, answer))
        }
        .await;
        let (rendered, answer) = match prepared {
            Ok(result) => result,
            Err(error) => {
                candidate.program.close().await;
                return Err(error);
            }
        };
        let mut previous = std::mem::replace(&mut self.active, candidate);
        self.poisoned = false;
        self.snapshot = None;
        self.previous_timestamp = None;
        previous.program.close().await;
        host.restored();
        Ok((rendered, answer))
    }

    async fn travel(&mut self, host: &mut dyn Host, forward: bool) -> Result<bool> {
        ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
        let to = match (self.edits.step, forward) {
            (Some(step), false) if step > 0 => step - 1,
            (Some(step), true) if step + 1 < self.edits.scenes.len() => step + 1,
            _ => {
                host.report(if forward { "nothing to redo" } else { "nothing to undo" });
                return Ok(false);
            }
        };
        let state = state_request(&mut self.active, Operation::Snapshot, &[]).await?;
        let scene = self.edits.scenes[to].clone();
        self.replace_state(host, &state, Some(&scene), false, true).await?;
        self.edits.step = Some(to);
        let message = if forward {
            format!("redid an edit ({} more to redo)", self.edits.scenes.len() - 1 - to)
        } else {
            format!("undid an edit ({to} more to undo)")
        };
        host.report(&message);
        Ok(true)
    }

    /// The input a live frame gives the game: the game time since the last
    /// frame (none after a restore), the viewport and the events.
    pub fn input(&mut self, frame: &Frame) -> Result<Vec<f32>> {
        let elapsed = match self.previous_timestamp {
            Some(previous) => (frame.timestamp - previous).max(0.0),
            None => 0.0,
        };
        self.previous_timestamp = Some(frame.timestamp);
        encode_frame(frame, elapsed, &[])
    }

    /// Where the clock stands, so the next live frame's elapsed time runs
    /// on from it (after a rewind, rather than starting over at zero).
    pub fn continue_clock(&mut self, timestamp: f64) {
        self.previous_timestamp = Some(timestamp);
    }

    /// Starts the game on a frame's input (an `input`, or one recorded
    /// earlier); `receive` takes the result.
    pub fn send(&mut self, input: &[f32]) -> Result<()> {
        ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
        self.active.program.send(Operation::Frame, input)?;
        self.sent = self.measuring.then(Instant::now);
        // Sending authorizes mutation even if decoding/rendering later rejects
        // its output. Never return a stale pre-frame checkpoint from the cache.
        self.snapshot = None;
        self.active.discard_pending();
        Ok(())
    }

    /// The frame the game computed for the input sent: decoded, validated
    /// and accepted. The host draws it, then `follow` does what it asked.
    /// A program that stopped answering rejects the frame as invalid.
    pub async fn receive(&mut self, host: &dyn Host) -> Result<RenderFrame> {
        let waiting = self.measuring.then(Instant::now);
        let packet = self
            .active
            .program
            .response()
            .await
            .map_err(|error| if error.is::<Unresponsive>() { error.context(InvalidFrame) } else { error })?;
        let returned = self.measuring.then(Instant::now);
        let mut frame = self.spare.take().unwrap_or_default();
        let state = decode_into(&packet, self.active.schema, &self.catalog, &mut frame)
            .map_err(|error| error.context(InvalidFrame))?;
        if !state.is_empty() {
            return Err(anyhow::anyhow!("program frame must keep its state inside the guest").context(InvalidFrame));
        }
        let was_retained = frame.retained_enabled;
        let undo = self.active.instances.apply(&mut frame).map_err(|error| error.context(InvalidFrame))?;
        let decoded = self.measuring.then(Instant::now);
        if let Err(error) = host.validate_incremental(&frame, self.active.instances.delta()) {
            self.active.instances.rollback(undo);
            return Err(error.context(InvalidFrame));
        }
        self.active.instances.commit(undo);
        self.active.accept();
        self.snapshot = None;
        #[cfg(any(feature = "replay", feature = "semantic", feature = "netplay", not(target_arch = "wasm32")))]
        if self.hashing {
            self.packet_hash = if was_retained {
                hash_resolved_frame(&mut frame, self.active.schema)
            } else {
                hash_render_packet(&packet)
            };
        }
        #[cfg(not(any(feature = "replay", feature = "semantic", feature = "netplay", not(target_arch = "wasm32"))))]
        let _ = was_retained;
        self.packet_lanes = packet.len();
        if self.keeping {
            self.received = Some(frame.clone());
        }
        self.last_timings = self.measuring.then(|| {
            let waiting = waiting.unwrap();
            let returned = returned.unwrap();
            let decoded = decoded.unwrap();
            let answered = self.active.program.answered().unwrap_or(returned);
            FrameTimings {
                guest_ms: ms(answered.saturating_duration_since(self.sent.unwrap_or(waiting))),
                wait_ms: ms(returned - waiting),
                decode_ms: ms(decoded - returned),
                validate_ms: ms(decoded.elapsed()),
                packet_bytes: packet.len() * 4,
                ..FrameTimings::default()
            }
        });
        self.active.program.recycle(packet.into_buffer());
        Ok(frame)
    }

    /// The edit history follows any checkpoint, undo or redo a frame asked for.
    /// Returns `Ok(true)` iff undo or redo replaced the active game state.
    pub async fn follow(&mut self, host: &mut dyn Host, rendered: &RenderFrame) -> Result<bool> {
        let mut replaced = false;
        if rendered.checkpoint_requested {
            self.record().await?;
        }
        if rendered.undo_requested {
            replaced |= self.travel(host, false).await?;
        }
        if rendered.redo_requested {
            replaced |= self.travel(host, true).await?;
        }
        Ok(replaced)
    }

    /// Moves the running state into a new build: the new program restores a snapshot and
    /// draws a frame before it replaces the old one.
    pub async fn reload(&mut self, host: &mut dyn Host, module: B::Module, catalog: Catalog) -> ReloadResult {
        let result: Result<ReloadResult> = (async {
            ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
            host.state_adapter().validate()?;
            let mut prepared = open_game(&self.engine, &module).await?;
            if prepared.schema != self.active.schema {
                prepared.program.close().await;
                host.report(
                    "Squid reload: the state schema changed; restart the application to initialize the new state",
                );
                return Ok(ReloadResult::Incompatible);
            }
            // The new build keeps what it can of each saved section and says
            // what it migrated or started over.
            let attempt: Result<(Option<String>, RenderFrame)> = async {
                let state = state_request(&mut self.active, Operation::Snapshot, &[]).await?;
                let restored = restore(&self.engine, &module, &mut prepared, &state, host).await?;
                let rendered = evaluate(&mut prepared, &catalog, host).await?;
                host.render(&rendered, &catalog)?;
                Ok((restored, rendered))
            }
            .await;
            let (restored, rendered) = match attempt {
                Ok(result) => result,
                Err(error) => {
                    prepared.program.close().await;
                    return Err(error);
                }
            };
            prepared.accept();
            let mut previous = std::mem::replace(&mut self.active, prepared);
            self.poisoned = false;
            self.snapshot = None;
            self.module = module;
            self.catalog = catalog;
            self.previous_timestamp = None;
            self.drawn = Some(rendered);
            previous.program.close().await;
            host.restored();
            host.report(&match restored {
                Some(changes) => format!("Squid reloaded; {changes}"),
                None => "Squid reloaded; game state preserved".to_owned(),
            });
            Ok(ReloadResult::Activated)
        })
        .await;
        result.unwrap_or_else(|error| {
            host.report(&format!("Squid reload rejected: {error:#}"));
            ReloadResult::Rejected
        })
    }

    /// The last frame the runtime drew itself (starting, loading,
    /// reloading), once.
    pub fn take_drawn(&mut self) -> Option<RenderFrame> {
        self.drawn.take()
    }

    pub fn catalog(&self) -> &Catalog {
        &self.catalog
    }

    /// The catalog, for the dev tools to draw an entry from another asset
    /// until the next build.
    pub fn catalog_mut(&mut self) -> &mut Catalog {
        &mut self.catalog
    }

    /// The running program, for a host to look into it.
    pub fn program(&self) -> &B::Program {
        &self.active.program
    }

    /// The running program's linear memory, in bytes.
    pub fn memory_bytes(&self) -> usize {
        self.active.program.memory_bytes()
    }

    /// The running state, as a save holds it.
    pub async fn snapshot(&mut self) -> Result<SavedState> {
        Ok(self.shared_snapshot().await?.as_ref().clone())
    }

    /// One guest serialization per live state revision. Tooling shares
    /// the allocation; save owners can request an owned copy with `snapshot`.
    /// Like all guest requests, call only when no frame is in flight.
    pub async fn shared_snapshot(&mut self) -> Result<Arc<SavedState>> {
        ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
        if let Some(saved) = &self.snapshot {
            return Ok(saved.clone());
        }
        let saved = Arc::new(SavedState {
            schema: self.active.schema,
            state: state_request(&mut self.active, Operation::Snapshot, &[]).await?,
        });
        self.snapshot = Some(saved.clone());
        Ok(saved)
    }

    /// The running state and edit history, to come back to.
    pub async fn moment(&mut self) -> Result<Moment> {
        Ok(Moment { saved: self.shared_snapshot().await?, edits: self.edits.clone() })
    }

    /// Returns to a moment exactly: the next frame starts from its state,
    /// as the frame after it did. Returns the frame the restored program
    /// drew to prove itself, undrawn.
    pub async fn restore(&mut self, host: &mut dyn Host, moment: &Moment) -> Result<RenderFrame> {
        if moment.saved.schema != self.active.schema {
            bail!("the state schema changed since that moment; it cannot be restored");
        }
        let (rendered, _) = self.replace_state(host, &moment.saved.state, None, false, false).await?;
        self.edits = moment.edits.clone();
        Ok(rendered)
    }

    /// Returns to a moment in a fresh program instance without running a
    /// discarded validation frame or duplicate second `Restore`. Used by
    /// single-player rewinds when recorded frames will immediately run after
    /// the restore, preserving fresh-instance isolation for any transient state
    /// outside the serialized snapshot.
    pub async fn restore_fresh_for_replay(&mut self, host: &mut dyn Host, moment: &Moment) -> Result<()> {
        if moment.saved.schema != self.active.schema {
            bail!("the state schema changed since that moment; it cannot be restored");
        }
        let mut candidate = open_game(&self.engine, &self.module).await?;
        if let Err(error) = restore(&self.engine, &self.module, &mut candidate, &moment.saved.state, host).await {
            candidate.program.close().await;
            return Err(error);
        }
        let mut previous = std::mem::replace(&mut self.active, candidate);
        self.poisoned = false;
        self.snapshot = None;
        self.previous_timestamp = None;
        self.edits = moment.edits.clone();
        previous.program.close().await;
        host.restored();
        Ok(())
    }

    /// Returns to a moment for rollback netplay by issuing one in-place
    /// `Restore` on the live program instance, avoiding a fresh instantiation
    /// and discarded validation frame (netplay games keep all simulation state
    /// inside `SavedState`). If in-place restore fails or an adapter requests
    /// migration, the live instance is marked poisoned and replaced via fresh
    /// validated recovery; if recovery also fails, the runtime remains poisoned
    /// so the broken instance is never reused.
    pub async fn restore_for_replay(&mut self, host: &mut dyn Host, moment: &Moment) -> Result<()> {
        if moment.saved.schema != self.active.schema {
            bail!("the state schema changed since that moment; it cannot be restored");
        }
        let adapter = host.state_adapter();
        adapter.validate()?;
        if self.poisoned {
            self.replace_state(host, &moment.saved.state, None, false, false).await?;
            self.edits = moment.edits.clone();
            return Ok(());
        }
        self.active.discard_pending();
        self.snapshot = None;
        self.poisoned = true;
        let in_place = async {
            let answer = state_request(&mut self.active, Operation::Restore, &moment.saved.state).await?;
            let migration = adapter.migrate(&moment.saved.state, &answer)?;
            Ok::<_, anyhow::Error>(migration.is_none())
        }
        .await;
        if let Ok(true) = in_place {
            self.poisoned = false;
            self.active.instances = Default::default();
            self.active.pending_undo = None;
            self.edits = moment.edits.clone();
            self.previous_timestamp = None;
            host.restored();
            return Ok(());
        }
        self.replace_state(host, &moment.saved.state, None, false, false).await?;
        self.edits = moment.edits.clone();
        Ok(())
    }

    /// Starts a new program from the running state, as a restore does
    /// (what the game keeps outside its state starts over); the clock runs
    /// on. Replays do this where the run they recorded was restored.
    pub async fn reroot(&mut self, host: &dyn Host) -> Result<()> {
        let timestamp = self.previous_timestamp;
        let moment = self.moment().await?;
        self.restore(&mut Quiet(host), &moment).await?;
        self.previous_timestamp = timestamp;
        Ok(())
    }

    /// Replaces the game with a saved state (a quicksave's).
    pub async fn load(&mut self, host: &mut dyn Host, saved: &SavedState) -> Result<()> {
        if saved.schema != self.active.schema {
            bail!("save file state schema changed; cannot load this quicksave");
        }
        let (rendered, answer) = self.replace_state(host, &saved.state, None, true, true).await?;
        if let Some(changes) = answer {
            host.report(&format!("loaded the save; {changes}"));
        }
        self.drawn = Some(rendered);
        self.record().await
    }

    pub async fn scene(&mut self) -> Result<SavedState> {
        ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
        Ok(SavedState {
            schema: self.active.schema,
            state: state_request(&mut self.active, Operation::Scene, &[]).await?,
        })
    }

    /// Replaces the game's scene with a saved one, keeping the rest of its state.
    pub async fn load_scene(&mut self, host: &mut dyn Host, scene: &SavedState) -> Result<()> {
        ensure!(!self.poisoned, "game runtime is poisoned after a failed restore");
        if scene.schema != self.active.schema {
            bail!("scene state schema changed; cannot load this scene");
        }
        let state = state_request(&mut self.active, Operation::Snapshot, &[]).await?;
        let (rendered, answer) = self.replace_state(host, &state, Some(&scene.state), true, true).await?;
        if let Some(changes) = answer {
            host.report(&format!("loaded the scene; {changes}"));
        }
        self.drawn = Some(rendered);
        self.record().await
    }

    pub async fn close(&mut self) {
        self.active.program.close().await;
    }
}

#[cfg(test)]
mod timing_tests {
    use super::*;

    #[test]
    fn housekeeping_is_what_the_phases_leave() {
        let timings = FrameTimings { wait_ms: 2.0, decode_ms: 1.0, validate_ms: 0.5, ..FrameTimings::default() };
        let draw = DrawTimings { render_ms: 1.5, acquire_ms: 0.25, present_ms: 0.25, pace_ms: 1.0 };
        let done = timings.completed(draw, 10.0);
        assert_eq!((done.draw.total_ms(), done.total_ms, done.housekeeping_ms), (3.0, 10.0, 3.5));
        // Increasing an explicit wait must not inflate rendering or housekeeping.
        let delayed = timings.completed(DrawTimings { pace_ms: 101.0, ..draw }, 110.0);
        assert_eq!((delayed.draw.render_ms, delayed.housekeeping_ms), (done.draw.render_ms, done.housekeeping_ms));
        assert_eq!(timings.completed(DrawTimings { render_ms: 9.0, ..draw }, 10.0).housekeeping_ms, 0.0);
    }
}

#[cfg(test)]
mod receive_tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use pen_protocol::boundary::{DRAW_FLOATS, PACKET_HEADER_FLOATS, PACKET_MAGIC, lanes};

    use super::*;
    use crate::program::{Response, Unresponsive, response};

    /// What the scripted program answers, and the buffers it took back.
    #[derive(Default)]
    struct Script {
        answers: Vec<Result<Vec<f32>>>,
        recycled: Vec<Vec<f32>>,
        requests: Vec<(Operation, Vec<f32>)>,
        starts: usize,
    }

    #[derive(Clone, Default)]
    struct Scripted(Rc<RefCell<Script>>);

    struct Answering(Rc<RefCell<Script>>, Option<Operation>);

    impl Scripted {
        fn answer(&self, operations: &[Operation]) {
            self.0.borrow_mut().answers.extend(operations.iter().map(|operation| {
                if *operation == Operation::Frame {
                    return Ok(frame(0));
                }
                Ok(vec![*operation as u8 as f32])
            }));
        }
    }

    impl Backend for Scripted {
        type Module = ();
        type Program = Answering;
        async fn start(&self, _: &()) -> Result<Answering> {
            self.0.borrow_mut().starts += 1;
            Ok(Answering(self.0.clone(), None))
        }
    }

    impl Program for Answering {
        fn schema(&self) -> u32 {
            1
        }
        fn scenes(&self) -> bool {
            false
        }
        fn send(&mut self, operation: Operation, payload: &[f32]) -> Result<()> {
            self.0.borrow_mut().requests.push((operation, payload.to_vec()));
            self.1 = Some(operation);
            Ok(())
        }
        async fn response(&mut self) -> Result<Response> {
            let answer = self.0.borrow_mut().answers.remove(0)?;
            response(self.1.take().unwrap(), answer)
        }
        fn recycle(&mut self, buffer: Vec<f32>) {
            self.0.borrow_mut().recycled.push(buffer);
        }
        fn accept(&mut self) {}
        fn answered(&self) -> Option<Instant> {
            None
        }
        fn memory_bytes(&self) -> usize {
            0
        }
        async fn close(&mut self) {}
    }

    struct Viewer;

    impl Host for Viewer {
        fn viewport(&self) -> Viewport {
            Viewport { width: 64, height: 64 }
        }
        fn validate(&self, _: &RenderFrame) -> Result<()> {
            Ok(())
        }
        fn render(&mut self, _: &RenderFrame, _: &Catalog) -> Result<()> {
            Ok(())
        }
        fn report(&mut self, _: &str) {}
    }

    /// The runtime's futures never wait on a scripted program.
    fn ready<T>(future: impl Future<Output = T>) -> T {
        let mut context = std::task::Context::from_waker(std::task::Waker::noop());
        match std::pin::pin!(future).poll(&mut context) {
            std::task::Poll::Ready(value) => value,
            std::task::Poll::Pending => unreachable!("a scripted program answers at once"),
        }
    }

    /// A Frame response: its echoed operation, then a packet of `draws` draws.
    fn frame(draws: usize) -> Vec<f32> {
        let mut packet = vec![0.0; 1 + PACKET_HEADER_FLOATS];
        packet[0] = Operation::Frame as u8 as f32;
        packet[1 + lanes::header::MAGIC] = PACKET_MAGIC;
        packet[1 + lanes::header::SCHEMA] = 1.0;
        packet[1 + lanes::header::DRAW_COUNT] = draws as f32;
        packet.extend(std::iter::repeat_n(0.0, draws * DRAW_FLOATS));
        packet
    }

    #[test]
    fn invalid_adapter_rejects_restore_and_reload_without_losing_cached_state() {
        struct Misconfigured;
        impl Host for Misconfigured {
            fn viewport(&self) -> Viewport {
                Viewer.viewport()
            }
            fn validate(&self, frame: &RenderFrame) -> Result<()> {
                Viewer.validate(frame)
            }
            fn render(&mut self, _: &RenderFrame, _: &Catalog) -> Result<()> {
                Ok(())
            }
            fn report(&mut self, _: &str) {}
            fn state_adapter(&self) -> Arc<dyn StateAdapter> {
                crate::state::invalid("saved.json: unknown format".into())
            }
        }
        let backend = Scripted::default();
        assert!(ready(GameRuntime::new(&backend, (), Catalog::default(), &mut Misconfigured, None, None)).is_err());
        assert!(backend.0.borrow().requests.is_empty());
        backend.answer(&[Operation::Create, Operation::Frame, Operation::Snapshot]);
        let mut runtime = ready(GameRuntime::new(&backend, (), Catalog::default(), &mut Viewer, None, None)).unwrap();
        let saved = ready(runtime.shared_snapshot()).unwrap();
        backend.0.borrow_mut().requests.clear();
        assert!(ready(runtime.load(&mut Misconfigured, &saved)).is_err());
        assert_eq!(ready(runtime.reload(&mut Misconfigured, (), Catalog::default())), ReloadResult::Rejected);
        assert!(backend.0.borrow().requests.is_empty());
        assert!(Arc::ptr_eq(&saved, &ready(runtime.shared_snapshot()).unwrap()));
    }

    #[test]
    fn tooling_shares_one_snapshot_until_a_sent_frame_or_restore() {
        use Operation::{Create, Frame, Restore, Snapshot};
        let backend = Scripted::default();
        backend.answer(&[Create, Frame, Snapshot]);
        let mut runtime = ready(GameRuntime::new(&backend, (), Catalog::default(), &mut Viewer, None, None)).unwrap();
        let first = ready(runtime.shared_snapshot()).unwrap();
        let again = ready(runtime.shared_snapshot()).unwrap();
        assert!(Arc::ptr_eq(&first, &again));
        assert_eq!(backend.0.borrow().requests.iter().filter(|(op, _)| *op == Snapshot).count(), 1);
        // No timestamp advance is required: zero-delta frames can change state.
        backend.answer(&[Frame, Snapshot]);
        runtime.send(&[]).unwrap();
        ready(runtime.receive(&Viewer)).unwrap();
        let next = ready(runtime.shared_snapshot()).unwrap();
        assert!(!Arc::ptr_eq(&first, &next));
        // Rejection does not roll back mutation. An explicit Snapshot must
        // re-read the guest; it cannot reuse the pre-frame accepted checkpoint.
        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("rejected")));
        runtime.send(&[]).unwrap();
        assert!(ready(runtime.receive(&Viewer)).is_err());
        backend.answer(&[Snapshot]);
        assert!(!Arc::ptr_eq(&next, &ready(runtime.shared_snapshot()).unwrap()));
        backend.answer(&[Restore, Frame, Snapshot]);
        ready(runtime.load(&mut Viewer, &first)).unwrap();
        let restored = ready(runtime.shared_snapshot()).unwrap();
        assert!(!Arc::ptr_eq(&next, &restored));
        backend.answer(&[Snapshot, Restore, Frame, Snapshot]);
        assert_eq!(ready(runtime.reload(&mut Viewer, (), Catalog::default())), ReloadResult::Activated);
        assert!(!Arc::ptr_eq(&restored, &ready(runtime.shared_snapshot()).unwrap()));
    }

    #[test]
    fn frames_decode_into_recycled_ones_and_stopped_programs_reject_them() {
        let backend = Scripted::default();
        let catalog = Catalog { meshes: vec!["m".into()], materials: vec!["x".into()], sounds: Vec::new() };
        // Create, then the frame that proves the program works.
        backend.0.borrow_mut().answers = vec![Ok(vec![Operation::Create as u8 as f32]), Ok(frame(0))];
        let mut runtime = ready(GameRuntime::new(&backend, (), catalog, &mut Viewer, None, None)).unwrap();

        let mut shown = RenderFrame::default();
        shown.draws.reserve(64);
        let reserved = shown.draws.capacity();
        runtime.recycle(shown);
        backend.0.borrow_mut().answers.push(Ok(frame(2)));
        runtime.send(&[]).unwrap();
        let received = ready(runtime.receive(&Viewer)).unwrap();
        assert_eq!(received.draws.len(), 2);
        assert_eq!(received.draws.capacity(), reserved, "decoded into the recycled frame");
        let recycled = backend.0.borrow().recycled.last().map(Vec::len);
        assert_eq!(recycled, Some(frame(2).len()), "the packet's buffer goes back, echoed operation and all");

        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("trapped").context(Unresponsive)));
        runtime.send(&[]).unwrap();
        let error = ready(runtime.receive(&Viewer)).unwrap_err();
        assert!(error.is::<InvalidFrame>() && error.is::<Unresponsive>(), "{error:#}");
        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("trapped")));
        runtime.send(&[]).unwrap();
        assert!(!ready(runtime.receive(&Viewer)).unwrap_err().is::<InvalidFrame>(), "other failures stay fatal");
    }

    #[test]
    fn session_started_follows_initial_restore_or_creation_and_scene_setup() {
        use Operation::{Create, Frame, LoadScene, Restore};
        let cases = [
            (None, None, &[Create, Frame][..], 0),
            (None, Some(1), &[Create, LoadScene, Frame], 0),
            (None, Some(2), &[Create, Frame], 0),
            (Some(1), Some(1), &[Restore, Frame], 1),
            (Some(2), Some(1), &[Create, LoadScene, Frame], 0),
        ];
        for (save_schema, scene_schema, operations, restored) in cases {
            let backend = Scripted::default();
            backend.answer(operations);
            let saved = |schema| SavedState { schema, state: vec![42.0] };
            let runtime = ready(GameRuntime::new(
                &backend,
                (),
                Catalog::default(),
                &mut Viewer,
                save_schema.map(saved),
                scene_schema.map(saved),
            ))
            .unwrap();
            let script = backend.0.borrow();
            assert_eq!(script.requests.iter().map(|(operation, _)| *operation).collect::<Vec<_>>(), operations);
            assert_eq!(
                script.requests.last().unwrap().1,
                [0.0, 64.0, 64.0, 1.0, 0.0, 27.0, restored as f32, 0.0, 0.0, 0.0],
                "save {save_schema:?}, scene {scene_schema:?}"
            );
            assert!(runtime.drawn.is_some(), "startup evaluation was accepted");
        }
    }

    #[test]
    fn session_started_is_absent_from_live_input_recordings_and_state_replacements() {
        use crate::timeline::{Recorded, Timeline};
        use Operation::{Create, Frame, LoadScene, Restore, Snapshot};
        let backend = Scripted::default();
        backend.answer(&[Create, Frame]);
        let catalog = Catalog::default();
        let mut runtime = ready(GameRuntime::new(&backend, (), catalog.clone(), &mut Viewer, None, None)).unwrap();
        backend.0.borrow_mut().requests.clear();
        let moment = Moment { saved: Arc::new(SavedState { schema: 1, state: vec![42.0] }), edits: Edits::default() };

        backend.answer(&[Snapshot, Restore, Frame]);
        assert_eq!(ready(runtime.reload(&mut Viewer, (), catalog)), ReloadResult::Activated);
        backend.answer(&[Restore, Frame]);
        ready(runtime.load(&mut Viewer, &moment.saved)).unwrap(); // F9 takes this path too.
        backend.answer(&[Snapshot, Restore, LoadScene, Frame]);
        ready(runtime.load_scene(&mut Viewer, &moment.saved)).unwrap();
        backend.answer(&[Restore, Frame, Restore]);
        ready(runtime.restore(&mut Viewer, &moment)).unwrap();
        backend.answer(&[Snapshot, Restore, Frame, Restore]);
        ready(runtime.reroot(&Viewer)).unwrap();

        let mut timeline = Timeline::default();
        timeline.keep_history(None);
        timeline.keep_moment(moment);
        let input = runtime.input(&validation_frame(&Viewer)).unwrap();
        backend.answer(&[Frame]);
        runtime.send(&input).unwrap();
        ready(runtime.receive(&Viewer)).unwrap();
        timeline.ran(Recorded { input, ..Recorded::default() });
        assert_eq!(timeline.recording().unwrap().frames[0].input, [0.0, 64.0, 64.0, 0.0, 0.0]);

        backend.answer(&[Restore, Frame]);
        ready(timeline.rewind(&mut runtime, &Viewer, 1, &mut |_, _, _| Ok(()))).unwrap();
        backend.answer(&[Restore, Frame, Restore]);
        ready(timeline.restart(&mut runtime, &Viewer, 0)).unwrap();

        let script = backend.0.borrow();
        assert!(script.answers.is_empty(), "all lifecycle evaluations ran");
        let frames = script.requests.iter().filter(|(operation, _)| *operation == Frame).collect::<Vec<_>>();
        assert_eq!(frames.len(), 8, "reload, load, scene, restore, reroot, live, rewind replay, restart");
        for (_, input) in frames {
            assert_eq!(input, &[0.0, 64.0, 64.0, 0.0, 0.0], "only startup carries SessionStarted");
        }
    }

    #[test]
    fn restore_for_replay_recovers_in_fresh_instance_and_poisons_if_recovery_fails() {
        use Operation::{Create, Frame, Restore};
        let backend = Scripted::default();
        backend.answer(&[Create, Frame]);
        let mut runtime = ready(GameRuntime::new(&backend, (), Catalog::default(), &mut Viewer, None, None)).unwrap();
        let moment = Moment { saved: Arc::new(SavedState { schema: 1, state: vec![7.0] }), edits: Edits::default() };

        // Case 1: in-place Restore fails -> recovers in a fresh instance via replace_state.
        let starts_before = backend.0.borrow().starts;
        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("guest trapped during in-place restore")));
        backend.answer(&[Restore, Frame, Restore]);
        ready(runtime.restore_for_replay(&mut Viewer, &moment)).unwrap();
        assert_eq!(backend.0.borrow().starts, starts_before + 1, "recovered in a fresh instance");
        backend.answer(&[Frame]);
        runtime.send(&[]).unwrap();
        ready(runtime.receive(&Viewer)).unwrap();

        // Case 2: in-place Restore AND fresh recovery both fail -> runtime stays poisoned.
        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("in-place failed")));
        backend.0.borrow_mut().answers.push(Err(anyhow::anyhow!("fresh recovery also failed")));
        assert!(ready(runtime.restore_for_replay(&mut Viewer, &moment)).is_err());
        let requests_after_fail = backend.0.borrow().requests.len();
        assert!(runtime.send(&[]).is_err(), "poisoned runtime refuses send");
        assert!(ready(runtime.shared_snapshot()).is_err(), "poisoned runtime refuses snapshot");
        assert_eq!(
            backend.0.borrow().requests.len(),
            requests_after_fail,
            "poisoned runtime issues no requests to the broken instance"
        );
    }

    #[test]
    fn resolved_retained_hash_matches_across_delta_and_reset_and_normalizes_cut_and_kernel() {
        use pen_protocol::{Instance, ServiceRequest, service};
        let inst = |id: u32, mesh: u32| Instance {
            id_low: id,
            id_high: 0,
            order: id,
            mesh,
            material: 0,
            transform: [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0],
            parameters: None,
        };
        let mut init = RenderFrame {
            retained_enabled: true,
            retained_reset: true,
            instances: vec![inst(1, 0)],
            ..Default::default()
        };
        let scene = crate::instances::Scene::default().resolve(&mut init).unwrap();

        let mut delta = RenderFrame {
            retained_enabled: true,
            retained_reset: false,
            instances: vec![inst(2, 1)],
            ..Default::default()
        };
        let _ = scene.resolve(&mut delta).unwrap();
        let delta_hash = hash_resolved_frame(&mut delta, 26);

        let mut reset = RenderFrame {
            retained_enabled: true,
            retained_reset: true,
            instances: vec![inst(1, 0), inst(2, 1)],
            services: vec![ServiceRequest { service: service::KERNEL, values: vec![1.0, 2.0], ..Default::default() }],
            ..Default::default()
        };
        reset.exposure.cut = true;
        let _ = crate::instances::Scene::default().resolve(&mut reset).unwrap();
        let reset_hash = hash_resolved_frame(&mut reset, 26);

        assert_eq!(delta_hash, reset_hash);
        assert!(reset.exposure.cut, "hashing must not clobber exposure.cut for the renderer");
        assert_eq!(reset.services.len(), 1, "hashing must preserve kernel requests for the host");
    }
}
