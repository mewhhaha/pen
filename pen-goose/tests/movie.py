"""Inspect the actual frames, track timing and unencoded stereo from the launchers."""

import json
import os
import struct
import subprocess
from pathlib import Path

from audio import frame, tone
from mesh import make_frames


def metadata(path):
    data = subprocess.check_output(
        ["ffprobe", "-v", "error", "-count_frames", "-show_streams", "-of", "json", path]
    )
    return {s["codec_type"]: s for s in json.loads(data)["streams"]}


def check_movies(pen, tmp, gpu=False):
    game = tmp / "movie"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (game / "game.json").write_text('{"name":"movie","title":"Movie"}')
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":[]}')
    first = frame(synths=[tone(0)])
    second = frame(synths=[tone(0, hz=660)])
    first[52], second[53] = 1, 1
    make_frames(game, first, second, save_clock=True)
    cmd = [pen, "run", "--game", game, "--size", "81x65"]
    if gpu:
        cmd.append("--gpu")
    steps = "wait=3 pause step=2 wait=3 resume wait=4"
    out = tmp / "with space" / "sound.mp4"
    pcm = tmp / "audio.pcm"
    rec = tmp / "inputs.penrec"
    env = dict(os.environ, PEN_RECORD_PCM=str(pcm))
    subprocess.run(
        [*cmd, "--script", steps, "--fps", "29.97", "--record-input", rec, "--record", out],
        env=env,
        check=True,
        timeout=30,
    )
    tracks = metadata(out)
    v = tracks["video"]
    assert v["codec_name"] == "h264" and tracks["audio"]["codec_name"] == "aac"
    assert (v["width"], v["height"], int(v["nb_read_frames"])) == (82, 66, 10), v
    raw = pcm.read_bytes()
    assert len(raw) == round(10 * 48000 / 29.97) * 8
    assert max(x for (x,) in struct.iter_unpack("<f", raw)) > 0.1
    pixels = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", out, "-pix_fmt", "rgb24", "-f", "rawvideo", "-"]
    )
    stride = 82 * 66 * 3
    assert pixels[0] > 230 and pixels[1] < 10
    assert all(pixels[i * stride + 1] > 230 for i in range(1, 10))
    muted = tmp / "silent.webm"
    subprocess.run([*cmd, "--mute", "--record", muted, "--replay", rec], check=True, timeout=30)
    tracks = metadata(muted)
    assert set(tracks) == {"video"} and tracks["video"]["codec_name"] == "vp9"
    assert int(tracks["video"]["nb_read_frames"]) == 10

    # A failed run keeps the existing output and closes the encoder pipe.
    before = out.read_bytes()
    failure = subprocess.run(
        [pen, "run", "--game", tmp / "missing", "--record", out], check=False, timeout=15, capture_output=True
    )
    assert failure.returncode and out.read_bytes() == before

    # Ogg requests use the same decoder as desktop playback, interleaved
    # with readbacks when the WebGPU device shares the player's stream.
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["tone.ogg"]}')
    src = Path(__file__).resolve().parents[2] / "crates/pen/src/audio/testdata/tone.opus"
    (assets / "tone.ogg").write_bytes(src.read_bytes())
    sound = frame(sounds=[[0, 0, 1, 0, 1, 24000, 0]])
    make_frames(game, sound, frame())
    video = tmp / "clip.mkv"
    subprocess.run([*cmd, "--record", video, "--frames", "5"], env=env, check=True, timeout=30)
    assert int(metadata(video)["video"]["nb_read_frames"]) == 5
    assert len(pcm.read_bytes()) == 4000 * 8
    assert max(x for (x,) in struct.iter_unpack("<f", pcm.read_bytes())) > 0.01
    print("[PASS] fractional FPS, pauses, replay, mute, odd viewport, Opus and failed recording")
