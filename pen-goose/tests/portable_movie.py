"""Decode movies produced by a shipped player using an external FFmpeg."""
import array
import subprocess


def check_movies(play, cwd):
    def decode(name, *args):
        return subprocess.check_output(
            ["ffmpeg", "-v", "error", "-i", cwd / name, *args, "-"], timeout=30
        )

    def verify_voice(name):
        pcm = array.array("f", decode(name, "-map", "0:a:0", "-ac", "2", "-ar", "48000", "-f", "f32le"))
        # Allow a padded AAC packet at either end.
        assert 18000 <= len(pcm) // 2 <= 21300
        assert max(pcm[::2]) > 0.1 and max(map(abs, pcm[1::2])) < 0.001

    def video(name):
        return decode(name, "-map", "0:v:0", "-pix_fmt", "rgba", "-f", "rawvideo")

    output = "movie with spaces/clips/tone.mp4"
    args = ("--game", "../voice", "--headless", "--size", "81x65", "--fps", "29.97", "--data", "video-data")
    play(*args, "--record", output, "--record-input", "video.rec", "--frames", "12")
    assert len(video(output)) == 82 * 66 * 4 * 12
    verify_voice(output)
    old = (cwd / output).read_bytes()
    play(*args, "--record", output, "--frames", "invalid", refuse=b"frames")
    assert (cwd / output).read_bytes() == old
    muted = "muted.webm"
    play(*args, "--record", muted, "--mute", "--replay", "video.rec")
    assert len(video(muted)) == 82 * 66 * 4 * 12
    assert subprocess.run(["ffmpeg", "-v", "quiet", "-i", cwd / muted,
                           "-map", "0:a", "-f", "null", "-"], timeout=15).returncode != 0
    play("--game", "../opus", *args[2:], "--record", "clip.mkv", "--frames", "12")
    verify_voice("clip.mkv")
    assert not list(cwd.rglob(".pen-record-*"))
    print("[PASS] packaged movies with fractional FPS, odd dimensions, PCM, Opus, muted replay and failed replacement")
