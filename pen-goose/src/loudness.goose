// Measure using the same sample conversion, procedural renderer and
// streamed Opus decoder as playback, before resampling or bus processing.
import std;
import os;
import math;
import binary;
import json;
import json_parse;
import math_ext;
import text_util;
import audio_source;
import resample;
import window_wire;
import ogg;
import recipe;
import level_meter;
import launcher;

fn round_audio(x: f64) -> f64 {
    return if x < 0.0 { -floor(0.5-x) } else { floor(x+0.5) };
}

fn scale_wav(raw: u8[:], gain: f64) -> bool {
    var at: i64 = 12;
    var width: i64 = 0;
    var floating = false;
    var changed = false;
    while at+8 <= raw.len {
        let kind = raw[at..at+4];
        let size = binary::u32le(raw,at+4) as i64;
        at += 8;
        if at+size > raw.len { return false; }
        if kind == "fmt " {
            if size < 16 { return false; }
            var tag = binary::u16le(raw,at);
            if tag == 65534 && size >= 40 { tag = binary::u16le(raw,at+24); }
            floating = tag == 3;
            let bits = binary::u16le(raw,at+14) as i64;
            if (tag != 1 && !floating) || (floating && bits != 32) ||
               bits == 0 || bits > 32 || bits%8 != 0 { return false; }
            width = bits/8;
        }
        if kind == "data" {
            if width == 0 || size%width != 0 { return false; }
            let limit = 1 << (width*8-1);
            for i in size/width {
                let pos = at+i*width;
                var word: u32 = 0;
                if floating {
                    let scaled = ((pcm_value(raw,pos,4,true) as f64)*gain) as! f32;
                    if !is_finite_f32(scaled) { return false; }
                    word = binary::bits_of_f32(scaled);
                } else {
                    // Preserve all 32 source bits even though playback uses f32.
                    var value: i64 = 0;
                    for k in width { value |= (raw[pos+k] as i64) << (k*8); }
                    if width == 1 { value -= 128; }
                    else if value >= limit { value -= 2*limit; }
                    let scaled = clamp_f64(round_audio((value as f64)*gain),-(limit as f64),(limit-1) as f64);
                    word = ((scaled as i64)+(if width == 1 { 128 } else { 0 })) as! u32;
                }
                for k in width { raw[pos+k] = (word >> (8*k)) as! u8; }
            }
            changed = true;
        }
        at += size+size%2;
    }
    return changed;
}

fn scale_recipe(raw: const u8[:], gain: f64, out: u8[>..]&) -> bool {
    var r = json::reader(raw);
    var valid = true;
    json::each_member(r) {
        if it == "peak" {
            let _ = json::peek(r);
            let start = r.pos;
            let peak = json::read_number(r)*gain;
            if peak <= 0.0 || peak > 1.0 || !is_finite_f64(peak) || out.len > 0 { valid = false; }
            else {
                out.append(raw[..start]);
                json::format_number(out,peak);
                out.append(raw[r.pos..]);
            }
        } else { json::skip(r); }
    }
    return json::finish(r) && valid && out.len > 0 && out.len <= 65536;
}

fn save_level(path: const u8[:], raw: u8[:], db: f64) -> bool {
    if starts_with(raw,"OggS") {
        let page = ogg_page(raw,0);
        let at = page.payload+16;
        if page.end < at+3 { return false; }
        let current = binary::u16le(raw,at) as! i16;
        let next = round_audio((current as f64)+256.0*db);
        if next < -32768.0 || next > 32767.0 { return false; }
        ogg_stamp(raw[at..at+2],(next as i64) as! u64);
        ogg_checksum(raw[..page.end]);
    } else {
        let gain = pow_pure(10.0,db/20.0);
        if ends_with(path,".sound") {
            var out: u8[>..] = [];
            return scale_recipe(raw,gain,out) && write_file_atomic(path,out);
        }
        if !starts_with(raw,"RIFF") || !scale_wav(raw,gain) { return false; }
    }
    return write_file_atomic(path,raw);
}

