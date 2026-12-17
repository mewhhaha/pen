"""Observe a guest-defined extension without changing the simulation."""

import json
import subprocess
from pathlib import Path

from mesh import scene_packet
from remote_tools import paused_game
from services import frame_header, packet

HAULER = {"kind": "Hauler", "words": [7, 4294967295, 2, 0]}
TAG = 42


def observed(game, malformed=False):
    (game / "assets").mkdir(parents=True)
    (game / "assets/catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    frame = scene_packet(lambda *_: frame_header(), 1)
    for i in [20, 25, 30, 35, 46, 51, 67, 69, 198, 200, *range(205, 211)]:
        frame[i] = 1
    frame[36] = frame[41] = 0.25
    fields = [
        {"id": 31, "label": "capacity", "type_name": "F32", "kind": "float"},
        {"id": 17, "label": "destination", "type_name": "U32", "kind": "unsigned"},
    ]
    variant = {"tag": 0, "label": "Hauling", "fields": fields}
    schema = {
        "id": "hauler-fixture-v1",
        "types": [{"id": 1, "label": "Hauler", "descriptor": {"version": 1, "variants": [variant]}}],
    }

    def render(tick):
        state = {
            "id": HAULER,
            "type_id": 1,
            "tag": 0,
            "fields": [
                {"id": 31, "value": {"kind": "float", "value": 2.5}},
                {"id": 17, "value": {"kind": "unsigned", "value": 4294967295 if tick == 2 else 0}},
            ],
        }
        decisions = [
            {
                "tick": str(tick),
                "object": HAULER,
                "system": "routing",
                "source": {"file": "src/żuraw.sq", "start": 17, "end": 4294967295},
                "reason": "destination selected" if tick == 2 else "destination full",
            }
        ]
        obs = {
            "version": 1,
            "tick": str(tick),
            "schema": schema,
            "objects": [state],
            "decisions": decisions,
            "omitted_objects": 0,
            "omitted_decisions": 0,
        }
        if malformed:
            state["fields"][1]["id"] = 31
        raw = json.dumps(obs, ensure_ascii=False, separators=(",", ":")).encode()
        return packet([2, *frame, 5260632, 1, TAG, len(raw), *raw])

    wat = f"""(module
      (import "pen:guest/1" "exchange" (func $exchange (param i32) (result i32)))
      (memory (export "memory") 2)
      (func (export "pen:allocate") (param i32) (result i32) i32.const 32768)
      (data (i32.const 4) "{packet([4670544, 2, 1, 0])}")
      (data (i32.const 32) "{packet([1])}")
      (data (i32.const 64) "{packet([3, 0])}")
      (data (i32.const 96) "{packet([4])}")
      (data (i32.const 512) "{render(1)}")
      (data (i32.const 8192) "{render(2)}")
      (func (export "pen:main")
        (local $reply i32) (local $op f32) (local $request i32)
        (local.set $reply (i32.const 4))
        (loop $next
          (local.set $request (call $exchange (local.get $reply)))
          (local.set $op (f32.load offset=8 (local.get $request)))
          (if (f32.eq (local.get $op) (f32.const 0)) (then return))
          (local.set $reply (i32.const 32))
          (if (f32.eq (local.get $op) (f32.const 2)) (then
            (i32.store (i32.const 72) (i32.xor (i32.load (i32.const 72)) (i32.const 1065353216)))
            (local.set $reply (select (i32.const 512) (i32.const 8192) (i32.load (i32.const 72))))))
          (if (f32.eq (local.get $op) (f32.const 3)) (then (local.set $reply (i32.const 64))))
          (if (f32.eq (local.get $op) (f32.const 4)) (then
            (f32.store (i32.const 72) (f32.load offset=12 (local.get $request)))
            (local.set $reply (i32.const 96))))
          br $next)))"""
    subprocess.run(["wat2wasm", "-", "-o", game / "game.wasm"], input=wat, text=True, check=True)


def ask(query, op, reason="", **params):
    result = query(
        "semantic", "--text", json.dumps(dict(op=op, **params), separators=(",", ":")), fail=bool(reason)
    )
    if reason:
        why = json.loads(result.split(": ", 1)[1])
        assert why["reason"] == reason, why
        return why
    if op == "seek":
        assert result == "ok 0"
        return None
    assert result.startswith("ok 0: "), result
    response = json.loads("".join(chr(int(c)) for c in result[6:].split()))
    assert response["status"] == "ok"
    return response


def check_semantic(pen, scratch):
    game = Path(scratch) / "semantic"
    observed(game)
    for mode in ([], ["--aot"]) if Path(pen).resolve().with_name("pen-guest").is_file() else ([],):
        with paused_game(pen, game, *mode) as query:
            ask(query, "objects", "capture_disabled", position="1")
            ask(query, "status", "invalid_semantic_request", extra=True)
            ask(query, "capture", "invalid_extension_tag", tag=0)
            assert query("seek", 0) == "ok 0"
            assert ask(query, "capture", tag=TAG)["invalidated"] == "capture_started"
            ask(query, "objects", "invalid_position", position="01")
            ask(query, "objects", "not_retained", position="18446744073709551615")
            ask(query, "objects", "invalid_position", position="18446744073709551616")
            assert query("step") == "ok 0"
            assert query("step") == "ok 0"
            assert ask(query, "status")["latest"] == "2"
            rule = {"object": HAULER, "field": 17}
            ask(
                query,
                "watch",
                "invalid_watch",
                watch={"object": HAULER, "equals": {"kind": "boolean", "value": True}},
            )
            assert ask(query, "watch", watch=rule)["watch"] == dict(rule, equals=None)
            assert query("step", 10) == "ok 0"
            status = ask(query, "status")
            assert status["paused_at"] == status["latest"] == "3" and status["watch"] is None, status
            assert status["retained"] == 3 and 0 < status["retained_bytes"] <= status["max_bytes"]
            assert dict(line.split() for line in query().splitlines())["paused"] == "1"
            schema = ask(query, "schema", position="3")
            assert schema["rows"][0]["field"] is None
            assert [r["field"]["id"] for r in schema["rows"][1:]] == [17, 31]
            objs = ask(query, "objects", position="3")
            assert objs["rows"] == [{"id": HAULER, "type": 1, "tag": 0}]
            assert objs["tick"] == "2" and not objs["restored"]
            values = ask(query, "values", position="3", object=HAULER, first=1)
            assert values["variant"] == "Hauling" and values["total"] == 2
            assert values["rows"][0]["value"] == {"kind": "float", "value": 2.5}
            diff = ask(query, "diff", before="2", after="3")
            assert diff["total"] == 1 and diff["rows"][0]["label"] == "destination"
            assert diff["rows"][0]["after"] == {"kind": "unsigned", "value": 4294967295}
            rows = ask(query, "decisions", object=HAULER, **{"from": "2", "through": "3"})["rows"]
            assert [r["decision"]["reason"] for r in rows] == ["destination full", "destination selected"]
            assert rows[0]["decision"]["source"]["file"] == "src/żuraw.sq"
            ask(query, "watch", watch=rule)
            ask(query, "seek", position="2")
            status = ask(query, "status")
            assert status["watch"] and status["paused_at"] is None and status["latest"] == "3"
            assert ask(query, "unwatch")["watch"] is None
            assert ask(query, "capture", tag=TAG + 1)["retained"] == 0
            assert query("step") == "ok 0"
            ask(query, "schema", "instrumentation_disabled", position="3")
            assert ask(query, "capture")["tag"] is None
        print("[PASS] observed schema, values, field diff, decisions, watches and seek", *mode)
    bad = Path(scratch) / "bad-extension"
    observed(bad, malformed=True)
    with paused_game(pen, bad) as query:
        ask(query, "capture", tag=TAG)
        assert query("step") == "ok 0"
        pos = ask(query, "status")["latest"]
        ask(query, "objects", "invalid_observation", position=pos)
        assert query("step") == "ok 0"
        assert int(ask(query, "status")["latest"]) == int(pos) + 1
    print("[PASS] duplicate observed field rejected independently of frame acceptance")
