// Named visual scenarios use the same fixed-step game loop, script parser
// and screenshot path as run. Only files produced in this invocation count.
import std;
import wasm_dec;
import asset_data;
import gpu;
import gpu_scene;
import os;
import json;
import json_parse;
import math_ext;
import text_util;
import protocol;
import assets;
import commands;
import desktop;
import staging;
import globs;
import png;
import picture;
import review;
import http;

root struct VisualOptions {
    golden: u8[>..] = [],
    output: u8[>..] = [],
    scratch: u8[>..] = [],
    only: StrSpan[>..] = [],
    terms: u8[>..] = [],
    review: bool = false,
    last: bool = false,
    port: u32 = FREE_PORT,
    software: bool = false,
    gpu: bool = false,
    update: bool = false,
    width: i64 = 960,
    height: i64 = 640,
    fps: f64 = 60.0,
    threshold: f64 = 0.01,
    results: u8[>..] = [],
    passed: i64 = 0,
    failed: i64 = 0,
    updated: i64 = 0,
}

fn visual_option(s: VisualOptions&, key: const u8[:], i: i64) -> i64 {
    if key == "--last" { s.last = true; return 1; }
    if key == "--review" { s.review = true; return 1; }
    if key == "--port" {
        let port,ok = local_port(i+1);
        if !ok { write_stderr("expected a port within 0..65535\n"); return -1; }
        s.port = port;
        return 2;
    }
    if key == "--software" { s.software = true; return 1; }
    if key != "--golden" && key != "--only" { return 0; }
    if i+1 >= arg_count() { write_stderr(str("missing argument to ",key,"\n")); return -1; }
    if key == "--golden" {
        s.golden.clear();
        arg(i+1,s.golden);
    } else {
        let start = s.terms.len;
        arg(i+1,s.terms);
        s.only.push(StrSpan {start,s.terms.len-start});
    }
    return 2;
}

fn visual_error(message: const u8[:]) -> bool {
    write_stderr(str("visual tests: ",message,"\n"));
    return false;
}

fn visual_number(node: json::Node?, fallback: f64) -> f64 {
    if !node { return fallback; }
    let v,ok = json::as_f64(node);
    if !ok || !is_finite_f64(v) { return -1.0; }
    return v;
}

fn visual_settings(s: VisualOptions&, root: json::Node&) -> bool {
    let size = json::member(root,"size");
    if size {
        let first = size.first;
        if !json_is_arr(size) || !first {
            return visual_error("size must contain the width and height");
        }
        let second = first.next;
        if !second || second.next { return visual_error("size must contain the width and height"); }
        let w,wok = json::as_i64(first);
        let h,hok = json::as_i64(second);
        if !wok || !hok || w < 1 || h < 1 || w > 8192 || h > 8192 {
            return visual_error("width and height must be in 1..8192");
        }
        s.width = w;
        s.height = h;
    }
    s.fps = visual_number(json::member(root,"fps"),60.0);
    if s.fps <= 0.0 { return visual_error("visual fps must be finite and positive"); }
    let limit = visual_number(json::member(root,"threshold"),0.01);
    let soft = json::member(root,"software_threshold");
    var other = limit;
    if soft {
        match soft.val {
            Null => {},
            _ => { other = visual_number(soft,limit); },
        }
    }
    if limit < 0.0 || limit > 1.0 || other < 0.0 || other > 1.0 {
        return visual_error("visual thresholds must be within 0..1");
    }
    s.threshold = if s.software { other } else { limit };
    format(s.results,"{\"threshold\":",limit,",\"shots\":[");
    return true;
}

fn visual_selected(s: const VisualOptions&, name: const u8[:]) -> bool {
    if s.only.len == 0 { return true; }
    for term in s.only {
        if find(name,s.terms[term.start..term.start+term.len]) >= 0 { return true; }
    }
    return false;
}

fn visual_script(script: json::Node?, out: u8[>..]&) -> bool {
    if !script { return visual_error("missing scenario script"); }
    if json_is_arr(script) {
        var line = script.first;
        while line {
            let text,ok = json::as_string(line);
            if !ok { return visual_error("expected a list of strings in script"); }
            out.append(text);
            out.push('\n');
            line .= line.next;
        }
    } else {
        let text,ok = json::as_string(script);
        if !ok { return visual_error("expected a script string or list"); }
        out.append(text);
    }
    return true;
}

