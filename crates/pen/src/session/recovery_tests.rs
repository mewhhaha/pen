use super::transport::Run;
use super::*;
use crate::squid_test::tests::{program, signed_leb};
use pen_protocol::boundary::{PACKET_HEADER_FLOATS, PACKET_MAGIC, decode_frame};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

const HANDSHAKE: i32 = 2048;
const CREATE: i32 = 2080;
const SNAPSHOT: i32 = 2112;
const RESTORE: i32 = 2144;
const GOOD: i32 = 4096;
const BAD: i32 = 8192;
/// Paused by a rejected frame, to play on after a valid reload.
const REJECTED: Run = Run::Paused { steps: 0, resume_after_reload: true };
const DECODER_ERROR: &str = "game returned a truncated, oversized or nonfinite frame";

struct TickingOverlay(Arc<AtomicUsize>);

impl Overlay for TickingOverlay {
    fn window_event(&mut self, _: &Window, _: &WindowEvent) -> bool {
        true
    }

    fn update(&mut self, _: &mut Session, _: Option<&Window>) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }

    fn paint(&mut self, _: &wgpu::Device, _: &wgpu::Queue, _: &wgpu::Texture) {}

    fn wants_pointer(&self) -> bool {
        false
    }
}

fn integer(value: i32) -> Vec<u8> {
    [vec![0x41], signed_leb(value)].concat()
}

fn load(address: i32) -> Vec<u8> {
    [integer(address), vec![0x28, 2, 0]].concat()
}

fn store(address: i32, value: Vec<u8>) -> Vec<u8> {
    [integer(address), value, vec![0x36, 2, 0]].concat()
}

fn request(offset: u8) -> Vec<u8> {
    [load(0), vec![0x2a, 2, offset, 0xa8]].concat()
}

fn exchange() -> Vec<u8> {
    // main's host callback, with its returned request pointer kept at 0.
    [integer(0), vec![0x20, 0], load(20), vec![0x10, 0, 0x36, 2, 0]].concat()
}

fn packet(red: f32) -> Vec<f32> {
    use pen_protocol::boundary::lanes::header;
    let mut packet = vec![0.0; PACKET_HEADER_FLOATS];
    packet[header::MAGIC] = PACKET_MAGIC;
    packet[header::SCHEMA] = 1.0;
    for start in [header::VIEW, header::PROJECTION, header::SHADOW_VIEW] {
        for diagonal in [0, 5, 10, 15] {
            packet[start + diagonal] = 1.0;
        }
    }
    packet[header::CLEAR] = red;
    packet[header::CLEAR + 3] = 1.0;
    packet[header::LIGHT_DIRECTION + 1] = 1.0;
    packet[header::QUALITY_MSAA] = 1.0;
    packet[header::QUALITY_SCALE] = 1.0;
    packet[header::FOG_HEIGHT] = 1.0;
    packet[header::FOG_NOISE_SCALE] = 1.0;
    packet[header::EXPOSURE_HIGH] = 1.0;
    packet[header::EXPOSURE_RANGE_LOW] = -10.0;
    packet[header::EXPOSURE_RANGE_HIGH] = 10.0;
    packet[header::EXPOSURE_TARGET] = 0.18;
    packet[header::GRADE_CONTRAST] = 1.0;
    packet[header::GRADE_PIVOT] = 0.18;
    packet[header::GRADE_SATURATION] = 1.0;
    for offset in 0..3 {
        packet[header::GRADE_GAMMA + offset] = 1.0;
        packet[header::GRADE_GAIN + offset] = 1.0;
    }
    packet
}

/// Mutable state advances independently of output publication. Every request
/// still checks that malformed output was not acknowledged as published; a
/// following Snapshot observes the already advanced live simulation.
fn guest(engine: &wasmtime::Engine, bad: &[f32], reject_after: i32, red: f32) -> GuestModule {
    GuestModule::new(engine, &guest_bytes(bad, reject_after, red, false), None).unwrap()
}

fn guest_bytes(bad: &[f32], reject_after: i32, red: f32, trap: bool) -> Vec<u8> {
    guest_bytes_with_restore_fault(bad, reject_after, red, trap, false)
}

