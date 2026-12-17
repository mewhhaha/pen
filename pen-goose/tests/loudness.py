"""Black-box checks of integrated loudness, peak detection and in-place gain."""
import json
import math
from pathlib import Path
import struct
import subprocess
import wave


def check_loudness(tmp, pen, reference):
    folder = Path(tmp) / "levels"
    folder.mkdir()

    def run(*args, program=pen, success=True):
        result = subprocess.run([program, "loudness", *args], cwd=folder, capture_output=True, text=True)
        assert (result.returncode == 0) == success, result
        return result.stdout

    def write(name, signal, channels=1, rate=48000, width=2):
        limit = 1 << (8*width-1)
        with wave.open(str(folder / name), "wb") as file:
            file.setparams((channels, width, rate, 0, "NONE", "PCM"))
            file.writeframes(b"".join((round(limit*x)+(128 if width == 1 else 0)).to_bytes(
                width, "little", signed=width != 1)*channels for x in signal))

    def tone(db, frames, rate=48000):
        return [10**(db/20)*math.sin(2000*math.pi*i/rate) for i in range(frames)]

    # Quiet passages fall below the relative gate. A quarter-rate signal
    # shifted by 45 degrees has a true peak 3 dB above its samples.
    write("stereo.wav", tone(-33, 48000), 2)
    write("gated.wav", tone(-30, 24000)+tone(-15, 96000)+tone(-30, 24000), 2)
    write("offset.wav", (0.5*min(i/500, (23999-i)/500, 1)*math.sin(math.pi*i/2+math.pi/4)
                         for i in range(24000)))
    write("silent.wav", [0.0]*800, rate=8000, width=1)
    report = run("stereo.wav", "gated.wav", "offset.wav", "silent.wav")
    assert "stereo.wav: -33.0 LUFS, -33.0 dBTP, 1.00 s" in report, report
    assert -15.9 < float(report.split("gated.wav: ")[1].split()[0]) < -14.9, report
    assert "-6.0 dBTP, 0.50 s" in report and "silent, -inf dBTP" in report, report

    targets = folder / "targets.json"
    targets.write_text(json.dumps({"target": -15, "peak": -2, "sounds": {"stereo.wav": -19}}))
    saved = (folder / "silent.wav").read_bytes()
    report = run("--normalize", "--targets", targets, "--lufs", "0", "stereo.wav", "offset.wav", "silent.wav")
    assert "held back by the -2.0 dBTP ceiling" in report and "left silent" in report, report
    assert (folder / "silent.wav").read_bytes() == saved
    assert "stereo.wav: -19.0 LUFS" in run("stereo.wav")
    assert "-2.0 dBTP" in run("offset.wav")

    # Preserve ancillary chunks and switch files only after successful scaling.
    for width in range(1, 5):
        rate = 96000 if width == 3 else 44100
        name = f"pcm{width}.wav"
        write(name, tone(-17, 2400, rate), rate=rate, width=width)
        raw = bytearray((folder / name).read_bytes())
        raw[36:36] = b"JUNK\x03\0\0\0abc\0"
        struct.pack_into("<I", raw, 4, len(raw)-8)
        (folder / name).write_bytes(raw)
        run(name, "--normalize")
        data = (folder / name).read_bytes()
        assert data[:56] == raw[:56] and data != raw
        if reference:
            (folder / name).write_bytes(raw)
            run(name, "--normalize", program=reference)
            assert (folder / name).read_bytes() == data, name
    bad = folder / "truncated.wav"
    bad.write_bytes(raw[:-6])
    run("--normalize", bad, success=False)
    assert bad.read_bytes() == raw[:-6]

    # Extensible IEEE float PCM, with the subformat past the channel mask.
    floats = folder / "float.wav"
    samples = struct.pack("<4800f", *tone(-23, 4800))
    fmt = struct.pack("<HHIIHHHHII", 65534, 1, 48000, 192000, 4, 32, 22, 32, 4, 3)
    fmt += bytes.fromhex("00001000800000aa00389b71")
    floats.write_bytes(b"RIFF"+struct.pack("<I", 60+len(samples))+b"WAVEfmt "+struct.pack("<I", 40)
                       +fmt+b"data"+struct.pack("<I", len(samples))+samples)
    assert "-26.0 LUFS" in run(floats, "--normalize")
    assert "-23.0 LUFS" in run(floats)

    noise = folder / "noise.sound"
    recipe = dict(pen_sound=1, rate=8000, frames=8000, crossfade=400, seed=81, peak=0.7,
                  nodes=[dict(op="noise"), dict(op="constant", value=0.02),
                         dict(op="lowpass", input=0, coefficient=1)])
    noise.write_text(json.dumps(recipe))
    run(noise, "--normalize")
    assert "-23.0 LUFS" in run(noise)
    assert json.loads(noise.read_text())["nodes"] == recipe["nodes"]
    if Path(pen).with_name("pen-audio").is_file():
        source = Path(__file__).resolve().parents[2] / "crates/pen/src/audio/testdata/tone.opus"
        opus = folder / "tone.ogg"
        opus.write_bytes(source.read_bytes())
        assert "-8.7 LUFS, -5.8 dBTP" in run(opus, "--normalize")
        assert "-23.0 LUFS" in run(opus)
        assert opus.read_bytes()[47:] == source.read_bytes()[47:]
        if reference:
            original = opus.read_bytes()
            opus.write_bytes(source.read_bytes())
            run(opus, "--normalize", program=reference)
            assert original == opus.read_bytes()
    print("[PASS] gated loudness, inter-sample peaks, silence, targets, PCM, recipes and available codecs")
