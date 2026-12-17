// The developer CLI and the shipping player share the same run flags.
import std;
import os;
import text_util;
import commands;
import math_ext;

fn parse_size_arg(s: const u8[:]) -> i64, i64, bool {
    var sep: i64 = -1;
    for i in s.len {
        if s[i] == 'x' || s[i] == 'X' { sep = i; break; }
    }
    if sep <= 0 || sep + 1 >= s.len { return 0, 0, false; }
    let w, okw = parse_int(s[0..sep]);
    let h, okh = parse_int(s[sep + 1..s.len]);
    if !okw || !okh || w < 1 || h < 1 || w > 8192 || h > 8192 { return 0, 0, false; }
    return w, h, true;
}

// Number of arguments consumed, zero for an unknown flag, -1 on error.
fn run_option(opts: RunOpts&, cur: const u8[:], i: i64) -> i64 {
    let argc = arg_count();
    var next_arg: u8[>..] = [];
    if cur == "--assets" || cur == "--scene" {
        if i+1 >= argc { write_stderr(str("missing path for ",cur,"\n")); return -1; }
        arg(i+1,next_arg);
        if next_arg.len == 0 { write_stderr(str("empty path for ",cur,"\n")); return -1; }
        if cur == "--assets" { opts.asset_path.clear(); opts.asset_path.append(next_arg); }
        else { opts.scene_file.clear(); opts.scene_file.append(next_arg); }
        return 2;
    }
    if cur == "--history" { opts.history = true; return 1; }
    if cur == "--mute" { opts.mute = true; return 1; }
    if cur == "--audio-buffer" {
        if i+1 >= argc { write_stderr("expected --audio-buffer N\n"); return -1; }
        arg(i+1,next_arg);
        let samples,ok = parse_int(next_arg);
        if !ok || samples < 1 { write_stderr("expected positive --audio-buffer samples\n"); return -1; }
        opts.audio_buffer = samples;
        return 2;
    }
    if cur == "--record" {
        if i+1 >= argc || opts.movie_dir.len > 0 { write_stderr("expected one --record FILE\n"); return -1; }
        if !env("PEN_MOVIE_WORK",opts.movie_dir) || opts.movie_dir.len == 0 {
            write_stderr("recording needs the pen or play launcher and ffmpeg\n"); return -1;
        }
        var audio: u8[>..] = [];
        opts.audio_pipe = env("PEN_AUDIO_PIPE",audio) && audio[..] == "1";
        return 2;
    }
    if cur == "--net" {
        if i+1 >= argc || opts.net_spec.len != 0 { write_stderr("expected --net SPEC\n"); return -1; }
        arg(i+1,opts.net_spec);
        if opts.net_spec.len == 0 { write_stderr("empty netplay argument\n"); return -1; }
        return 2;
    }
    if cur == "--overlay" { opts.overlay = true; return 1; }
    if cur == "--overlay-shot" {
        if i+1 >= argc || opts.overlay_file.len != 0 { write_stderr("expected --overlay-shot FILE\n"); return -1; }
        arg(i+1,opts.overlay_file);
        if opts.overlay_file.len == 0 { return -1; }
        return 2;
    }
    if cur == "--devtools-listen" {
        if i+1 >= argc || opts.listen.len != 0 { write_stderr("expected --devtools-listen ADDRESS\n"); return -1; }
        arg(i+1,opts.listen);
        if opts.listen.len == 0 { write_stderr("empty dev tools address\n"); return -1; }
        if !contains(opts.listen,':') { opts.listen.append(":7812"); }
        return 2;
    }
    if cur == "--broadcast" {
        if i+1 >= argc || opts.broadcast_to.len != 0 { write_stderr("expected --broadcast ADDRESS\n"); return -1; }
        arg(i+1,opts.broadcast_to);
        if opts.broadcast_to.len == 0 { write_stderr("empty broadcast address\n"); return -1; }
        return 2;
    }
    if cur == "--spectate" {
        if i+1 >= argc || opts.spectator.len != 0 { write_stderr("expected --spectate ADDRESS\n"); return -1; }
        arg(i+1,opts.spectator);
        if opts.spectator.len == 0 { write_stderr("empty spectator address\n"); return -1; }
        return 2;
    }
    if cur == "--dev-session" {
        if i+1 >= argc { write_stderr("error: missing development session directory\n"); return -1; }
        arg(i+1,opts.dev_dir);
        return 2;
    }
    if str_eq(cur, "--data") {
        if i + 1 >= argc { write_stderr("error: missing value for --data\n"); return -1; }
        opts.data_dir.clear();
        arg(i + 1, opts.data_dir);
        return 2;
    }
    if cur == "--settle" { opts.settle = true; return 1; }
    if cur == "--no-settle" { opts.no_settle = true; return 1; }
    if str_eq(cur, "--mod") {
        if i + 1 >= argc { write_stderr("error: missing value for --mod\n"); return -1; }
        arg(i + 1, next_arg);
        if next_arg.len == 0 { write_stderr("error: empty --mod path\n"); return -1; }
        opts.mod_paths.append(next_arg);
        opts.mod_paths.push(0);
        return 2;
    }
    if str_eq(cur, "--size") {
        if i + 1 >= argc { write_stderr("error: missing value for --size\n"); return -1; }
        next_arg.clear();
        arg(i + 1, next_arg);
        let w, h, ok = parse_size_arg(next_arg);
        if !ok { write_stderr("error: invalid --size WxH\n"); return -1; }
        opts.width = w;
        opts.height = h;
        opts.size_set = true;
        return 2;
    }
    if cur == "--frame-budget" {
        if i+1 < argc { arg(i+1,next_arg); }
        let ms,ok = parse_flt(next_arg);
        if !ok || !is_finite_f64(ms) || ms > 3.4028234663852886e38 || ms <= 0.0 || (ms as f32) <= 0.0 {
            write_stderr("error: --frame-budget takes a positive number of milliseconds\n"); return -1;
        }
        opts.frame_budget = ms as f32;
        return 2;
    }
    if cur == "--fps" {
        if i+1 >= argc { write_stderr("error: missing --fps value\n"); return -1; }
        arg(i+1,next_arg);
        let fps,ok = parse_flt(next_arg);
        if !ok || !is_finite_f64(fps) || fps <= 0.0 { write_stderr("error: invalid --fps\n"); return -1; }
        opts.fps = fps;
        opts.steady_fps = true;
        return 2;
    }
    if str_eq(cur, "--frames") {
        if i + 1 >= argc { write_stderr("error: missing value for --frames\n"); return -1; }
        next_arg.clear();
        arg(i + 1, next_arg);
        let n, ok = parse_int(next_arg);
        if !ok || n < 0 { write_stderr(str("error: --frames takes a number, not ",next_arg,"\n")); return -1; }
        opts.frames = n;
        return 2;
    }
    if str_eq(cur, "--script") {
        if i + 1 >= argc { write_stderr("error: missing value for --script\n"); return -1; }
        if opts.script_text.len > 0 { opts.script_text.push(' '); }
        arg(i + 1, opts.script_text);
        return 2;
    }
    if str_eq(cur, "--script-file") {
        if i + 1 >= argc { write_stderr("error: missing value for --script-file\n"); return -1; }
        var path: u8[>..] = [];
        arg(i + 1,path);
        if !read_file(path,opts.file_steps) {
            write_stderr(str("error: cannot read script file ",path,"\n")); return -1;
        }
        // A final comment or token cannot absorb the next file.
        opts.file_steps.push('\n');
        return 2;
    }
    if str_eq(cur, "--shots") {
        if i + 1 >= argc { write_stderr("error: missing value for --shots\n"); return -1; }
        opts.shots_dir.clear();
        arg(i + 1, opts.shots_dir);
        return 2;
    }
    if cur == "--shot" || cur == "--screenshot" {
        if i + 1 >= argc { write_stderr(str("error: missing value for ",cur,"\n")); return -1; }
        opts.shot_file.clear();
        arg(i + 1, opts.shot_file);
        return 2;
    }
    if cur == "--trace" {
        if i+1 >= argc { write_stderr("error: missing --trace path\n"); return -1; }
        opts.trace_file.clear();
        arg(i+1,opts.trace_file);
        if opts.trace_file.len == 0 { write_stderr("error: empty --trace path\n"); return -1; }
        return 2;
    }
    if str_eq(cur, "--record-input") {
        if i + 1 >= argc { write_stderr("error: missing value for --record-input\n"); return -1; }
        opts.record_file.clear();
        arg(i + 1, opts.record_file);
        return 2;
    }
    if str_eq(cur, "--replay") {
        if i + 1 >= argc { write_stderr("error: missing value for --replay\n"); return -1; }
        opts.replay_file.clear();
        arg(i + 1, opts.replay_file);
        return 2;
    }
    return 0;
}
