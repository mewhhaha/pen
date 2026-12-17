"""Verify checkout store builds without invoking real clients."""

import json
import os
import shlex
import subprocess
from pathlib import Path


def check_stores(pen, project):
    target = project / "dist/linux package"
    steam = target.parent / "steam"
    scripts = steam / "app_build_10001.vdf"
    log = project / "store-commands"
    tool = project / "mock client"
    tool.write_text(
        "#!/usr/bin/env python3\nimport json,os,sys\n"
        "with open(os.environ['STORE_LOG'], 'a') as log:\n"
        "    print(json.dumps(sys.argv[1:]), file=log)\n"
        "sys.exit(int(os.environ['STORE_EXIT']))\n"
    )
    tool.chmod(0o755)
    environment = dict(
        os.environ, PEN_STEAMCMD=str(tool), PEN_BUTLER=str(tool), STORE_LOG=str(log), STORE_EXIT="0"
    )
    for key in ("STEAM_BUILD_USER", "BUTLER_API_KEY"):
        environment.pop(key, None)
    manifest = project / "pen.json"
    previous = manifest.read_bytes()
    cfg = json.loads(previous)
    cfg.update(
        steam={"app": 10001, "branch": "beta", "depots": {"windows": 10003, "linux": 10002, "macos": 10004}},
        itch={"target": "test-user/space_game", "channels": {"web": "html5-review"}},
    )
    label = r"""Alice's "release" \ test $(false)"""

    def build(*options, error=None, out=target):
        manifest.write_text(json.dumps(cfg))
        result = subprocess.run(
            [pen, "build", "--no-optimize", "--project", project, "--out", out, *options],
            check=False,
            env=environment,
            timeout=30,
            text=True,
            capture_output=True,
        )
        assert (result.returncode == 0) == (error is None), result
        assert "test-value" not in result.stderr + result.stdout
        if error is not None:
            assert error in result.stderr, result
        return result.stderr

    for args, reason in [
        (["--steam", "--web"], "native"),
        (["--label", "v1"], "--steam"),
        (["--upload"], "--steam"),
        (["--steam", "--upload"], "STEAM_BUILD_USER"),
        (["--itch", "--upload"], "BUTLER_API_KEY"),
    ]:
        build(*args, error=reason)
    for section, key, value in [
        ("steam", "app", 480),
        ("steam", "branch", "Default"),
        ("steam", "depots", {"linux": 0}),
        ("itch", "target", "test-user/foo/bar"),
        ("itch", "channels", {"linux": "a channel"}),
    ]:
        saved = cfg[section][key]
        cfg[section][key] = value
        build("--" + section, error=section if key != "depots" else "depot")
        cfg[section][key] = saved
    assert not target.exists() and not log.exists()
    steam.mkdir(parents=True)
    (steam / "depot_build_10003.vdf").write_text("kept")
    options = ["--steam", "--itch", "--label", label]
    output = build(*options)
    assert not log.exists() and output.count("a dry run") == 2, output
    depot = (steam / "depot_build_10002.vdf").read_text()
    assert f'"ContentRoot" "{target.resolve()}"' in depot and '"Recursive" "1"' in depot
    app = scripts.read_text()
    assert '"SetLive" "beta"' in app and '"Desc" ' + json.dumps(label) in app, app
    assert app.index('"10002"') < app.index('"10003"') and "10004" not in app
    assert (steam / "depot_build_10003.vdf").read_text() == "kept"
    commands = [
        shlex.split(line.split("runs it): ")[1]) for line in output.splitlines() if "runs it): " in line
    ]
    assert commands == [
        [str(tool), "+login", "$STEAM_BUILD_USER", "+run_app_build", str(scripts.resolve()), "+quit"],
        [
            str(tool),
            "push",
            str(target.resolve()),
            "test-user/space_game:linux",
            "--if-changed",
            "--userversion",
            label,
        ],
    ]
    if Path(pen).with_name("browser").joinpath("player.wasm").is_file():
        assert "test-user/space_game:html5-review" in build("--web", "--itch", out=target.parent / "web")
    environment.update(STEAM_BUILD_USER="account", BUTLER_API_KEY="test-value")
    build(*options, "--upload")
    commands[0][2] = "account"
    assert [json.loads(row) for row in log.read_text().splitlines()] == [cmd[1:] for cmd in commands]
    log.unlink()
    environment["STORE_EXIT"] = "7"
    build(*options, "--upload", error="steamcmd failed (7)")
    assert len(log.read_text().splitlines()) == 1
    (target / "data").mkdir()
    build(*options, "--upload", error="player data")
    assert len(log.read_text().splitlines()) == 1
    manifest.write_bytes(previous)
    print("[PASS] store scripts, dry runs, isolated client arguments and failed upload handling")
