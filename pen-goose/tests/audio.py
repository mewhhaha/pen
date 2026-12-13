"""Reference audio from the Rust mixer and actual player device streams."""
import math
from pathlib import Path
import struct
import subprocess
import wave

from mesh import make_frames

PLAYER = Path(__file__).resolve().parents[1] / "out/player-bin"


def audio_blocks(game, frames=3, rejected=False):
    # Feed zero live events to the AOT player and inspect the actual device stream.
    cmd = [PLAYER, "--allow-files", str(game), "--", "--window", "--game", game,
           "--data", game / "data", "--size", "8x8", "--frames", str(frames)]
    run = subprocess.run(cmd, input=bytes(4 * frames), capture_output=True, timeout=30)
    assert run.returncode == 0, run.stderr
    data = run.stdout
    assert data[:8] == struct.pack("<II", 8, 8)
    pos = 8
    for _ in range(frames):
        assert data[pos:pos+4] == struct.pack("<I", 1)
        pos += 4
        if rejected:
            continue
        assert data[pos:pos+4] == struct.pack("<I", 2)
        pos += 4 + 8 * 8 * 4
        yield struct.unpack_from("<1600f", data, pos)
        pos += 6400
    assert data[pos:] == bytes(4), run.stderr


def frame(buses=(), voices=(), sounds=(), synths=(), listener=(), panners=(), rooms=(), ext=()):
    header = [4670534, 1] + [0] * 264
    header[7] = len(sounds)
    header[163:165] = [len(buses), len(voices)]
    header[172:174] = [len(listener), len(panners)]
    header[250:252] = [len(rooms), len(synths)]
    groups = (sounds, buses, voices, listener, panners, rooms, synths)
    return [*header, *(v for group in groups for item in group for v in item), *ext]


def tone(mode, bus=0, voice=19, hz=440, attack=0.005):
    return [voice, mode, bus, hz, 0.36, -0.3, 18, attack, 0.017, 0.61, 0.03, 5500, 1.1, 0.025, 1.15, 0]


def bus_frames():
    buses = [[1, 24000, 0, 0, 1, 0, 0, 0, 0, 0],
             [0.85, 18000, 0, 0.2, 3, 2, 0.63, 2, -3, 1],
             [0.35, 17000, 0, 0.13, 3, 0, 0, 4, 0.5, -2]]
    return (frame(buses, synths=[tone(2, 1), tone(4, 2, voice=20)]),
            frame(buses), frame(buses, synths=[tone(2, 1, hz=664, attack=0)]))


def check_audio_reference(tmp):
    # Rust pen at a4c2cb5, audio::mix_into then Mixer::new(48000.0)
    # rendering 800 stereo frames per packet, clamped as in the device.
    # Sample both channels across quantum boundaries and check the full RMS.
    game = tmp / "reference"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["wave.wav","impulse.wav"]}')
    with wave.open(str(assets / "wave.wav"), "wb") as stream:
        stream.setparams((2, 2, 32000, 0, "NONE", "PCM"))
        stream.writeframes(b"".join(struct.pack("<hh", int(math.sin(i*0.17)*22000),
                                                int(math.cos(i*0.21)*13000)) for i in range(1200)))
    with wave.open(str(assets / "impulse.wav"), "wb") as stream:
        stream.setparams((1, 2, 48000, 0, "NONE", "PCM"))
        stream.writeframes(struct.pack("<h", 16000) + bytes(3600))

    def verify(name, frames, expected, *packets):
        make_frames(game, *packets)
        raw = [v for chunk in audio_blocks(game, frames) for v in chunk]
        samples = [raw[i] for i in (402, 1901, 4032, 4467, -627, -151)]
        samples.append(math.sqrt(math.fsum(x*x for x in raw)/len(raw)))
        for got, want in zip(samples, expected, strict=True):
            assert abs(got-want) <= 0.000002, (name, got, want)

    for mode, reference in enumerate([
        [-0.20924532, -0.12106057, -0.15984018, -0.10154267, 0.00005294, 0.11047848, 0.11367602],
        [0.18113978, 0.07156799, 0.06064939, 0.03945079, 0.04246928, -0.06790820, 0.09247256],
        [-0.25834700, -0.12418517, -0.18636239, -0.11421528, -0.04244061, 0.11485852, 0.16032873],
        [-0.10392961, -0.01895515, 0.06588513, 0.03582710, -0.11303225, -0.02084856, 0.09274087],
        [0.06575357, -0.08312800, 0.04595651, -0.08610623, -0.01619141, -0.02614750, 0.05707314],
        [-0.00643700, 0.04027503, -0.09446876, -0.01733112, -0.00916581, -0.01507232, 0.05562512],
    ]):
        packet = frame(synths=[tone(mode)])
        verify(f"synth {mode}", 12, reference, packet, packet)
    verify("buses", 8, [-0.24010432, -0.11015181, 0.19461662, 0.11551101, 0.06781510, -0.08728942, 0.12153750],
           *bus_frames())
    verify("tail", 13, [0, -0.00611912, 0.00526875, 0.00687113, 0.00054960, 0.00268125, 0.00466981],
           frame(sounds=[[1, 0, 1, 0, 1, 24000, 1]]), frame())
    voice = [6, 0, 0, 0.73, 0, 1.08, 16000, 0.31, 1, 0.005, 0.006, 0.02]
    taps = [0.51, 0.25, 0.012, 1.36, 1.42, 0.22, 2,
            0.015, -0.7, 0.45, 0.5, 0.8, 0.025, 0.5, 0.6, 0.7, 0.25]
    traced = frame(voices=[voice], ext=[5260632, 1, 65004, len(taps), *taps])
    verify("reflections", 16, [0.34077886, 0.09071938, 0.37056929, 0.30276290, 0.35797316, 0.03520359, 0.35539565],
           traced, traced)

    def spatial(x, once):
        ear = [1, 3, 2, 0, 0, -1, 0, 1, 0, 0, 0, -4]
        zones = [[1, 1, 3, 1, 2, 2, 2, 2, 0.61, 0.45, 1.25, 0.25],
                 [2, 7, 3, 1, 2, 2, 2, 1, 1.25, 0.35, 0.77, 0.32]]
        placement = [0 if once else 6, 0, x, 3, -1, 0, 0, 1, 1, 1, 9, 0.75, 20, 110, 0.48,
                     1, -15, 2, 0, 1, 0.42, 0]
        source = dict(sounds=[voice[1:8]]) if once else dict(voices=[voice])
        return frame(listener=[ear], rooms=zones, panners=[placement], **source)

    verify("voice", 6, [0.00499315, 0.06032952, 0.06683367, -0.02770554, -0.01450050, -0.03660581, 0.05700653],
           *(spatial(x, False) for x in (3, 4, 0)))
    verify("oneshot", 6, [-0.05860469, -0.01151970, -0.08459552, -0.06665257, 0.00722893, 0.00191662, 0.07626288],
           *(spatial(x, True) for x in (3, 4, 0)))
    print("[PASS] Rust audio references for six synths, buses, spatial voices and room responses")