fn record_review(s: VisualOptions&, name: const u8[:], about: const u8[:], file: const u8[:],
                 status: const u8[:], summary: const u8[:]) -> bool {
    if s.results[s.results.len-1] != '[' { s.results.push(','); }
    s.results.append("{\"scenario\":");
    json::format_string(s.results,name);
    s.results.append(",\"about\":");
    json::format_string(s.results,about);
    s.results.append(",\"file\":");
    json::format_string(s.results,file);
    s.results.append(",\"status\":");
    json::format_string(s.results,status);
    s.results.append(",\"summary\":");
    json::format_string(s.results,summary);
    s.results.push('}');
    if status == "Passed" { s.passed += 1; }
    else if status == "Updated" { s.updated += 1; }
    else { s.failed += 1; }
    write_stderr(str("  ",name,"/",file,": ",status,", ",summary,"\n"));
    return true;
}

// The scratch directory is always new. Copy only this run's PNGs to the
// output, clearing obsolete previews of each shot without deleting user files.
fn review_picture(s: VisualOptions&, name: const u8[:], about: const u8[:], file: const u8[:],
                  source: const u8[:]) -> bool {
    let output = str(s.output,"/",name,"/",file);
    let stem = output[..output.len-4];
    let expected = str(s.golden,"/",name,"/",file);
    let before = str(stem,".golden.png");
    let diff = str(stem,".diff.png");
    var actual: u8[>..] = [];
    if !read_file(source,actual) || !write_file_atomic(output,actual) { return visual_error(str("cannot write ",output)); }
    if file_exists(diff) && !delete_file(diff) { return visual_error(str("cannot remove ",diff)); }
    if s.update {
        if !ensure_directory(path_dir(expected)) || !write_file_atomic(expected,actual) ||
           !write_file_atomic(before,actual) { return visual_error(str("cannot update ",expected)); }
        return record_review(s,name,about,file,"Updated","written as the golden image");
    }
    if !file_exists(expected) {
        if file_exists(before) && !delete_file(before) { return visual_error(str("cannot remove ",before)); }
        return record_review(s,name,about,file,"Missing",str(expected," does not exist"));
    }
    var golden: u8[>..] = [];
    if !read_file(expected,golden) || !write_file_atomic(before,golden) { return visual_error(str("cannot copy ",expected)); }
    var a: u8[>..] = [];
    var b: u8[>..] = [];
    let w,h,ok = png_decode_rgba(actual,a);
    let gw,gh,gok = png_decode_rgba(golden,b);
    if !ok || !gok { return visual_error(str("cannot decode ",name,"/",file)); }
    if gw != w || gh != h {
        return record_review(s,name,about,file,"Resized",str("(",w,", ",h,") but the golden image is (",gw,", ",gh,")"));
    }
    let d,valid = compare_rgba(w,h,a,b,diff);
    if !valid { return false; }
    var summary: u8[>..] = [];
    summary.append("RMSE ");
    format_flt(summary,d.rmse*100.0,4);
    summary.append("%, largest ");
    format_flt(summary,d.largest*100.0,1);
    summary.append("%, ");
    format_flt(summary,d.changed*100.0,3);
    summary.append("% of pixels visibly changed");
    return record_review(s,name,about,file,if d.rmse > s.threshold { "Failed" } else { "Passed" },summary);
}

fn visual_case(s: VisualOptions&, view: Presentation&, base: const RunOpts&, name: const u8[:], entry: json::Node&) -> bool {
    let details = json::member(entry,"about");
    let about,ok = json::as_string(details);
    if details && !ok { return visual_error("about must be a string"); }
    write_stderr(str("\n== ",name,": ",about,"\n"));
    var opts = RunOpts { checkout: base.checkout, aot: base.aot, width: s.width, height: s.height,
                         fps: s.fps, visual: true, gpu: s.gpu };
    opts.game_dir.append(base.game_dir);
    opts.asset_path.append(base.asset_path);
    opts.scene_file.append(base.scene_file);
    opts.mod_paths.append(base.mod_paths);
    format(opts.data_dir,s.scratch,"/",name,"/data");
    format(opts.shots_dir,s.scratch,"/",name,"/shots");
    if !visual_script(json::member(entry,"script"),opts.script_text) || !prepare_script(opts) { return false; }
    if !ensure_directory(opts.data_dir) || !make_dir(opts.shots_dir) {
        return visual_error("cannot set up isolated scenario");
    }
    if present_game(opts,view) != 0 { return false; }
    var files = PathSet {};
    var entries: u8[>..] = [];
    if !list_dir(opts.shots_dir,entries) { return visual_error("cannot list shots"); }
    for file in split(entries,'\n') { if visual_file(file) { add_path(files,file); } }
    sort_paths(files);
    if files.names.len == 0 {
        s.failed += 1;
        write_stderr(str(name,": took no shots (add shot=NAME steps)\n"));
        return true;
    }
    if !ensure_directory(str(s.output,"/",name)) { return visual_error("cannot create scenario output"); }
    for _,i in files.names {
        let file = file_key(files,i);
        if !review_picture(s,name,about,file,str(opts.shots_dir,"/",file)) { return false; }
    }
    return true;
}

