"""Drive the shipping player with a real AT-SPI client on a private session."""

import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from accessibility import controls


def client():
    import gi

    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi, GLib

    spoken = []

    def focus(event):
        if event.detail1 == 1:
            spoken.append(event.source.get_name())

    def wait(description, read):
        deadline = time.monotonic() + 6
        context = GLib.MainContext.default()
        while time.monotonic() < deadline:
            while context.iteration(False):
                pass
            if result := read():
                return result
            time.sleep(0.02)
        raise AssertionError((description, spoken))

    def children(node):
        return [node.get_child_at_index(i) for i in range(node.get_child_count())]

    def find():
        return next((a for a in children(Atspi.get_desktop(0)) if a and a.get_name() == "Controls"), None)

    listener = Atspi.EventListener.new(focus)
    listener.register("object:state-changed:focused")
    command = ["./play", "--headless", "--size", "320x240", "--frames", "300", "--record-input", "actions.rec"]
    with subprocess.Popen(command, env=dict(os.environ, PEN_A11Y_ATSPI="1")) as game:
        app = wait("application", find)
        (window,) = children(app)
        play, dialog, *live = children(window)
        assert [play.get_name(), dialog.get_name()] == ["Play", "Confirm"]
        assert play.get_action_iface() is None
        assert dialog.get_state_set().contains(Atspi.StateType.MODAL)
        exit_button, choices, disabled, slider = children(dialog)
        assert exit_button.get_state_set().contains(Atspi.StateType.FOCUSED)
        assert children(disabled)[0].get_action_iface() is None
        assert choices.get_role() == Atspi.Role.LIST_BOX
        assert children(choices)[0].get_state_set().contains(Atspi.StateType.SELECTED)
        assert live and live[0].get_description() == "Chime"
        assert slider.get_description() == "Music"
        value = slider.get_value_iface()
        assert value.get_current_value() == 50
        assert slider.get_component_iface().grab_focus()
        wait("focus event from guest", lambda: "Volume" in spoken)
        assert slider.get_state_set().contains(Atspi.StateType.FOCUSED)
        assert slider.get_action_iface().do_action(0)
        wait("increment", lambda: value.get_current_value() == 60)
        assert value.set_current_value(72.5)
        wait("set value", lambda: value.get_current_value() == 72.5)
        assert game.wait(timeout=10) == 0
    assert Path("actions.rec").stat().st_size > 0
    print("[PASS] private AT-SPI session, packaged modal, focus events, increment and set value")


def session():
    # A private bus may lack systemd activation. Start its registry explicitly.
    registry = next(
        p
        for folder in ("/usr/libexec", "/usr/lib", "/usr/lib/at-spi2-core")
        if (p := Path(folder) / "at-spi2-registryd").is_file()
    )
    subprocess.run(
        [
            "gdbus",
            "call",
            "--session",
            "--dest",
            "org.a11y.Bus",
            "--object-path",
            "/org/a11y/bus",
            "--method",
            "org.freedesktop.DBus.Properties.Set",
            "org.a11y.Status",
            "IsEnabled",
            "<true>",
        ],
        check=True,
    )
    with subprocess.Popen([registry]) as daemon:
        try:
            client()
        finally:
            daemon.terminate()


def main():
    pen = Path(__file__).resolve().parents[1] / "out" / "pen"
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        base = Path(tmp)
        game = base / "controls"
        controls(game, writable=True)
        (game / "game.json").write_text('{"name":"controls","title":"Controls"}')
        package = base / "package"
        package.mkdir()
        archive = base / "desktop.tar"
        build = [pen, "build", "--desktop", "--no-optimize", "--game", game, "--out", archive]
        if "--aarch64" in sys.argv:
            build.extend(["--target", "aarch64-unknown-linux-gnu"])
        subprocess.run(build, check=True)
        subprocess.run(["tar", "xf", archive, "-C", package], check=True)
        if "--aarch64" in sys.argv:
            from test_aarch64 import emulate

            for name in ("pen", "pen-fs", "pen-access"):
                emulate(package / name)
        env = dict(os.environ, XDG_RUNTIME_DIR=tmp, GSETTINGS_BACKEND="memory", SDL_AUDIODRIVER="dummy")
        for key in (
            "DISPLAY",
            "WAYLAND_DISPLAY",
            "DBUS_SESSION_BUS_ADDRESS",
            "AT_SPI_BUS_ADDRESS",
            "PEN_ACCESS_DIR",
        ):
            env.pop(key, None)
        subprocess.run(
            ["dbus-run-session", "--", sys.executable, Path(__file__).resolve(), "--session"],
            cwd=package,
            env=env,
            check=True,
            timeout=30,
        )


if __name__ == "__main__":
    if sys.argv[1:] == ["--session"]:
        session()
    else:
        main()
