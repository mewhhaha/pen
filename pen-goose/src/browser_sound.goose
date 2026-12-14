// An independent instance of the player owns the mixer. The presentation
// loop sends only the copied audio lanes of accepted packets. The device
// clock also wakes the mixer when no new picture is ready.
import std;
import os;
import packets;
import protocol;
import mixer;
import audio_monitor;
import rooms;
import window_wire;

extern fn browser_opus(data: const u8[:], skip: i64, pcm: f32[:]) -> bool = "pen_decode_opus";
extern fn page_publish(packet: const f32[:]) = "pen_audio_publish";
extern fn page_meters(report: f64[:]) = "pen_audio_meters";
extern fn page_latency() -> f32 = "pen_audio_latency";
extern fn page_lead() -> i32 = "pen_audio_lead";
extern fn page_samples(pcm: const u8[:], cushion: i32) = "pen_audio_samples";
extern fn page_wait(ms: i32, packet: f32[:], report: const f64[:]) -> i32 = "pen_audio_wait";

const METER_LANES: i64 = 5+MAX_BUSES*5;
const ROOM_LANES: i64 = 7+5*ACOUSTIC_TAPS;
const CONTROL_LANES: i64 = 5;
const MIX_MESSAGE: i64 = CONTROL_LANES+PACKET_HEADER_FLOATS+MAX_SOUNDS*SOUND_FLOATS+
    MAX_BUSES*BUS_FLOATS+MAX_VOICES*VOICE_FLOATS+LISTENER_FLOATS+MAX_PANNERS*PANNER_FLOATS+
    MAX_REVERB_ZONES*REVERB_ZONE_FLOATS+MAX_SYNTHS*SYNTH_VOICE_FLOATS+4+ROOM_LANES;

fn publish_sound(m: const AudioMonitor&, revision: i64, p: const f32[:], l: const PacketLayout&, out: f32[>..]&) {
    if out.len == 0 && l.sounds_count == 0 && l.voices_count == 0 && p[HDR_SYNTH_COUNT] == 0.0 && m.buffer == 0 { return; }
    out.clear();
    out.push(revision as f32);
    out.push(m.muted as f32);
    out.push(m.soloed as f32);
    out.push(m.epoch as f32);
    out.push(if m.buffer != 0 { 1.0 } else { 0.0 });
    out.append(p[..PACKET_HEADER_FLOATS]);
    out.append(p[l.sounds_start..l.sounds_start+l.sounds_count*SOUND_FLOATS]);
    out.append(p[l.buses_start..l.voices_start+l.voices_count*VOICE_FLOATS]);
    out.append(p[l.listener_start..l.panners_start+(p[HDR_PANNER_COUNT] as i64)*PANNER_FLOATS]);
    out.append(p[l.reverb_start..l.synth_start+(p[HDR_SYNTH_COUNT] as i64)*SYNTH_VOICE_FLOATS]);
    // Keep only the last acoustic extension, including at most 16 taps.
    let room = out.len;
    var at = l.extras_end+2;
    while at+2 <= p.len {
        let n = p[at+1] as i64;
        if p[at] == ACOUSTICS_TAG && n >= 7 {
            let count = min(n,ROOM_LANES);
            out.resize(room,0.0);
            out.push(0.0); out.push(1.0);
            out.push(ACOUSTICS_TAG); out.push(count as f32);
            out.append(p[at+2..at+2+count]);
        }
        at += n+2;
    }
    page_publish(out);
}

// Refresh before the console asks for levels. A read resets the integration
// interval, so a delayed report from the previous interval must be ignored.
fn read_meters(m: AudioMonitor&) {
    var report: f64[METER_LANES] = [0.0;METER_LANES];
    page_meters(report);
    if report[0] == m.epoch as f64 {
        m.voices = report[1] as i64;
        m.streams = report[2] as i64;
        m.underruns = report[3] as i64;
        m.used = report[4] as i64;
        for &meter,i in m.meters {
            let j = 5+i*5;
            meter.samples = report[j] as i64;
            for ch in 2 {
                meter.peak[ch] = report[j+1+ch] as! f32;
                meter.squares[ch] = report[j+3+ch];
            }
        }
    }
}

