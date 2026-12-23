// Format 1 of pen bench. Keep per-run clocks outside packet validation,
// recording and presentation, and compare the best of each metric.
import std;
import version;
import build_label;
import os;
import json;
import json_parse;
import text_util;
import sha256;
import math_ext;
import protocol;

const BENCH_WARMUP: i64 = 120;
const NOISE_MS: f64 = 0.005;
const BENCH_METRICS: i64 = 5;

root struct BenchOptions {
    runs: i64 = 1,
    json_output: bool = false,
    has_threshold: bool = false,
    threshold: f64 = 0.0,
    paths: u8[>..] = [],
    bases: StrSpan[>..] = [],
}

struct BenchMetrics {
    values: f64[BENCH_METRICS] = [0.0; BENCH_METRICS],
    present: bool[BENCH_METRICS] = [false; BENCH_METRICS],
}

fn bench_option(opts: BenchOptions&, name: const u8[:], at: i64) -> i64 {
    if name == "--json" { opts.json_output = true; return 1; }
    if name != "--compare" && name != "--threshold" && name != "--runs" { return 0; }
    var value: u8[>..] = [];
    if at+1 < arg_count() { arg(at+1,value); }
    if value.len == 0 { write_stderr(str("error: missing value for ",name,"\n")); return -1; }
    if name == "--runs" {
        let n,ok = parse_int(value);
        if !ok || n <= 0 { write_stderr("error: --runs takes 1 or more\n"); return -1; }
        opts.runs = n;
    } else if name == "--threshold" {
        let x,ok = parse_flt(value);
        if !ok || !is_finite_f64(x) { write_stderr("error: invalid --threshold\n"); return -1; }
        opts.has_threshold = true;
        opts.threshold = x;
    } else {
        opts.bases.push(StrSpan { start: opts.paths.len, len: value.len });
        opts.paths.append(value);
    }
    return 2;
}

fn bench_metric(i: i64) -> const u8[:] {
    if i == 0 { return "guest_mean_ms"; }
    if i == 1 { return "guest_median_ms"; }
    if i == 2 { return "guest_p95_ms"; }
    if i == 3 { return "load_ms"; }
    return "snapshot_median_ms";
}

fn keep_best(best: BenchMetrics&, i: i64, v: f64) {
    if !best.present[i] || v < best.values[i] { best.values[i] = v; }
    best.present[i] = true;
}

fn bench_samples(best: BenchMetrics&, frames: f64[:], snapshots: f64[:]) {
    sort(frames);
    var sum = 0.0;
    for v in frames { sum += v; }
    keep_best(best,0,sum/(frames.len as f64));
    keep_best(best,1,frames[(frames.len-1)*50/100]);
    keep_best(best,2,frames[(frames.len-1)*95/100]);
    if snapshots.len > 0 {
        sort(snapshots);
        keep_best(best,4,snapshots[(snapshots.len-1)*50/100]);
    }
}

fn bench_read(best: BenchMetrics&, path: const u8[:], first: bool, game: const u8[:], frames: i64) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path,raw) { write_stderr(str("error: reading ",path,"\n")); return false; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,nodes,decoded);
    if !root { write_stderr(str("error: parsing ",path,": ",err,"\n")); return false; }
    let version,vok = json::as_i64(json::member(root,"format"));
    if !vok || version != 1 {
        write_stderr(str("error: ",path," is a bench of format ",version,", and this pen reads format 1\n"));
        return false;
    }
    let other,gok = json::as_string(json::member(root,"game"));
    let count,cok = json::as_i64(json::member(root,"frames"));
    let warm,wok = json::as_i64(json::member(root,"warmup"));
    let runs,rok = json::as_i64(json::member(root,"runs"));
    let _,pok = json::as_string(json::member(root,"pen"));
    let _,tok = json::as_string(json::member(root,"runtime"));
    let label = json::member(root,"build");
    if label {
        match label.val {
            Null => {},
            Str => {},
            _ => { write_stderr(str("error: invalid build in ",path,"\n")); return false; },
        }
    }
    let metrics = json::member(root,"metrics");
    if !metrics || !json_is_obj(metrics) || !gok || !cok || count < 0 ||
       !wok || warm < 0 || !rok || runs < 0 || !pok || !tok {
        write_stderr(str("error: invalid bench in ",path,"\n")); return false;
    }
    if first && other != game {
        write_stderr(str("  warning: it benched another game.wasm (",game," here, ",other," there)\n"));
    }
    if first && (count != frames || warm != BENCH_WARMUP) {
        write_stderr(str("  warning: it ran ",count-warm," frames after ",warm,
                        " warm-up, and this ",frames-BENCH_WARMUP," after ",BENCH_WARMUP,"\n"));
    }
    var item = metrics.first;
    while item {
        let v,ok = json::as_f64(item);
        if !ok || !is_finite_f64(v) {
            write_stderr(str("error: invalid ",item.key," in ",path,"\n")); return false;
        }
        for i in BENCH_METRICS {
            if item.key == bench_metric(i) { keep_best(best,i,v); }
        }
        item .= item.next;
    }
    return true;
}