fn run_visual_suite(s: VisualOptions&, opts: const RunOpts&, path: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return visual_error(str("cannot read ",path)); }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if !root || !json_is_obj(root) { return visual_error(str("invalid scenario file ",path," ",err)); }
    if !visual_settings(s,root) { return false; }
    let scenarios = json::member(root,"scenarios");
    if !scenarios || !json_is_obj(scenarios) || !scenarios.first {
        return visual_error("visual scenarios must not be empty");
    }
    var names = PathSet {};
    var item = scenarios.first;
    while item {
        if !visual_component(item.key) || !json_is_obj(item) { return visual_error("invalid scenario name or object"); }
        if visual_selected(s,item.key) { add_path(names,item.key); }
        item .= item.next;
    }
    if names.names.len == 0 { return visual_error("no visual scenario matches --only"); }
    // As in the native reference, all cases draw the same checkout at
    // the same size. Share the module, catalog and renderer.
    // Each case creates a new VM, services, input and save directory.
    var module = WasmModule {};
    var source = GameSource {};
    var catalog = Catalog {};
    var frame = GpuFrame {};
    var scene = GpuScene {};
    var assets = AssetStore {};
    var view = Presentation {source,module,catalog,frame,scene,assets};
    sort_paths(names);
    for _,i in names.names {
        let name = file_key(names,i);
        let entry = json::member(scenarios,name);
        if !entry || !visual_case(s,view,opts,name,entry) { return false; }
    }
    s.results.append("]}");
    return true;
}

fn cmd_test_visual(s: VisualOptions&, opts: const RunOpts&, path: const u8[:], output: const u8[:], update: bool) -> i64 {
    s.update = update;
    var pipe: u8[>..] = [];
    s.gpu = env("PEN_GPU_PIPE",pipe) && pipe[..] == "1";
    var flag: u8[>..] = [];
    if !s.gpu || (env("PEN_SOFTWARE",flag) && flag[..] == "1") { s.software = true; }
    if s.golden.len == 0 { path_join(path_dir(path),"golden",s.golden); }
    if output.len == 0 {
        path_join(if opts.checkout { opts.game_dir[..] } else { "." },".pen/visual",s.output);
    } else { s.output.append(output); }
    var result_path: u8[>..] = [];
    var golden_path: u8[>..] = [];
    if !destination_path(s.output,result_path) || !destination_path(s.golden,golden_path) || result_path[..] == golden_path[..] {
        write_stderr("visual tests need separate output and golden directories\n"); return 1;
    }
    var ids = PathSet {};
    if s.last {
        if !read_file(str(result_path,"/review.json"),s.results) || !review_page(result_path,s.results,ids) {
            write_stderr(str("could not reopen ",result_path,"/review.json\n")); return 1;
        }
        return serve_review(s.port,ids,result_path,golden_path);
    }
    if !env("PEN_VISUAL_WORK",s.scratch) || s.scratch.len == 0 {
        write_stderr("use the pen launcher to create the scenario directory\n"); return 1;
    }
    let ok = run_visual_suite(s,opts,path);
    if s.gpu && !finish_device() { return 1; }
    if !ok { return 1; }
    if !ensure_directory(s.output) || !write_file_atomic(str(s.output,"/review.json"),s.results) ||
       !review_page(s.output,s.results,ids) {
        write_stderr("could not write visual review\n"); return 1;
    }
    write_stderr(str("\n",s.passed," passed, ",s.failed," failed, ",s.updated," written\nreview: ",s.output,"/review.html\n"));
    if s.review { return serve_review(s.port,ids,result_path,golden_path); }
    return if s.failed == 0 { 0 } else { 1 };
}
