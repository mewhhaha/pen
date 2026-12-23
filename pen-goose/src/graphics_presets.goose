// Graphics presets are sparse first-run preferences. The game owns lane
// names and values. The native device supplies only WebGPU adapter facts.
import std;
import os;
import json;
import json_parse;
import binary;
import gpu_wire;
import window_wire;
import protocol;
import services;
import assets;
import text_util;
import packets;
import math_ext;

fn graphics_tier(name: const u8[:]) -> bool {
    return name == "software" || name == "handheld" || name == "low" || name == "medium" || name == "high";
}

fn adapter_tier(gpu: bool, deck: bool, name: u8[>..]&) -> const u8[:] {
    if !gpu { name.append("software renderer"); return "software"; }
    send_word(WINDOW_GPU);
    send_word(G_QUERY_HARDWARE);
    var info: u8[>..] = [];
    if !read_exact(info,4) { return "medium"; }
    let size = binary::u32le(info,0) as i64;
    if size < 8 || size > 8200 || !read_exact(info,size) { return "medium"; }
    name.append(info[8..]);
    let kind = binary::u32le(info,0);
    let vendor = binary::u32le(info,4);
    let model = info[8..];
    to_lower(model);
    // WGPUAdapterType values from webgpu.h.
    if kind == 3 || find(model,"llvmpipe") >= 0 || find(model,"lavapipe") >= 0 ||
       find(model,"swiftshader") >= 0 || find(model,"basic render driver") >= 0 { return "software"; }
    if deck || find(model,"vangogh") >= 0 { return "handheld"; }
    if kind == 1 { return "high"; }
    if kind == 2 && vendor != 0x106b && vendor != 0x1002 &&
       !(vendor == 0x8086 && find(model,"arc") >= 0) { return "low"; }
    return "medium";
}

fn read_graphics_presets(raw: u8[:], tier: const u8[:], name: const u8[:], out: EventRecord[>..]&) -> bool {
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(raw,doc,decoded);
    if err.len > 0 || !root { return false; }
    let lanes = json::member(root,"lanes");
    let presets = json::member(root,"presets");
    if !lanes || !json_is_obj(lanes) || !presets || !json_is_obj(presets) { return false; }
    var field = lanes.first;
    while field {
        let index,ok = json::as_i64(field);
        if !ok || index < 0 || index > 4294967295 { return false; }
        field .= field.next;
    }
    // Validate the entire file before emitting any events, including
    // presets for adapters other than the one in use.
    var preset = presets.first;
    while preset {
        if !graphics_tier(preset.key) || !json_is_obj(preset) { return false; }
        var entry = preset.first;
        while entry {
            let value,number = json::as_f64(entry);
            if !number || !is_finite_f32(value as! f32) || !json::member(lanes,entry.key) { return false; }
            entry .= entry.next;
        }
        preset .= preset.next;
    }
    var selected = json::member(presets,tier);
    if !selected && (tier == "high" || tier == "handheld") { selected .= json::member(presets,"medium"); }
    if !selected { selected .= json::member(presets,"low"); }
    if selected {
        write_stderr(str("graphics: the ",selected.key," preset for ",name," (",tier," tier)\n"));
        var entry = selected.first;
        while entry {
            let index,_ = json::as_i64(json::member(lanes,entry.key));
            let value,_ = json::as_f64(entry);
            out.push(ev_make(EV_PREFERENCE,index as f32,value as! f32,0.0,0.0));
            entry .= entry.next;
        }
        sort(out) { a,b => a.b < b.b };
    }
    return true;
}

fn first_graphics_preset(s: HostServices&, assets_dir: const u8[:], headless: bool, gpu: bool) {
    var asked: u8[>..] = [];
    if !env("PEN_GRAPHICS_TIER",asked) {
        if headless { return; }
        asked.append("auto");
    }
    if asked[..] != "auto" && !graphics_tier(asked) {
        write_stderr(str("graphics: no preset: PEN_GRAPHICS_TIER=",asked,": auto, software, handheld, low, medium or high\n"));
        return;
    }
    var path: u8[>..] = [];
    path_join(path_dir(assets_dir),"presets.json",path);
    var raw: u8[>..] = [];
    if !read_file(path,raw) { return; }
    var name: u8[>..] = [];
    let detected = adapter_tier(gpu,s.handheld,name);
    let tier = if asked[..] == "auto" { detected } else { asked[..] };
    if !read_graphics_presets(raw,tier,name,s.graphics_preset) {
        write_stderr(str("graphics: no preset: invalid ",path,"\n"));
    }
}