fn bench_compare(opts: const BenchOptions&, best: const BenchMetrics&, game: const u8[:], frames: i64) -> bool {
    var base = BenchMetrics {};
    write_stderr("compared with ");
    for i in opts.bases.len {
        let b = opts.bases[i];
        if i > 0 { write_stderr(", "); }
        write_stderr(opts.paths[b.start..b.start+b.len]);
    }
    write_stderr(":\n");
    for i in opts.bases.len {
        let b = opts.bases[i];
        if !bench_read(base,opts.paths[b.start..b.start+b.len],i == 0,game,frames) { return false; }
    }
    let thresholds: f64[BENCH_METRICS] = [10.0,10.0,20.0,25.0,20.0];
    var regressions: u8[>..] = [];
    for i in BENCH_METRICS {
        if !base.present[i] || !best.present[i] { continue; }
        let was = base.values[i];
        let now = best.values[i];
        let limit = if opts.has_threshold { opts.threshold } else { thresholds[i] };
        let change = if was > 0.0 { (now/was-1.0)*100.0 } else { 0.0 };
        let regressed = now-was > NOISE_MS && change > limit;
        write_stderr(str("  ",bench_metric(i),"  ",was," -> ",now," ms  ",change,
                         "% (threshold ",limit,"%)",if regressed { "  REGRESSED" } else { "" },"\n"));
        if regressed {
            if regressions.len > 0 { regressions.append(", "); }
            format(regressions,bench_metric(i)," ",change,"% (",was," -> ",now," ms)");
        }
    }
    if regressions.len > 0 {
        write_stderr(str("error: bench regressed beyond its thresholds: ",regressions,"\n"));
        return false;
    }
    return true;
}

fn bench_report(opts: const BenchOptions&, best: const BenchMetrics&, wasm: const u8[:], frames: i64, aot: bool) -> bool {
    var hash = fnv1a_init();
    for byte in wasm { hash = (hash ^ (byte as u64))*0x0100000001b3; }
    var game: u8[>..] = [];
    append_hex_u64(game,hash);
    if opts.json_output {
        let runtime = if aot { "Goose, wtime-aot guest" } else { "Goose Wasm interpreter" };
        var out: u8[>..] = [];
        format(out,"{\n  \"format\": 1,\n  \"pen\": \"",PEN_VERSION,"\",\n  \"build\": ");
        let label = pen_build();
        if label[0] == '1' { json::format_string(out,label[1..]); }
        else { out.append("null"); }
        format(out,",\n  \"runtime\": \"",runtime,
               "\",\n  \"game\": \"",game,"\",\n  \"frames\": ",frames,",\n  \"warmup\": ",BENCH_WARMUP,
               ",\n  \"runs\": ",opts.runs,",\n  \"metrics\": {");
        var first = true;
        for i in BENCH_METRICS {
            if !best.present[i] { continue; }
            if !first { out.push(','); }
            format(out,"\n    \"",bench_metric(i),"\": ",best.values[i]);
            first = false;
        }
        out.append("\n  }\n}\n");
        write_stdout(out);
        flush_stdout();
    } else {
        print("bench frames=",frames," measured=",frames-BENCH_WARMUP," runs=",opts.runs," load_ms=",best.values[3]);
        print("  median=",best.values[1],"ms p95=",best.values[2],"ms mean=",best.values[0],
              "ms snapshot_median=",best.values[4],"ms");
    }
    return opts.bases.len == 0 || bench_compare(opts,best,game,frames);
}
