import std;
import window_wire;
import os;
import gpu_web;
import gpu_scene;
import browser_player;

fn run_webgpu<Record>() {
    if run_browser_device() { return; }
    let enabled = file_exists("webgpu");
    let families: u32 = if enabled { web_open() } else { 0 };
    var gpu_device = WebDevice {};
    var candidate = WebDevice { trial: true };
    run_browser(enabled) { kind,graphics,renderer,assets,store,packet,layout,retained,width,height,rgba =>
        if kind != WINDOW_GPU {
            if !graphics.streaming { w_encoder(); }
            web_execute(gpu_device,graphics.bytes,rgba,kind == WINDOW_OVERLAY_END,graphics.local_picture)
        } else {
            graphics.texture_families = families;
            var device: WebDevice& = gpu_device;
            // The preview has its own camera, resource IDs and readback
            // size. A reload trial only validates, a preview also submits.
            let isolated = graphics.trial || graphics.preview;
            if isolated {
                candidate.trial = graphics.trial;
                candidate.kind.clear();
                device .= candidate;
                w_trial_begin();
            }
            w_encoder();
            let w = if graphics.preview { graphics.width as i64 } else { width };
            let h = if graphics.preview { graphics.height as i64 } else { height };
            if graphics.preview { rgba.resize(w*h*4,0); }
            var running = Record(graphics,renderer,assets,store,packet,layout,retained,w,h,device,rgba);
            if running { running = web_execute(device,graphics.bytes,rgba,true,graphics.local_picture); }
            if isolated { running = w_trial_end() && running; }
            running
        }
    };
}
