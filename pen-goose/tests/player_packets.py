"""Compare a shipped player's capture with the CLI that built the game."""
from pathlib import Path
import subprocess


CAPTURE = ("--size=160x128", "--script", "down=ArrowRight wait=3 up=ArrowRight wait=1", "--frames=4")


def packet_reference(pen, game, dest):
    subprocess.run([pen, "packets", dest, "--game", game, *CAPTURE], check=True, timeout=30)
    assert len(list((dest / "input").iterdir())) == len(list((dest / "output").iterdir())) == 4
    assert (dest / "native.snapshot").is_file()


def compare_capture(reference, captured):
    def files(root):
        return {p.relative_to(root) for p in Path(root).rglob("*") if p.is_file()}

    expected = files(reference)
    assert expected and files(captured) == expected
    for path in expected:
        assert (reference / path).read_bytes() == (captured / path).read_bytes(), path
