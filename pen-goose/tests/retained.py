"""Frame rejection and scene history across a language-neutral guest boundary."""
from pathlib import Path
import subprocess

from services import development_steps
from mesh import IDENTITY, frame, make_frames, prepare_mesh


def scene(entries=(), removed=(), reset=False, after=0, enabled=True):
    header = frame(False)[:266]
    header[3] = header[8] = header[157] = header[158] = header[235] = 0
    header[176:181] = [int(enabled), int(reset), after, len(entries), len(removed)]
    for item in entries:
        header.extend([item & 65535, item >> 16, 9, 0, 0, *IDENTITY, 0, 0, 0, 0, 0])
    for item in removed:
        header.extend([item & 65535, item >> 16])
    return header


def witness(entries, reset=False, moved=False):
    p = scene(entries, reset=reset)
    header, instances = p[:266], p[266:]
    if entries:
        # Two IDs with the same low half are sorted by their full identity.
        instances[21:26] = [4, 0.1, 0.2, 0.3, 0.4]
        if moved:
            instances[5 + 12] = 0.5
    header[3] = 1
    header[9:12] = [1, 1, 3]
    header[157:163] = [1, 8, 1, 26, 2, 17]
    header[165] = 2
    header[194] = int(reset)
    header[235:237] = [1, 1]
    header[244] = 1
    # Decoding turns -0 into integer zero for flags and references.
    zero = 0 if reset else -0.0
    header[68] = zero
    header[69] = 0  # Keep the original render scale of the Rust hash fixture.
    draw = [zero, zero, *IDENTITY, 4, 1, 0, 0, 0, 1]
    inset = [0, 0, 100, 100, *IDENTITY, *IDENTITY, *([0] * 9), 1, 1, 0]
    field = [0, 1, 1, 0, 0, 1, 1, 0.5]
    ui = [1, zero, 0, *([0] * 18), 2, 2, 0, 65, 66]
    # A kernel request is ephemeral, while the platform request is observable.
    services = [1, 15, 3, 0, 0, 0, 0, 1, int(reset), 2, 3, 0, 0, 0, 0, 0, 0]
    poses = [0, 0, 0, 1, 0, 0, 0, 0, 1, 1]
    targets = [0, 0, 0, *IDENTITY, 0, 0, 0, 0.25, 0, *IDENTITY]
    return [*header, *draw, *inset, *draw, 1, 2, 3, *field, *ui, *services,
            *poses, *instances, *targets, 1, 2, 3, 4, 5, 6, 7, 8]


def invalid_sections():
    for slot, sizes, data, why in [
        (2, [1], [1], "state inside the guest"),
        (4, [1, 1], [8], "solids[0].faces"),
        (6, [1], [3, *IDENTITY, 1], "decal"),
        (68, [2], [], "header"),
        (159, [1, 24], [0] * 21 + [10, 0, 0], "ui[0].text"),
        (159, [1, 26], [0] * 21 + [2, 1, 2, 65, 66], "ui[0].description_length"),
        (249, [1], [17, 0, 0, 0], "haptic"),
        (260, [99], [], "header"),
    ]:
        p = scene()
        p[slot:slot + len(sizes)] = sizes
        yield p + data, why


def check_retained(pen, tmp):
    game = Path(tmp) / "retained"
    prepare_mesh(game)
    high = 0xFFFF0003
    good = scene([high, 3], reset=True)
    # Both identities must still exist after the rejected operation, even
    # when the first deletion in the rejected batch would have succeeded.
    finish = scene(removed=[3, high])
    bad_count = scene([3])
    bad_count[266+21] = 2
    bad_id = scene(removed=[3])
    bad_id[266] = 1.5
    bad_matrix = scene([3])
    bad_matrix[266+5] = 0
    bad_joint = scene(removed=[3])
    bad_joint[235] = 1
    bad_joint.extend([0, 0, 1, *IDENTITY])
    cases = [
        (scene(removed=[3, 8]), "unknown retained"),
        (scene([3, 3]), "duplicate retained"),
        (scene([high], removed=[high]), "duplicate retained"),
        (scene([3], enabled=False), "retained_enabled"),
        (scene(after=1), "insertion exceeds"),
        (scene(reset=True, removed=[3]), "unknown retained"),
        (bad_count, "parameters"),
        (bad_id, "instance_removals[0]."),
        (bad_matrix, "transform"),
        (bad_joint, "bone matrix"),
        *invalid_sections(),
    ]
    for bad, why in cases:
        make_frames(game, good, bad, finish)
        run = subprocess.run([pen, "run", *development_steps(game, 3)], text=True, capture_output=True, check=True)
        assert "frames=2 " in run.stdout and "rejected=1" in run.stdout and why in run.stderr, run
    make_frames(game, scene([high]), good, finish)
    run = subprocess.run([pen, "run", *development_steps(game, 3)], text=True, capture_output=True, check=True)
    assert "frames=2 " in run.stdout and "rejected=1" in run.stdout and "requires a reset" in run.stderr, run
    print("[PASS] retained reset, duplicate and unknown IDs, draw validation and atomic rejection")

    # Reference hashes from pen-protocol::decode_frame and pen-runtime's
    # Scene::apply / hash_resolved_frame. The third frame moves one object
    # and must append a motion with its previous transform.
    make_frames(game, witness([high, 3], reset=True), witness([]), witness([high], moved=True))
    pairs = game / "pairs"
    subprocess.run([pen, "packets", pairs, "--game", game, "--frames", "4"], check=True, capture_output=True)
    _, reset, delta, moved = [row.split() for row in (pairs / "hashes.txt").read_text().splitlines()]
    assert reset[2] != delta[2] and reset[3] == delta[3] == "1a0a8f6eb0765064", (reset, delta)
    assert moved[3] == "3e5cb513ccfe9309", moved
    print("[PASS] retained reset and delta, remapped targets, kernel filtering and previous transforms")

    wat = game / "mesh.wat"
    wasm = game / "game.wasm"
    src = wat.read_text()
    for broken in [
        src.replace("(data (i32.const 4)", "(data (i32.const 0)").replace(
            "(local.set $reply (i32.const 4))", "(local.set $reply (i32.const 0))"),
        src.replace("i32.const 32768)", "i32.const 0)"),
    ]:
        wat.write_text(broken)
        subprocess.run(["wat2wasm", wat, "-o", wasm], check=True)
        run = subprocess.run([pen, "run", game, "--frames", "1"], text=True, capture_output=True)
        assert run.returncode and "invalid_abi" in run.stderr, run
    print("[PASS] address zero rejected for both guest replies and allocations")
