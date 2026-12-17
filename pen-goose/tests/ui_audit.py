"""Audit the same guest through a clean picture, a file and the dev tools protocol."""

import os
import re
import signal
import socket
import struct
import subprocess
from pathlib import Path

from mesh import VERTEX, frame, make_frames, scene_packet


def audit_game(game, fixed=False):
    a = game / "assets"
    a.mkdir(parents=True, exist_ok=True)
    (game / "game.json").write_text('{"name":"audit","title":"Audit"}')
    (a / "catalog.json").write_text('{"meshes":[],"materials":["flat.json"],"sounds":[]}')
    (a / "flat.json").write_text('{"shader":"flat.wgsl","lighting":"unlit","color":[1,1,1,1]}')
    (a / "flat.wgsl").write_text(
        VERTEX + "@fragment fn fragment(c: Corner) -> @location(0) vec4f { return c.color; }"
    )

    def node(id, role, name="", focus=0, hidden=0, modal=0, parent=0, rect=(2, 2, 60, 30), focusable=0):
        return [
            id,
            parent,
            role,
            *rect,
            focusable,
            focus,
            0,
            hidden,
            modal,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            len(name),
            len(name),
            0,
            *map(ord, name),
        ]

    def pic(rows):
        header = scene_packet(lambda *_: frame(False)[:266], 1)
        header[3] = header[235] = 0
        header[67] = header[69] = 1
        header[157:159] = [0, 0]
        header[8] = 1
        data = [lane for row in rows for lane in row]
        header[159:161] = [len(rows), len(data)]
        return header + [8, 8, 31, 10, 0, 0, 1, 1, 0.25, 0.25, 0.25, 1, 0, 0, 0, 0, 0] + data

    controls = [
        node(42, 3, "", 1, focusable=1, rect=(-1, 0, 18, 16)),
        node(65, 10, "Edit", modal=1),
        node(7, 3, "hidden", 1, 1),
        node(42, 10, "dup", 1, modal=1),
        node(98, 1, "Label", 1),
        node(12, 1, "", parent=3),
    ]
    p = pic(controls)
    make_frames(game, p, p, p if fixed else pic([node(98, 0)]), startup=pic([]))


def check_audit(pen, scratch):
    game = Path(scratch) / "audit-game"
    audit_game(game)
    report = game / "diagnostics" / "audit.txt"
    command = [pen, "run", "--game", game, "--size", "128x80", "--data", game / "data"]
    subprocess.run(
        [*command, "--frames", "3"],
        env=dict(os.environ, PEN_A11Y_AUDIT=str(report)),
        check=True,
        capture_output=True,
    )
    text = report.read_text()
    assert text.count("frame ") == 2 and text.endswith("frame 2\nno findings\n\n"), text
    assert text.count("unnamed: ") == 1 and text.count("\nfocus: ") == 6, text
    assert 'contrast: text #0x62 "Label": its text\'s contrast is 2.0:1, below 4.5:1' in text
    assert "size: button #0x2a is 18x16 pixels" in text
    print("[PASS] accessibility report, duplicate and hidden nodes, modal focus, contrast and changes")

    if not Path(pen).with_name("pen-socket").is_file():
        return
    audit_game(game, fixed=True)
    proc = subprocess.Popen(
        [*command, "--devtools-listen", "127.0.0.1:0"],
        start_new_session=True,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        line = proc.stderr.readline()
        port = re.search(r"127\.0\.0\.1:(\d+)", line)
        assert port, line
        with (
            socket.create_connection(("127.0.0.1", int(port[1])), timeout=10) as sock,
            sock.makefile("rb") as stream,
        ):

            def ask(i, op):
                sock.sendall(struct.pack("<I8f", 8, i, 5, op, 0, 0, 0, 0, 0))
                (size,) = struct.unpack("<I", stream.read(4))
                lanes = struct.unpack(f"<{size}f", stream.read(size * 4))
                assert lanes[:2] == (i, 0) and lanes[3] == size - 4, lanes
                return lanes

            ask(1, 4)
            before = ask(2, 33)
            after = ask(3, 33)
            assert before[2] == 7 and after[2] == 9, (before[2], after[2])
            at = 4
            results = []
            while at < len(after):
                kind, node, value, length = after[at : at + 4]
                at += 4
                results.append((kind, node, value, "".join(map(chr, map(int, after[at : at + int(length)])))))
                at += int(length)
            assert [r[0] for r in results] == [0, 1, 1, 1, 1, 1, 1, 2, 3], results
            assert results[-2][1] == 98 and 2.02 < results[-2][2] < 2.03
            assert all(r[3] in text for r in results)
            print("[PASS] paused remote audit returns tree findings then clean frame measurements")
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
        proc.wait(timeout=10)
