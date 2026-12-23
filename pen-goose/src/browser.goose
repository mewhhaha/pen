import engine from "../platform/web";
import browser_gpu;
import gpu_scene;
import gpu_web;

import std;
import json;
import json_parse;
import os;
import gpu;
import asset_data;
import protocol;
import retained_scene;

fn gpu_record_web<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     width: i64, height: i64) -> bool {
    return gpu_record<Flush>(g,s,dir,assets,original,lay,retained,width,height) { store,mesh,dag,streaming =>
        // Web players use the acceleration data supplied by the bundle.
    };
}

extern fn preload_slot() -> bool = "wgpu_preload_slot";

// Material metadata is resident, but a shader normally loads on the first
// draw. Prepare selected pipelines without requesting geometry or textures.
struct WarmVariant {
    material: i64,
    inset: bool,
    persistent: bool = false,
}
root struct WarmQueue {
    checked: bool = false,
    jobs: WarmVariant[>..] = [],
    next: i64 = 0,
}

fn warm_key(keys: json::Node?, name: const u8[:]) -> bool {
    guard keys else { return false; }
    var key = keys.first;
    while key {
        let value,ok = json::as_string(key);
        if ok && value == name { return true; }
        key .= key.next;
    }
    return false;
}

fn warm_plan(queue: WarmQueue&, catalog: const Catalog&, assets: const AssetStore&) {
    queue.checked = true;
    var bytes: u8[>..] = [];
    if !read_file("preload.json",bytes) { return; }
    var doc: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root,err = parse_json(bytes,doc,decoded);
    if !root || err.len != 0 { return; }
    let materials = json::member(root,"preloadMeshMaterials");
    let insets = json::member(root,"preloadInsetShaders");
    for path,index in catalog.materials {
        if index >= assets.materials.len || !warm_key(materials,catalog_str(catalog,path)) { continue; }
        let m = assets.materials[index];
        if !m.loaded || m.shader_id < 0 || m.shader_id >= assets.dependencies.len { continue; }
        let span = assets.dependencies[m.shader_id];
        queue.jobs.push(WarmVariant { material: index, inset: false });
        if warm_key(insets,assets.dependency_names[span.start..span.start+span.len]) {
            queue.jobs.push(WarmVariant { material: index, inset: true });
        }
    }
}

fn warm_next(queue: WarmQueue&, g: GpuFrame&, s: GpuScene&, catalog: const Catalog&, dir: const u8[:],
             assets: const AssetStore&, packet: const f32[:], device: WebDevice&, pixels: u8[>..]&) {
    if g.target == 0 || g.trial || g.preview || g.history_only { return; }
    if !queue.checked { warm_plan(queue,catalog,assets); }
    // Keep a slot for a pipeline that the foreground frame actually needs.
    if queue.next >= queue.jobs.len || !preload_slot() { return; }
    let job = queue.jobs[queue.next];
    queue.next += 1;
    if job.material >= assets.materials.len { return; }
    let m = assets.materials[job.material];
    g.bytes.clear();
    let shader = g_program(g,dir,assets,m.shader_id);
    if shader == 0 { return; }
    if s.scene_layout == 0 { mesh_initialize(g,s,assets,packet); }
    let stages = g.programs[m.shader_id].stages;
    let blend = m.blend || m.a != 1.0 || m.surface[8] > 0.0;
    if !job.persistent && stages.persistent && !blend {
        queue.jobs.push(WarmVariant {material: job.material, inset: job.inset, persistent: true});
    }
    if job.persistent || stages.vertex {
        let reverse = !job.inset && g.reversed_z;
        let _ = mesh_variant(g,s,shader,false,job.persistent,blend,job.inset,reverse,false,0,false);
    }
    if !web_execute(device,g.bytes,pixels,false) { abort("WebGPU preload failed"); }
}

fn main() {
    var warm = WarmQueue {};
    run_webgpu() { graphics,renderer,catalog,assets,store,packet,layout,retained,width,height,device,rgba =>
        warm_next(warm,graphics,renderer,catalog,assets,store,packet,device,rgba);
        gpu_record_web(graphics,renderer,assets,store,packet,layout,retained,width,height) { commands =>
            if !web_execute(device,commands.bytes,rgba,false) { abort("WebGPU upload failed"); }
            commands.bytes.clear();
        }
    };
}
