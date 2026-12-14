// Select the smallest precompiled Goose player that supplies the requested
// features. Only the chosen module is copied to the site.
import os;
import std;
import json;
import text_util;

struct WebPlan {
    compact: bool = false,
    gpu: bool = false,
    flat: bool = false,
    full: bool = false,
}

fn request_web_feature(plan: WebPlan&, value: const u8[:]) -> bool {
    let feature = trim(value);
    if feature.len == 0 { return true; }
    // Shared runtime services are available in every tier.
    if feature == "gamepad" || feature == "locales" || feature == "kernels" ||
       feature == "saved-adapter" || feature == "sound-recipes" || feature == "audio-advanced" ||
       feature == "mesh-json" || feature == "texture-recipes" { return true; }
    plan.gpu = true;
    if feature == "web-2d" || feature == "render-2d" { plan.flat = true; return true; }
    if feature == "web-3d" || feature == "render-3d" || feature == "compact" || feature == "default" ||
       feature == "render-env" || feature == "render-particles" || feature == "render-lines" ||
       feature == "render-jfa-outline" || feature == "render-meshlets" || feature == "render-oit" ||
       feature == "render-atmosphere" || feature == "render-pbr-decals" || feature == "render-post-fx" ||
       feature == "render-volume" || feature == "render-ssgi" || feature == "render-subsurface" ||
       feature == "render-taa" || feature == "render-dof" || feature == "render-area-lights" ||
       feature == "render-decals" || feature == "render-particles-cpu" ||
       feature == "render-gpu-culling" || feature == "render-rt" {
        plan.full = true;
        return true;
    }
    write_stderr(str("build: unsupported web feature ",feature,"\n"));
    return false;
}

fn read_web_plan(plan: WebPlan&, dir: const u8[:], override_list: bool) -> bool {
    var raw: u8[>..] = [];
    if !read_file(str(dir,"/pen.json"),raw) { return false; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,_ = json::parse(raw,doc,decoded);
    if !root || !json_is_obj(root) { return false; }
    let web = json::member(root,"web");
    if !web { return true; }
    if !json_is_obj(web) { return false; }
    let mode = json::member(web,"mode");
    let list = json::member(web,"features");
    if mode {
        let name,ok = json::as_string(mode);
        if !ok || (name != "2d" && name != "3d") { return false; }
        if !override_list && !list {
            plan.gpu = true;
            plan.flat = name == "2d";
            plan.full = name == "3d";
        }
    }
    if list {
        if !json_is_arr(list) { return false; }
        if !override_list { plan.compact = true; }
        var entry .= list.first;
        while entry {
            let name,ok = json::as_string(entry);
            if !ok || (!override_list && !request_web_feature(plan,name)) { return false; }
            entry .= entry.next;
        }
    }
    return true;
}

fn web_plan(plan: WebPlan&, dir: const u8[:], checkout: bool, explicit: bool, features: const u8[:]) -> bool {
    if checkout && !read_web_plan(plan,dir,explicit) {
        write_stderr("build: invalid pen.json web settings, expected mode 2d or 3d and a string array for features\n");
        return false;
    }
    if explicit {
        plan.compact = true;
        for value in split(features,',') {
            if !request_web_feature(plan,value) { return false; }
        }
    }
    return true;
}

fn web_player(plan: const WebPlan&) -> const u8[:] {
    if plan.full { return "player.wasm"; }
    if plan.flat { return "player_2d.wasm"; }
    if plan.compact && !plan.gpu { return "player_compact.wasm"; }
    return "player.wasm";
}