fn guest_bytes_with_restore_fault(
    bad: &[f32],
    reject_after: i32,
    red: f32,
    trap: bool,
    restore_fault: bool,
) -> Vec<u8> {
    // Memory: request, frame count, rejected candidate, state, candidate, reply.
    let mut main = store(20, integer(HANDSHAKE));
    main.extend(exchange());
    main.extend([0x03, 0x40]); // loop
    main.extend([load(8), request(4), vec![0x71, 0x04, 0x40, 0x00, 0x0b]].concat());
    main.extend(store(12, load(16))); // publish live mutation regardless of renderer acknowledgement
    main.extend(store(8, integer(0)));
    main.extend(store(16, load(12)));
    main.extend([request(8), vec![0x45, 0x04, 0x40], integer(0), vec![0x0f, 0x0b]].concat());
    for (operation, reply, action) in [
        (1, CREATE, store(16, integer(40))),
        (3, SNAPSHOT, [integer(SNAPSHOT + 8), load(12), vec![0xb2, 0x38, 2, 0]].concat()),
        // A reload receives an explicit current live checkpoint, including a
        // rejected frame's simulation mutations.
        (
            4,
            RESTORE,
            [
                request(12),
                integer(41), // The initial history moment precedes the first live input.
                vec![0x48, 0x04, 0x40, 0x00, 0x0b],
                store(16, request(12)),
                store(24, integer(i32::from(restore_fault))),
            ]
            .concat(),
        ),
    ] {
        main.extend(
            [
                request(8),
                integer(operation),
                vec![0x46, 0x04, 0x40],
                action,
                store(20, integer(reply)),
                exchange(),
                vec![0x0c, 1, 0x0b],
            ]
            .concat(),
        );
    }
    // Only Frame remains. Its third response fails, after startup and one live frame.
    main.extend([request(8), integer(2), vec![0x47, 0x04, 0x40, 0x00, 0x0b]].concat());
    main.extend(store(4, [load(4), integer(1), vec![0x6a]].concat()));
    main.extend(store(16, [load(12), integer(1), vec![0x6a]].concat()));
    main.extend(store(20, integer(GOOD)));
    let mut failure = Vec::new();
    if trap {
        failure.push(0x00); // unreachable kills the guest invocation.
    }
    let mut reject = [load(4), integer(reject_after), vec![0x4e]].concat();
    if restore_fault {
        reject.extend(load(24));
        reject.push(0x72); // or: a restored instance rejects its first frame.
    }
    main.extend(
        [reject, vec![0x04, 0x40], failure, store(8, integer(1)), store(20, integer(BAD)), vec![0x0b]].concat(),
    );
    main.extend(exchange());
    main.extend([0x0c, 0, 0x0b]);
    main.extend(integer(0));
    main.push(0x0b);
    let mut good = packet(red);
    if restore_fault {
        good[pen_protocol::boundary::lanes::header::LOAD_REQUESTED] = 1.0;
    }
    let good = [vec![2.0], good].concat();
    let bad = [vec![2.0], bad.to_vec()].concat();
    program(
        main,
        &[
            (HANDSHAKE, &[4670544.0, 2.0, 1.0, 0.0]),
            (CREATE, &[1.0, 40.0]),
            (SNAPSHOT, &[3.0, 0.0]),
            (RESTORE, &[4.0, 42.0]),
            (GOOD, &good),
            (BAD, &bad),
        ],
    )
}

fn catalog() -> Catalog {
    Catalog { meshes: Vec::new(), materials: Vec::new(), sounds: Vec::new() }
}

fn start(engine: &wasmtime::Engine, gpu: Gpu, directory: &Path, module: GuestModule, dev: bool) -> Session {
    Session::start(
        Options {
            frames: 0,
            screenshot: None,
            record: None,
            fps: Some(60.0),
            mute: true,
            audio_buffer: None,
            dev,
            script: Vec::new(),
            headless: true,
            // The preserved-frame assertion observes the scene after startup fades.
            settle: true,
        },
        Paths::new(
            directory.to_owned(),
            Some(directory.join("assets")),
            None,
            Some(directory.join("shots")),
            Some(directory.join("data")),
        ),
        engine.clone(),
        module,
        catalog(),
        gpu,
        None,
    )
    .unwrap()
}

#[test]
fn malformed_native_frames_pause_without_rolling_back_simulation() {
    // Debug builds retain several native sessions on the stack during recovery.
    std::thread::Builder::new()
        .stack_size(squid_host::GUEST_STACK_BYTES + (8 << 20))
        .spawn(check_frame_recovery)
        .unwrap()
        .join()
        .unwrap();
}

