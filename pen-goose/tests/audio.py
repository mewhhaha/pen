"""Reference audio from the Rust mixer and actual player device streams."""
import math
import os
from pathlib import Path
import struct
import subprocess
import wave

from services import frame_header
from mesh import make_frames

PLAYER = Path(__file__).resolve().parents[1] / "out/player-bin"


def audio_blocks(game, frames=3, rejected=False, sizes=None):
    # Feed zero live events to the AOT player and inspect the actual device stream.
    cmd = [PLAYER, "--allow-files", str(game), "--", "--window", "--game", game,
           "--data", game / "data", "--size", "8x8", "--frames", str(frames)]
    if sizes is None:
        sizes = [800] * frames
    assert len(sizes) == frames
    replies = b"".join(struct.pack("<HH", 0, n) for n in sizes)
    run = subprocess.run(cmd, input=replies, capture_output=True, timeout=30)
    if rejected:
        assert run.returncode == 1 and b"rejected frame" in run.stderr, run.stderr
        # Dimensions, one poll and shutdown, with no picture or PCM.
        assert run.stdout == struct.pack("<IIII", 8, 8, 1, 0), run.stdout[:16]
        return
    assert run.returncode == 0, run.stderr
    data = run.stdout
    assert data[:8] == struct.pack("<II", 8, 8)
    pos = 8
    for n in sizes:
        assert data[pos:pos+4] == struct.pack("<I", 1)
        pos += 4
        assert data[pos:pos+4] == struct.pack("<HH", 2, n)
        pos += 4 + 8 * 8 * 4
        yield struct.unpack_from(f"<{2*n}f", data, pos)
        pos += n*8
    assert data[pos:] == bytes(4), run.stderr


def frame(buses=(), voices=(), sounds=(), synths=(), listener=(), panners=(), rooms=(), ext=()):
    header = frame_header()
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


def check_pcm_streams(tmp):
    # The long file needs independent resampler windows, with taps that
    # straddle a window boundary. The short copy provides whole-clip PCM.
    game = tmp / "pcm"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["loop.wav"]}')
    period = struct.pack("<400h", *(int(8000*math.sin(2*math.pi*i/400)) for i in range(400)))

    def play(long):
        with wave.open(str(assets / "loop.wav"), "wb") as stream:
            stream.setparams((1, 2, 32000, 0, "NONE", "PCM"))
            stream.writeframes(period*(14 if long else 2)*80)
        voices = [[1, 0, 0, 0.8, -1, 1, 24000, 0, 1, 12.125 if long else 0.125, 0, 0],
                  [2, 0, 0, 0.6, 1, 1.075, 24000, 0, 1, 0.25, 0, 0]]
        packet = frame(voices=voices)
        make_frames(game, packet, packet)
        return [v for chunk in audio_blocks(game, 90) for v in chunk]

    short, long = play(False), play(True)
    assert max(short) > 0.1
    assert max(abs(x-y) for x, y in zip(short, long, strict=True)) < 1e-6
    print("[PASS] independent WAV streams and sinc taps across window boundaries")


def long_opus(raw):
    # Give each chained logical stream its own serial. The checked-in
    # quarter-second tone has separate identification, tags and audio pages.
    tracks = []
    for serial in range(52):
        data = bytearray(raw)
        pos = 0
        while pos < len(data):
            assert data[pos:pos+4] == b"OggS"
            segments = data[pos+26]
            end = pos+27+segments+sum(data[pos+27:pos+27+segments])
            struct.pack_into("<I", data, pos+14, serial)
            struct.pack_into("<I", data, pos+22, 0)
            crc = 0
            for byte in data[pos:end]:
                crc ^= byte << 24
                for _ in range(8):
                    crc = ((crc << 1) & 0xFFFFFFFF) ^ (0x04C11DB7 if crc & 0x80000000 else 0)
            struct.pack_into("<I", data, pos+22, crc)
            pos = end
        tracks.append(data)
    return b"".join(tracks)


def check_opus_streams(tmp):
    # Relay codec messages through the actual device in isolation.
    # Return its interleaved audio for the browser to compare against.
    device_env = dict(os.environ, SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_VIDEODRIVER="dummy")
    game = tmp / "opus"
    assets = game / "assets"
    assets.mkdir(parents=True)
    (assets / "catalog.json").write_text('{"meshes":[],"materials":[],"sounds":["tone.ogg"]}')
    tone = (Path(__file__).resolve().parents[2] / "crates/pen/src/audio/testdata/tone.opus").read_bytes()
    voices = [[1, 0, 0, 0.45, -0.5, 1, 24000, 0, 1, 12.75, 0, 0],
              [2, 0, 0, 0.33, 0.25, 1.125, 24000, 0, 1, 0.234375, 0, 0]]
    packet = frame(voices=voices)
    make_frames(game, packet, packet)

    def transfer(src, dest, n):
        data = src.stdout.read(n)
        assert len(data) == n
        dest.stdin.write(data)
        dest.stdin.flush()
        return data

    def play(ogg):
        (assets / "tone.ogg").write_bytes(ogg)
        cmd = [PLAYER, "--allow-files", str(game), "--", "--window", "--game", game,
               "--data", game / "data", "--size", "8x8", "--frames", "48"]
        pcm = bytearray()
        slots = set()
        with (subprocess.Popen([PLAYER.with_name("pen-window")], env=device_env,
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE) as dev,
              subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as player):
            try:
                transfer(player, dev, 8)
                while True:
                    request = player.stdout.read(4)
                    kind, = struct.unpack("<I", request)
                    if kind == 0:
                        dev.stdin.write(request)
                        dev.stdin.flush()
                        break
                    if kind == 1:
                        player.stdin.write(struct.pack("<HH", 0, 800))
                        player.stdin.flush()
                    elif kind == (2 | (800 << 16)):
                        assert len(player.stdout.read(8*8*4)) == 8*8*4
                        pcm.extend(player.stdout.read(6400))
                    elif kind == 3:
                        dev.stdin.write(request)
                        n, = struct.unpack("<I", transfer(player, dev, 4))
                        transfer(player, dev, n)
                        frames, = struct.unpack("<I", transfer(dev, player, 4))
                        assert frames == (12000 if ogg == tone else 624000)
                        transfer(dev, player, 8 if frames > 576000 else 8*frames)
                    else:
                        assert kind == 7
                        dev.stdin.write(request)
                        _, slot, _, n = struct.unpack("<4I", transfer(player, dev, 16))
                        slots.add(slot)
                        got, = struct.unpack("<I", transfer(dev, player, 4))
                        assert 0 < got == n <= 16384
                        transfer(dev, player, 8*n)
                assert dev.wait(timeout=10) == player.wait(timeout=10) == 0
            finally:
                for proc in (player, dev):
                    if proc.poll() is None:
                        proc.kill()
        assert len(pcm) == 48*6400 and any(pcm)
        assert len(slots) == (0 if ogg == tone else 2)
        return pcm

    pcm = play(tone)
    assert pcm == play(long_opus(tone))
    print("[PASS] streamed Opus with separate cursors, seeking, looping and whole-clip sample equality")
    return game, pcm
