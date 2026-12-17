"""Game controls shared by the browser and the native accessibility clients."""

import json
import os
import subprocess
import wave

from mesh import make_frames
from services import frame_header, make_guest


def controls(game, *, writable=False, dismiss=False, settle=False):
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["bell.wav"]}')
    with wave.open(str(assets / "bell.wav"), "wb") as stream:
        stream.setparams((1, 2, 22050, 0, "NONE", "PCM"))
        stream.writeframes(bytes(4410))
    (assets / "captions.json").write_text('{"bell.wav":"Chime"}')
    (game / "text.json").write_text('{"label":"A"}')
    (game / "locales").mkdir()
    (game / "locales/ar.json").write_text('{"label":"ب"}')

    def node(key, parent, role, name, desc="", value="", **attrs):
        text = list(map(ord, name + desc + value))
        lanes = [key, parent, role, 0, 0, 100, 40] + [0] * 14 + [len(text), len(name), len(desc)] + text
        for field, lane in attrs.items():
            lanes[
                {
                    "focus": 7,
                    "focused": 8,
                    "disabled": 9,
                    "hidden": 10,
                    "modal": 11,
                    "checked": 12,
                    "selected": 14,
                    "live": 15,
                    "number": 16,
                    "high": 18,
                    "actions": 20,
                }[field]
            ] = lane
        return lanes

    ui = [
        node(1, 0, 3, "Play", checked=1, actions=4),
        node(2, 0, 10, "Confirm", modal=1),
        node(3, 2, 3, "Exit", focus=1, focused=1, actions=4),
        node(4, 2, 8, "Difficulty"),
        node(5, 4, 9, "Hard", focus=1, selected=2),
        node(6, 2, 0, "Locked", disabled=1),
        node(7, 6, 3, "Unavailable", actions=4),
        node(8, 2, 1, "Hidden", hidden=1),
        node(9, 8, 1, "Child"),
        node(8, 2, 3, "Duplicate"),
    ]
    # Changes are made by guest code only after it receives a matching UI action.
    number = 64 + 4 * (2 + 266 + 7 + sum(map(len, ui)) + 16)
    ui.append(
        node(
            10, 2, 6, "Volume", "Music", "Medium", focus=1, number=50, high=100, actions=56 if writable else 24
        )
    )
    change = f"""
      (if (i32.and (f32.eq (f32.load (i32.const 32792)) (f32.const 1))
            (i32.and (f32.eq (f32.load (i32.const 32800)) (f32.const 12))
              (i32.and (f32.eq (f32.load (i32.const 32804)) (f32.const 3))
                       (f32.eq (f32.load (i32.const 32808)) (f32.const 10)))))
        (then (f32.store (i32.const {number}) (f32.const 60))))"""
    if dismiss:
        hidden = 64 + 4 * (2 + 266 + 7 + len(ui[0]) + 10)
        change += f"""
          (if (i32.and (f32.gt (f32.load (i32.const 32792)) (f32.const 0))
                (i32.and (f32.eq (f32.load (i32.const 32800)) (f32.const 1))
                         (f32.eq (f32.load (i32.const 32804)) (f32.const 32))))
            (then (f32.store (i32.const {hidden}) (f32.const 1))
                  (f32.store (i32.const {hidden + 4}) (f32.const 0))))"""
    if writable:
        old_focus = 64 + 4 * (2 + 266 + 7 + len(ui[0]) + len(ui[1]) + 8)
        change += f"""
          (if (i32.and (f32.eq (f32.load (i32.const 32792)) (f32.const 1))
                 (i32.and (f32.eq (f32.load (i32.const 32800)) (f32.const 12))
                          (f32.eq (f32.load (i32.const 32808)) (f32.const 10))))
            (then
              (if (f32.eq (f32.load (i32.const 32804)) (f32.const 0))
                (then (f32.store (i32.const {old_focus}) (f32.const 0))
                      (f32.store (i32.const {number - 32}) (f32.const 1))))
              (if (f32.eq (f32.load (i32.const 32804)) (f32.const 5))
                (then (f32.store (i32.const {number}) (f32.load (i32.const 32812)))))))"""
    declarations = ""
    if settle:
        # Keep changing while the accessibility client is disconnected.
        declarations = "(global $ticks (mut i32) (i32.const 0))"
        change += f"""
          (if (f32.eq (f32.load (i32.const {number})) (f32.const 60))
            (then
              (global.set $ticks (i32.add (global.get $ticks) (i32.const 1)))
              (if (i32.eq (global.get $ticks) (i32.const 30))
                (then (f32.store (i32.const {number}) (f32.const 65))))))"""
    make_guest(game, [], flags=[156, 175], sounds=[(0, 0, 0.5, 0, 1, 24000, 0)],
               ui=ui, live_tick=change, declarations=declarations)

    return ui


def check_tree(pen, tmp):
    game = tmp / "interface"
    ui = controls(game)
    # Interleave two levels. A second focused control outside the modal is blocked.
    ui[0][7:9] = [1, 1]
    ui[4], ui[5] = ui[5], ui[4]
    ui[6][1] = 5  # Parent indices are 1-based packet positions.
    (game / "game.json").write_text(json.dumps({"name": "demo", "title": 'A "test"'}))
    head = frame_header()
    head[175] = 1
    body = [v for node in ui for v in node]
    head[159:161] = [len(ui), len(body)]
    audible = head.copy()
    audible[7] = 1
    make_frames(game, head + body, audible + [0, 0, 0.5, 0, 1, 24000, 0] + body)
    dump = tmp / "dump.txt"
    subprocess.run(
        [pen, "run", game, "--headless", "--frames", "4", "--no-settle", "--data", tmp / "tree-data"],
        env=dict(os.environ, PEN_A11Y_DUMP=str(dump)),
        check=True,
        capture_output=True,
    )
    tree = r"""Window "A \"test\""
  Button #1 "Play" toggled=false at=0,0 size=100x40 actions=focus,activate
  Dialog #2 "Confirm" modal at=0,0 size=100x40
    Button #3 "Exit" at=0,0 size=100x40 actions=focus,activate <- focus
    ListBox #4 "Difficulty" at=0,0 size=100x40
      ListBoxOption #5 "Hard" selected=true at=0,0 size=100x40 actions=focus
    Group #6 "Locked" disabled at=0,0 size=100x40
      Button #7 "Unavailable" at=0,0 size=100x40 actions=activate
    Slider #10 "Volume" value="Medium" description="Music" number=50 range=0..100 at=0,0 size=100x40 actions=focus,increment,decrement
"""
    expected = f'frame 0\n{tree}\nframe 1\n{tree}  Status "Captions" value="Chime" live=polite\n\n'
    assert dump.read_text() == expected, dump.read_text()
    print("[PASS] native accessibility tree, modal focus and changed captions")
