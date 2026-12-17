"""Cross-check seeded gameplay inputs and replay against Rust Pen."""
from pathlib import Path
from edits import editor
from services import make_guest


def check_gameplay(tmp, pen, run):
    root = Path(tmp) / "gameplay checks"
    game = root / "editor"
    base = [pen, "fuzz", "--game", str(game)]
    editor(game, [(11, "mark"), (22, "mark"), (None, "undo"), (None, "redo"),
                  (44, "save"), (45, "load")])
    result = run([*base, "--frames", "45", "--seed", "41", "--runs", "2"])
    assert "seed 41: 6 steps, 45 frames" in result.stderr
    assert "seed 42: 11 steps, 45 frames" in result.stderr
    assert not list(root.rglob("quicksave.bin"))
    run([*base, "--frames", "30", "--script", "ui=0x1f,set_value,0.25 ui=0XFFFFFF,collapse ui=7,4"])
    for token in ("ui=0,activate", "ui=1,other", "ui=2,8", "ui=9,focus,"):
        assert run([*base, "--frames", "1", "--script", token], check=False).returncode == 1

    # A deliberate in-game assertion on the sixth active frame. The Rust
    # runner removes all other steps, leaving just the drag and its moves.
    editor(game, [(i, "") for i in range(6)], verify={6: 123})
    modes = [("vm", [])]
    if Path(pen).with_name("pen-guest").exists():
        modes.append(("compiled", ["--aot"]))
    for label, mode in modes:
        dest = root / label / "replays"
        failed = run([*base, *mode, "--seed", "43", "--runs", "1", "--frames", "120",
                      "--out", str(dest)], check=False)
        assert failed.returncode == 1 and "at frame 78 after 8 steps" in failed.stderr, failed
        assert "cut down to 1 steps in 9 runs" in failed.stderr
        path = dest / "seed-43.steps"
        assert path.read_text().splitlines()[-1] == "drag=923,46,879,125"
        again = run([*base, *mode, "--script-file", str(path), "--frames", "6"], check=False)
        assert again.returncode == 1 and 'breaks "no trap" at frame 5' in again.stderr
        run([*base, *mode, "--script-file", str(path), "--frames", "5"])
    print("[PASS] seeded gameplay, in-memory edits, script reduction and replay")

    # A move, a platform reply spelling 'fuzz', then an unknown service.
    # No preferences, device events or live kernel advertisements.
    check = """
        (if (f32.ne (f32.load (i32.const 32792)) (f32.const 5)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32800)) (f32.const 5)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32820)) (f32.const 13)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32836)) (f32.const 4)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32848)) (f32.const 102)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32868)) (f32.const 122)) (then unreachable))
        (if (f32.ne (f32.load (i32.const 32884)) (f32.const 3)) (then unreachable))
    """
    make_guest(game, [(1, 3, 0, [0]*4, []), (2, 11, 0, [0]*4, [])], second_frame=check)
    run([*base, "--script", "wait=1 move=1,1", "--frames", "30"])
    # The second live reply is deliberately invalid, leaving an AOT
    # program suspended at exchange. Reduction must start a fresh guest.
    make_guest(game, [], second_frame="(f32.store (i32.const 72) (f32.const 0))")
    for label, mode in modes:
        dest = root / label / "packet"
        invalid = run([*base, *mode, "--runs", "1", "--frames", "2", "--out", str(dest)], check=False)
        assert invalid.returncode == 1 and "broke a valid packet at frame 1" in invalid.stderr, invalid
        assert "cut down to 0 steps" in invalid.stderr
    print("[PASS] deterministic platform replies, unknown service and fresh guest after invalid packet")
