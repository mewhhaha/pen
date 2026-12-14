import engine from "../platform/web";
import browser_gpu;
import gpu_scene;
import gpu_web;

fn main() {
    run_webgpu() { graphics,renderer,catalog,assets,store,packet,layout,retained,width,height,device,rgba =>
        gpu_record_2d(graphics,renderer,assets,store,packet,layout,retained,width,height) { commands =>
            if !web_execute(device,commands.bytes,rgba,false) { abort("WebGPU upload failed"); }
            commands.bytes.clear();
        }
    };
}
