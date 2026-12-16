"""Drive the shipping player with a real AT-SPI client on a private session."""

import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from accessibility import controls


def client(desktop=False):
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
    env = dict(os.environ, PEN_A11Y_ATSPI="1")
    if desktop:
        command.remove("--headless")
        # Match the fixture bounds and keep software drawing cheap in QEMU.
        command[command.index("320x240")] = "100x40"
        command.extend(["--mute", "--fps", "60"])
        env.pop("PEN_A11Y_ATSPI")
        env.update(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software")
    with subprocess.Popen(command, env=env) as game:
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
        if desktop:
            set_accessibility(False)
            wait("desktop disconnected", lambda: find() is None)
            time.sleep(1)  # 30 ticks after increment the guest settles at 65.
            set_accessibility(True)
            app = wait("desktop reconnected", find)
            (window,) = children(app)
            dialog = children(window)[1]
            value = children(dialog)[-1].get_value_iface()
            current = value.get_current_value()
            assert current == 65, current
        assert value.set_current_value(72.5)
        wait("set value", lambda: value.get_current_value() == 72.5)
        assert game.wait(timeout=10) == 0
        wait("client removed", lambda: find() is None)
    listener.deregister("object:state-changed:focused")
    assert Path("actions.rec").stat().st_size > 0
    print("[PASS] private AT-SPI", "automatic desktop" if desktop else "headless", "modal, focus events, increment and set value")


def set_accessibility(enabled):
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
            "<true>" if enabled else "<false>",
        ],
        check=True,
    )


def session():
    # A private bus may lack systemd activation. Start its registry explicitly.
    registry = next(
        p
        for folder in ("/usr/libexec", "/usr/lib", "/usr/lib/at-spi2-core")
        if (p := Path(folder) / "at-spi2-registryd").is_file()
    )
    set_accessibility(True)
    with subprocess.Popen([registry]) as daemon:
        try:
            client()
            client(desktop=True)
        finally:
            daemon.terminate()


def main():
    pen = Path(__file__).resolve().parents[1] / "out" / "pen"
    with tempfile.TemporaryDirectory(dir="/var/tmp") as tmp:
        base = Path(tmp)
        game = base / "controls"
        controls(game, writable=True, settle=True)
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

            for name in ("pen", "pen-access", "pen-window"):
                emulate(package / name)
        # Only the accessibility bus belongs in this private session. SDL
        # can otherwise activate desktop portals and mount a document store
        # inside the test directory, even with its dummy video driver.
        services = base / "services"
        services.mkdir()
        shutil.copyfile("/usr/share/dbus-1/services/org.a11y.Bus.service", services / "org.a11y.Bus.service")
        config = base / "session.conf"
        config.write_text(f"""<busconfig>
          <type>session</type>
          <listen>unix:tmpdir={base}</listen>
          <servicedir>{services}</servicedir>
          <policy context="default">
            <allow send_destination="*"/>
            <allow receive_sender="*"/>
            <allow own="*"/>
          </policy>
        </busconfig>""")
        env = dict(os.environ, XDG_RUNTIME_DIR=tmp, GSETTINGS_BACKEND="memory", SDL_AUDIODRIVER="dummy")
        for key in (
            "DISPLAY",
            "WAYLAND_DISPLAY",
            "DBUS_SESSION_BUS_ADDRESS",
            "AT_SPI_BUS_ADDRESS",
            "PEN_ACCESS_DIR",
            "PEN_A11Y",
        ):
            env.pop(key, None)
        subprocess.run(
            ["dbus-run-session", f"--config-file={config}", "--", sys.executable, Path(__file__).resolve(), "--session"],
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