fn measure_clip(path: const u8[:], normalize: bool, target: f64, ceiling: f64,
                device: bool, report: u8[>..]&) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return false; }
    var samples: f32[>..] = [];
    var encoded: u8[>..] = [];
    var clip = SoundClip {};
    var channels: i64 = 1;
    if starts_with(raw,"OggS") {
        if !device { write_stderr("Opus needs the codec built by just pen-goose --audio\n"); return false; }
        let frames,mono = ogg_length(raw);
        if frames <= 0 { return false; }
        channels = if mono { 1 } else { 2 };
        var work: u8[>..] = [];
        work.append(raw);
        clip = opus_clip(false,work,samples,encoded) { bytes, start, dst => false };
        if clip.frames != frames { return false; }
    } else if starts_with(trim(raw),"{") {
        let rate = render_recipe(raw,samples);
        clip = SoundClip { rate: rate, frames: samples.len };
    } else {
        clip = wav(raw,samples,encoded);
        channels = clip.channels;
    }
    if clip.frames <= 0 || clip.rate <= 0 { return false; }

    var m = LevelMeter {};
    meter_init(m,clip.rate,clip.frames);
    if clip.opus >= 0 || clip.sample_width > 0 {
        clip.source_frames = clip.frames;
        var stream = AudioStream { slot: 0 };
        var buf: f32[>..] = [];
        buf.resize(STREAM_WINDOW*2,0.0);
        var src = AudioSource { samples: samples[..], kernels: samples[..0], encoded: encoded[..], windows: buf[..] };
        while stream.end < clip.frames {
            let start = stream.end;
            let ok = fill_window(stream,clip,src,start) { bytes, offset, dst => false };
            if !ok || !meter_samples(m,src.windows[..(stream.end-start)*clip.channels],clip.channels,channels) {
                return false;
            }
        }
        if clip.opus >= 0 { send_word(WINDOW_OPUS_RESET); }
    } else if !meter_samples(m,samples,clip.channels,channels) { return false; }
    let level,peak,audible = meter_result(m,channels);
    var line: u8[>..] = [];
    line.append(path); line.append(": ");
    if audible { format_flt(line,level,1); line.append(" LUFS"); }
    else { line.append("silent"); }
    line.append(", ");
    if m.peak > 0.0 { format_flt(line,peak,1); } else { line.append("-inf"); }
    line.append(" dBTP, ");
    format_flt(line,(clip.frames as f64)/(clip.rate as f64),2);
    line.append(" s");
    if normalize {
        let db = min_f64(target-level,ceiling-peak);
        if !audible { line.append(", left silent"); }
        else if abs_f64(db) < 0.1 {
            line.append(", at "); format_flt(line,target,1); line.append(" LUFS already");
        } else {
            if !save_level(path,raw,db) { return false; }
            line.append(if db > 0.0 { ", +" } else { ", " });
            format_flt(line,db,1); line.append(" dB toward "); format_flt(line,target,1); line.append(" LUFS");
            if target-level > ceiling-peak {
                line.append(", held back by the "); format_flt(line,ceiling,1); line.append(" dBTP ceiling");
            }
        }
    }
    report.append(line); report.push('\n');
    return true;
}

fn loudness_run(device: bool, report: u8[>..]&) -> i64 {
    let argv = args();
    var normalize = false;
    var target = -23.0;
    var peak = -1.0;
    var has_target = false;
    var has_peak = false;
    var targets: u8[>..] = [];
    var files: i64[>..] = [];
    var i: i64 = 2;
    var operands = false;
    while i < argv.len {
        let key = argv[i];
        i += 1;
        if operands || !starts_with(key,"-") { files.push(i-1); continue; }
        if key == "--" { operands = true; continue; }
        if key == "--help" || key == "-h" {
            report.append("pen loudness FILE... [--normalize] [--lufs -23] [--ceiling -1] [--targets FILE]\n");
            return 0;
        }
        if key == "--normalize" { normalize = true; continue; }
        if i >= argv.len { write_stderr(str("missing argument for ",key,"\n")); return 2; }
        let value = argv[i];
        i += 1;
        if key == "--targets" { targets.clear(); targets.append(value); continue; }
        let number,valid = parse_flt(value);
        if !valid || !is_finite_f64(number) { write_stderr(str("invalid ",key," ",value,"\n")); return 2; }
        if key == "--lufs" { target = number; has_target = true; }
        else if key == "--ceiling" { peak = number; has_peak = true; }
        else { write_stderr(str("unknown loudness option ",key,"\n")); return 2; }
    }
    if files.len == 0 { write_stderr("pen loudness needs clips to measure\n"); return 2; }
    var raw: u8[>..] = [];
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    if targets.len > 0 && !read_file(targets,raw) {
        write_stderr(str("cannot read ",targets,"\n")); return 1;
    }
    if targets.len == 0 { raw.append("{}"); }
    let root,err = parse_json(raw,nodes,decoded);
    if !root || !json_is_obj(root) { write_stderr(str("invalid loudness targets ",targets," ",err,"\n")); return 1; }
    let configured,t = json::as_f64(json::member(root,"target"));
    let ceiling,p = json::as_f64(json::member(root,"peak"));
    if t && !has_target { target = configured; }
    if p && !has_peak { peak = ceiling; }
    let names = json::member(root,"sounds");
    if names {
        if !json_is_obj(names) { write_stderr("expected loudness targets by filename\n"); return 1; }
        var item = names.first;
        while item {
            let v,valid = json::as_f64(item);
            if !valid || !is_finite_f64(v) { write_stderr(str("invalid target for ",item.key,"\n")); return 1; }
            item .= item.next;
        }
    }
    for idx in files {
        let path = argv[idx];
        var first: i64 = 0;
        for c,j in path { if c == '/' { first = j+1; } }
        let chosen,found = json::as_f64(json::member(names,path[first..]));
        if !measure_clip(path,normalize,if found { chosen } else { target },peak,device,report) {
            write_stderr(str("cannot measure or normalize ",path,"\n")); return 1;
        }
    }
    return 0;
}

fn loudness_command() -> i64 {
    finish_launch();
    var flag: u8[>..] = [];
    let device = env("PEN_AUDIO_PIPE",flag) && flag[..] == "1";
    var report: u8[>..] = [];
    let status = loudness_run(device,report);
    if device {
        send_word(WINDOW_CLOSE);
        if !read_exact(flag,4) || binary::u32le(flag,0) != 0 { return 1; }
    }
    write_stdout(report);
    return status;
}
