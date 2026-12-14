import engine from "../platform/web";
import browser_gpu;
import gpu_scene;
import gpu_web;

import gpu;
import asset_data;
import protocol;
import retained_scene;

fn gpu_record_web<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     width: i64, height: i64) -> bool {
    return gpu_record<Flush>(g,s,dir,assets,original,lay,retained,width,height) { store,mesh,dag =>
        // Web players use the acceleration data supplied by the bundle.
    };
}

fn main() {
    run_webgpu() { graphics,renderer,assets,store,packet,layout,retained,width,height,device,rgba =>
        gpu_record_web(graphics,renderer,assets,store,packet,layout,retained,width,height) { commands =>
            if !web_execute(device,commands.bytes,rgba,false) { abort("WebGPU upload failed"); }
            commands.bytes.clear();
        }
    };
}