fn check_frame_recovery() {
    let directory = PathBuf::from("/var/tmp").join(format!(
        "pen-frame-recovery-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir_all(directory.join("assets")).unwrap();
    let engine = squid_host::engine().unwrap();
    // A missing GPU is a failure, never a successful skipped regression.
    let mut gpu = Gpu::headless((32, 24), &directory.join("assets"), false).unwrap();
    let mut truncated = packet(1.0);
    truncated[3] = 1.0; // Claims a draw but supplies no draw lanes.
    let mut oversized = packet(1.0);
    oversized.push(0.0);
    let mut nonfinite = packet(1.0);
    nonfinite[52] = f32::NAN;
    // The browser runs these exact version-2 guest binaries, including their
    // publication acknowledgements, and compares native decoder diagnostics.
    if let Some(path) = std::env::var_os("PEN_DIAGNOSTIC_FIXTURES") {
        let path = PathBuf::from(path);
        std::fs::create_dir_all(&path).unwrap();
        let mut expected = Vec::new();
        for (name, bad) in [("truncated", &truncated), ("oversized", &oversized), ("nonfinite", &nonfinite)] {
            std::fs::write(path.join(format!("{name}.wasm")), guest_bytes(bad, 3, 1.0, false)).unwrap();
            expected.push(serde_json::json!({"name": name, "diagnostic": format!("{:#}", decode_frame(bad, 1, &catalog()).err().unwrap())}));
        }
        std::fs::write(path.join("good.wasm"), guest_bytes(&nonfinite, i32::MAX, 0.0, false)).unwrap();
        std::fs::write(path.join("startup.wasm"), guest_bytes(&nonfinite, 1, 1.0, false)).unwrap();
        std::fs::write(
            path.join("restore.wasm"),
            guest_bytes_with_restore_fault(&nonfinite, i32::MAX, 1.0, false, true),
        )
        .unwrap();
        std::fs::write(
            path.join("quicksave.bin"),
            pen_runtime::snapshot::encode(&pen_runtime::snapshot::SavedState { schema: 1, state: vec![42.0] }).unwrap(),
        )
        .unwrap();
        std::fs::write(path.join("recovery.json"), serde_json::to_vec(&expected).unwrap()).unwrap();
    }
    for bad in [&truncated, &oversized, &nonfinite] {
        assert_eq!(decode_frame(bad, 1, &catalog()).err().unwrap().root_cause().to_string(), DECODER_ERROR);
        for overlap in [false, true] {
            let shot = directory.join("shots/rejected.png");
            if shot.exists() {
                std::fs::remove_file(&shot).unwrap();
            }
            let mut session = start(&engine, gpu, &directory, guest(&engine, bad, 3, 1.0), true);
            let updates = Arc::new(AtomicUsize::new(0));
            session.overlay = Some(Box::new(TickingOverlay(updates.clone())));
            let trace = directory.join("frames.trace");
            let recording = directory.join("frames.penrec");
            session
                .playback(
                    Playback {
                        overlap,
                        trace: Some(trace.clone()),
                        record_input: Some(recording.clone()),
                        ..Playback::default()
                    },
                    None,
                )
                .unwrap();
            session.script = Some(Script::new(vec![Step::Wait(1), Step::Shot("rejected".into()), Step::Wait(100)]));
            assert!(session.step(None).unwrap());
            assert_eq!(session.overlap.flight.is_some(), overlap);
            assert_eq!(session.last.as_ref().unwrap().clear.r, 1.0);
            session.input.enqueue(GameEvent::KeyDown("a".into()));
            assert!(session.step(None).unwrap());
            assert_eq!(session.transport.run(), REJECTED);
            assert!(session.overlap.flight.is_none());
            assert_eq!(session.timeline.position(), 1);
            assert_eq!(session.timeline.head(), 1);
            assert_eq!(session.last.as_ref().unwrap().clear.r, 1.0);
            assert_eq!(session.runtime.snapshot().unwrap().state, [43.0]);
            assert!(shot.exists());
            let captured = image::open(&shot).unwrap().into_rgba8();
            assert_eq!(captured.dimensions(), (32, 24));
            assert!(captured.pixels().all(|pixel| pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255));
            let events = session.input.next_frame(0.0, Viewport { width: 32, height: 24 }).events;
            assert!(matches!(events.as_slice(), [GameEvent::FocusLost]));
            for _ in 0..3 {
                assert!(session.step(None).unwrap());
                assert!(session.transport.paused());
                assert_eq!(session.timeline.position(), 1);
                assert_eq!(session.last.as_ref().unwrap().clear.r, 1.0);
            }
            assert_eq!(updates.load(Ordering::Relaxed), 5);
            session.trace.as_mut().unwrap().flush().unwrap();
            session.stop_recording().unwrap();
            assert_eq!(std::fs::read_to_string(&trace).unwrap().lines().count(), 1);
            assert_eq!(recording::read(&recording).unwrap().frames.len(), 1);

            // An invalid replacement is delivered while paused and stays rejected.
            session.build = Some((guest(&engine, bad, 1, 0.0), catalog()));
            assert!(session.step(None).unwrap());
            assert_eq!(session.transport.run(), REJECTED);
            assert_eq!(session.runtime.snapshot().unwrap().state, [43.0]);
            assert_eq!(session.last.as_ref().unwrap().clear.r, 1.0);
            session.build = Some((guest(&engine, bad, i32::MAX, 0.0), catalog()));
            assert!(session.step(None).unwrap());
            assert_eq!(session.transport.run(), Run::Playing);
            assert_eq!(session.last.as_ref().unwrap().clear.r, 0.0);
            assert_eq!(session.timeline.position(), 2);
            // Drain the overlapped frame before a Snapshot request.
            session.overlap.enabled = false;
            if session.overlap.flight.is_some() {
                assert!(session.step(None).unwrap());
            }
            assert!(session.runtime.snapshot().unwrap().state[0] > 42.0);
            gpu = session.finish().unwrap();
        }

        // Production runs retain the precise decoder error as the cause.
        let mut session = start(&engine, gpu, &directory, guest(&engine, bad, 3, 1.0), false);
        assert!(session.step(None).unwrap());
        let error = session.step(None).unwrap_err();
        assert_eq!(error.root_cause().to_string(), DECODER_ERROR);
        let diagnostic = format!("{error:#}");
        if bad[52].is_nan() {
            assert!(diagnostic.contains("header.clear.r at frame lane 52: expected a finite float32, got NaN"));
        } else {
            assert!(error.downcast_ref::<pen_protocol::diagnostic::FrameDiagnostic>().is_some());
        }
        assert!(!session.transport.paused());
        assert_eq!(session.runtime.snapshot().unwrap().state, [43.0]);
        gpu = session.finish().unwrap();
    }

    // A deliberate single step stays paused when the corrected build arrives.
    let mut session = start(&engine, gpu, &directory, guest(&engine, &truncated, 3, 1.0), true);
    assert!(session.step(None).unwrap());
    session.pause();
    session.step_frames(1);
    assert!(session.step(None).unwrap());
    assert_eq!(session.transport.run(), Run::Paused { steps: 0, resume_after_reload: false });
    assert_eq!(session.runtime.snapshot().unwrap().state, [43.0]);
    // Exercise the real development watcher while redraws keep the app alive.
    std::fs::write(
        directory.join("assets/catalog.json"),
        r#"{"meshes":["unused.mesh"],"materials":["unused.material"],"sounds":[]}"#,
    )
    .unwrap();
    std::fs::write(directory.join("game.wasm"), guest_bytes(&truncated, i32::MAX, 0.0, false)).unwrap();
    let deadline = Instant::now() + std::time::Duration::from_secs(5);
    while session.last.as_ref().unwrap().clear.r == 1.0 {
        assert!(Instant::now() < deadline, "development watcher did not deliver the corrected build");
        assert!(session.step(None).unwrap());
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    assert!(session.transport.paused());
    assert_eq!(session.timeline.position(), 1);
    assert_eq!(session.last.as_ref().unwrap().clear.r, 0.0);
    gpu = session.finish().unwrap();
    let trapped = GuestModule::new(&engine, &guest_bytes(&truncated, 3, 1.0, true), None).unwrap();
    let mut session = start(&engine, gpu, &directory, trapped.clone(), true);
    assert!(session.step(None).unwrap());
    assert!(session.step(None).unwrap());
    assert_eq!(session.transport.run(), REJECTED);
    assert_eq!(session.timeline.position(), 1);
    assert_eq!(session.last.as_ref().unwrap().clear.r, 1.0);
    // Even an immediately queued reload needs a live, restored guest.
    session.build = Some((guest(&engine, &truncated, 1, 0.0), catalog()));
    assert!(session.step(None).unwrap());
    assert_eq!(session.transport.run(), REJECTED);
    assert_eq!(session.timeline.position(), 1);
    assert_eq!(session.runtime.snapshot().unwrap().state, [42.0]);
    session.build = Some((guest(&engine, &truncated, i32::MAX, 0.0), catalog()));
    assert!(session.step(None).unwrap());
    assert_eq!(session.transport.run(), Run::Playing);
    assert_eq!(session.last.as_ref().unwrap().clear.r, 0.0);
    assert_eq!(session.timeline.position(), 2);
    gpu = session.finish().unwrap();

    let mut session = start(&engine, gpu, &directory, trapped, false);
    assert!(session.step(None).unwrap());
    let error = session.step(None).unwrap_err();
    assert!(!error.is::<crate::game::InvalidFrame>());
    assert!(format!("{error:#}").contains("unreachable"));
    assert!(!session.transport.paused());
    drop(session.finish().unwrap());
    std::fs::remove_dir_all(directory).unwrap();
}
