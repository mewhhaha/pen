import std;
import os;
import gpu_web;
import gpu_scene;
import browser_player;

fn run_webgpu<Record>() {
    let enabled = file_exists("webgpu");
    let families: u32 = if enabled { web_open() } else { 0 };
    var gpu_device = WebDevice {};
    var candidate = WebDevice { trial: true };
    run_browser(enabled) { graphics,renderer,assets,store,packet,layout,retained,width,height,rgba =>
        graphics.texture_families = families;
        var device: WebDevice& = gpu_device;
        if graphics.trial {
            candidate.kind.clear();
            device .= candidate;
            w_trial_begin();
        }
        w_encoder();
        var running = Record(graphics,renderer,assets,store,packet,layout,retained,width,height,device,rgba);
        if running { running = web_execute(device,graphics.bytes,rgba,true,graphics.local_picture); }
        if graphics.trial { running = w_trial_end() && running; }
        running
    };
}