fn report_sound(m: const AudioMonitor&, report: f64[:]) {
    report[0] = m.epoch as f64;
    report[1] = m.voices as f64;
    report[2] = m.streams as f64;
    report[3] = m.underruns as f64;
    report[4] = m.used as f64;
    for meter,i in m.meters {
        let j = 5+i*5;
        report[j] = meter.samples as f64;
        for ch in 2 {
            report[j+1+ch] = meter.peak[ch] as f64;
            report[j+3+ch] = meter.squares[ch];
        }
    }
}

fn schedule_sound(m: Mixer&, cat: Catalog&, assets: const u8[:], msg: const f32[:]) {
    let revision = msg[0] as i64;
    if cat.revision != revision {
        var err: u8[>..] = [];
        if !read_catalog_file(str(assets,"/catalog.json"),cat,err) { abort(err); }
        cat.revision = revision;
    }
    m.monitor.muted = msg[1] as u32;
    m.monitor.soloed = msg[2] as u32;
    if m.monitor.epoch != msg[3] as i64 {
        m.monitor.epoch = msg[3] as i64;
        for &meter in m.monitor.meters { meter = BusMeter {}; }
    }
    m.monitor.buffer = msg[4] as i64;
    let p = msg[CONTROL_LANES..];
    var l = empty_layout();
    l.sounds_count = p[HDR_SOUND_COUNT] as i64;
    l.buses_count = p[HDR_BUS_COUNT] as i64;
    l.voices_count = p[HDR_VOICE_COUNT] as i64;
    l.sounds_start = PACKET_HEADER_FLOATS;
    l.buses_start = l.sounds_start+l.sounds_count*SOUND_FLOATS;
    l.voices_start = l.buses_start+l.buses_count*BUS_FLOATS;
    l.listener_start = l.voices_start+l.voices_count*VOICE_FLOATS;
    l.panners_start = l.listener_start+(p[HDR_LISTENER_COUNT] as i64)*LISTENER_FLOATS;
    l.reverb_start = l.panners_start+(p[HDR_PANNER_COUNT] as i64)*PANNER_FLOATS;
    l.synth_start = l.reverb_start+(p[HDR_REVERB_ZONE_COUNT] as i64)*REVERB_ZONE_FLOATS;
    l.extras_end = l.synth_start+(p[HDR_SYNTH_COUNT] as i64)*SYNTH_VOICE_FLOATS;
    mix_schedule(m,assets,cat,p,l) { raw,start,dst => browser_opus(raw,start,dst) };
}

fn sound_device() {
    var output: u8[>..] = [];
    arg(2,output);
    let worklet = output[..] == "worklet";
    let assets = if file_exists("dev/build") { "game/src/assets" } else { "game/assets" };
    var m = Mixer { web: true };
    var cat = Catalog { revision: -1 };
    var message: f32[>..] = [];
    message.resize(MIX_MESSAGE,0.0);
    var pcm: u8[>..] = [];
    var report: f64[METER_LANES] = [0.0;METER_LANES];
    var delay: i32 = -1;
    var idle_blocks: i64 = 0;
    loop {
        if m.monitor.buffer > 0 { report_sound(m.monitor,report); }
        let count = page_wait(delay,message,report);
        if count < 0 { return; }
        if count > 0 {
            idle_blocks = 0;
            schedule_sound(m,cat,assets,message[..count as i64]);
        }
        // Refill in a bounded batch after a late wakeup. A fast display
        // can update targets without driving the playhead ahead of audio.
        // After three blocks without a new game packet, give the worker
        // two extra blocks to absorb scheduling and decoder delays. Let
        // it drain on the next input without delaying the first sound.
        let cushion = 3*WINDOW_SAMPLES;
        let goal = if worklet && idle_blocks >= 3 { cushion+2*WINDOW_SAMPLES } else { cushion };
        for _ in 4 {
            let lead = page_lead() as i64;
            if lead > goal { break; }
            if lead < 0 { m.monitor.underruns += 1; }
            mix_samples(m,WINDOW_SAMPLES,pcm) { raw,start,dst => browser_opus(raw,start,dst) };
            page_samples(pcm,cushion as i32);
            idle_blocks = min(3,idle_blocks+1);
        }
        delay = max(1,((page_lead() as i64)-goal)/48) as! i32;
    }
}
