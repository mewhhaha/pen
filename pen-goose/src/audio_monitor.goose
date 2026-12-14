// Monitor only the live output. The guest and movie mix retain their
// original levels, and reading a meter starts the next measurement.
import std;
import math;
import packets;
import audio_dsp;

struct BusMeter {
    peak: f32[2] = [0.0;2],
    squares: f64[2] = [0.0;2],
    samples: i64 = 0,
}

struct AudioMonitor {
    buffer: i64 = 0,
    latency: f32 = -1.0,
    epoch: i64 = 0,
    voices: i64 = 0,
    streams: i64 = 0,
    underruns: i64 = 0,
    used: i64 = 0,
    muted: u32 = 0,
    soloed: u32 = 0,
    meters: BusMeter[MAX_BUSES] = [BusMeter {};MAX_BUSES],
}

fn audible(m: const AudioMonitor&, index: i64) -> bool {
    let bit: u32 = 1 << (index as u32);
    return (m.muted&bit) == 0 && (index == 0 || m.soloed == 0 || (m.soloed&bit) != 0);
}

fn monitor_bus(m: AudioMonitor&, index: i64, mute: bool, on: bool) {
    let bit: u32 = 1 << (index as u32);
    var bits = if mute { m.muted } else { m.soloed };
    if on { bits |= bit; } else { bits &= ~bit; }
    if mute { m.muted = bits; } else { m.soloed = bits; }
}

fn meter_bus(m: BusMeter&, output: const f32[:]) {
    for i in MIX_QUANTUM {
        for ch in 2 {
            let v = output[i*2+ch];
            let magnitude = if v < 0.0 { -v } else { v };
            if magnitude > m.peak[ch] { m.peak[ch] = magnitude; }
            m.squares[ch] += (v as f64)*v;
        }
    }
    m.samples += MIX_QUANTUM;
}

fn audio_answer(m: AudioMonitor&, reply: f32[>..]&) {
    let base = reply.len;
    reply.resize(base+DEVTOOLS_AUDIO_COUNT+MAX_BUSES*DEVTOOLS_BUS_COUNT,0.0);
    // A console may poll more often than the mixer reports. Reset the
    // worker's integration interval only after consuming actual samples.
    if m.meters[0].samples > 0 { m.epoch = (m.epoch+1)%16777216; }
    reply[base+DEVTOOLS_AUDIO_LATENCY] = m.latency;
    reply[base+DEVTOOLS_AUDIO_RATE] = MIX_RATE as f32;
    reply[base+DEVTOOLS_AUDIO_BUFFER] = m.buffer as f32;
    reply[base+DEVTOOLS_AUDIO_VOICES] = m.voices as f32;
    reply[base+DEVTOOLS_AUDIO_STREAMS] = m.streams as f32;
    reply[base+DEVTOOLS_AUDIO_UNDERRUNS] = m.underruns as f32;
    reply[base+DEVTOOLS_AUDIO_BUSES] = MAX_BUSES as f32;
    for &meter,i in m.meters {
        let at = base+DEVTOOLS_AUDIO_COUNT+DEVTOOLS_BUS_COUNT*i;
        reply[at+DEVTOOLS_BUS_PEAK_LEFT] = meter.peak[0];
        reply[at+DEVTOOLS_BUS_PEAK_RIGHT] = meter.peak[1];
        if meter.samples > 0 {
            reply[at+DEVTOOLS_BUS_RMS_LEFT] = sqrt(meter.squares[0]/meter.samples) as! f32;
            reply[at+DEVTOOLS_BUS_RMS_RIGHT] = sqrt(meter.squares[1]/meter.samples) as! f32;
        }
        let bit: u32 = 1 << (i as u32);
        var flags: i64 = if i < m.used { 1 } else { 0 };
        if (m.muted&bit) != 0 { flags |= 2; }
        if (m.soloed&bit) != 0 { flags |= 4; }
        reply[at+DEVTOOLS_BUS_STATE] = flags as f32;
        meter = BusMeter {};
    }
}
