// The CLI runs recipes sequentially in dependency order. A check only
// consults the cache and reports drift, including files missing on disk.
import std;
import os;
import globs;
import pipeline_graph;
import pipeline_watch;
import asset_cache;
import atlas;
import assets;
import checkout;
import plugins;
import launcher;
import text_util;

const STEP_CURRENT: i64 = 0;
const STEP_BUILT: i64 = 1;
const STEP_RESTORED: i64 = 2;
const STEP_SKIPPED: i64 = 3;
const STEP_UNKNOWN: i64 = 4;
const STEP_STALE: i64 = 5;

fn join_names(items: const PathSet&) -> u8[>..] {
    var text: u8[>..] = [];
    for _,i in items.names {
        if i > 0 { text.append(", "); }
        text.append(file_key(items,i));
    }
    return text;
}

fn build_recipe(g: const AssetPipeline&, step: AssetStep, root: const u8[:]) -> bool {
    if step.atlas { return build_atlas(g,step,root); }
    child_request("recipe",1,1);
    pipe_field(root);
    pipe_field(step_string(g,step.name));
    let status = child_reply();
    return status == 0 || pipeline_error(str("just ",step_string(g,step.name)," failed (",status,")"));
}

fn advance_step(g: const AssetPipeline&, pos: i64, root: const u8[:], cache: const u8[:], check: bool, live: bool, h: SourceDigests&) -> i64 {
    let step = g.steps[g.order[pos]];
    let label = str("assets: ",step_string(g,step.name),": ");
    let cached = step.outputs.len > 0;
    var key: u8[>..] = [];
    if !recipe_key(g,step,root,h,key) { return -1; }
    if cached && file_exists(step_record(cache,key)) {
        var changed = PathSet {};
        if !check_record(g,pos,root,cache,key,check,changed) { return -1; }
        if changed.names.len == 0 {
            write_stderr(str(label,"up to date\n"));
            return STEP_CURRENT;
        }
        if check {
            write_stderr(str(label,"out of date: ",join_names(changed),"\n"));
            return STEP_STALE;
        }
        write_stderr(str(label,changed.names.len," outputs restored from the cache\n"));
        return STEP_RESTORED;
    }
    if check {
        write_stderr(str(label,"not checked: the cache has no build of its sources\n"));
        return STEP_UNKNOWN;
    }
    var missing = PathSet {};
    for span in g.items[step.requires.start..step.requires.start+step.requires.len] {
        let tool = step_string(g,span);
        child_request("installed",1,1);
        pipe_field(tool);
        if child_reply() != 0 { add_path(missing,tool); }
    }
    if missing.names.len > 0 {
        write_stderr(str(label,"skipped: ",join_names(missing)," not installed\n"));
        return STEP_SKIPPED;
    }
    let started = clock_ns();
    if !build_recipe(g,step,root) { return -1; }
    if cached {
        var current: u8[>..] = [];
        if !recipe_key(g,step,root,h,current) { return -1; }
        // A live edit while a long recipe runs schedules another build.
        // Never store its old output under the new input's digest.
        if !live || key[..] == current[..] {
            if !record_step(g,step,root,cache,current,(clock_ns()-started) as f64/1e9) { return -1; }
        }
    }
    write_stderr(str(label,"built\n"));
    return STEP_BUILT;
}

fn run_assets(project: const u8[:], cache: const u8[:], only: const PathSet&, check: bool, watch: bool) -> bool {
    var root: u8[>..] = [];
    if file_exists(str(project,"/pipeline.json")) || !find_checkout(project,root) {
        if !resolve_path(project,root) { return pipeline_error(str("cannot find project ",project)); }
    }
    var g = AssetPipeline {};
    if !load_steps(g,root) { return false; }
    for _,i in only.names {
        let name = file_key(only,i);
        var found = false;
        for s in g.steps { if step_string(g,s.name) == name { found = true; break; } }
        if !found { return pipeline_error(str("pipeline.json has no step ",name)); }
    }
    if !ensure_directory(str(cache,"/records/steps")) { return pipeline_error(str("cannot open cache ",cache)); }
    var hashes = SourceDigests {reuse:check};
    if watch {
        return watch_assets(g,root) { pos =>
            if advance_step(g,pos,root,cache,false,true,hashes) < 0 {
                write_stderr("pipeline: recipe failed, watching for further edits\n");
            }
        };
    }
    var counts: i64[6] = [0;6];
    var total: i64 = 0;
    var stale = PathSet {};
    for index,pos in g.order {
        let name = step_string(g,g.steps[index].name);
        if only.names.len != 0 && !has_path(only,name) { continue; }
        let status = advance_step(g,pos,root,cache,check,false,hashes);
        if status < 0 { return false; }
        if status == STEP_STALE { add_path(stale,name); }
        total += 1;
        counts[status] += 1;
    }
    if !check && !prune_cache(cache) { return pipeline_error("could not prune the asset cache"); }
    let words: const u8[:][6] = ["up to date","built","restored from the cache","skipped","not in the cache","out of date"];
    var report = str("assets: ",total," steps: ",counts[0]," ",words[0]);
    for i in 1..6 {
        if counts[i] > 0 { format(report,", ",counts[i]," ",words[i]); }
    }
    write_stderr(str(report,"\n"));
    return stale.names.len == 0 || pipeline_error(str("these steps' outputs are not what their sources build: ",join_names(stale)));
}

fn assets_command() -> i64 {
    var project: u8[>..] = [];
    var cache: u8[>..] = [];
    var only = PathSet {};
    var check = false;
    var watch = false;
    var i: i64 = 2;
    while i < arg_count() {
        var a: u8[>..] = [];
        arg(i,a);
        i += 1;
        if a[..] == "--watch" { watch = true; continue; }
        if a[..] == "--check" { check = true; continue; }
        if a[..] == "--help" || a[..] == "-h" {
            print("Usage: pen assets [--project DIR] [--check | --watch] [--only STEP]... [--cache DIR]");
            return 0;
        }
        if (a[..] != "--project" && a[..] != "--cache" && a[..] != "--only") || i >= arg_count() {
            write_stderr(str("assets: bad option or missing value: ",a,"\n"));
            return 2;
        }
        if a[..] == "--project" { project.clear(); arg(i,project); }
        else if a[..] == "--cache" { cache.clear(); arg(i,cache); }
        else { var name: u8[>..] = []; arg(i,name); add_path(only,name); }
        i += 1;
    }
    if watch && (check || only.names.len != 0) {
        write_stderr("assets: --watch monitors the whole pipeline and cannot be combined with --check or --only\n");
        return 2;
    }
    if project.len == 0 { project.push('.'); }
    if cache.len == 0 && !default_asset_cache(cache) { return 1; }
    var pipe: u8[>..] = [];
    if !env("PEN_LAUNCH_PIPE",pipe) || pipe[..] != "1" {
        write_stderr("assets: use the pen launcher to run checkout recipes\n");
        return 2;
    }
    var canonical: u8[>..] = [];
    let success = ensure_directory(cache) && resolve_path(cache,canonical) && run_assets(project,canonical,only,check,watch);
    finish_compilation();
    return if success { 0 } else { 1 };
}
