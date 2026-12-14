import engine from "../platform/web";
// There is no GPU device in a software-only export. Specializing the
// display here also keeps the WebGPU code and shaders out of scene trials.
import browser_player;

fn main() {
    if run_browser_device() { return; }
    run_browser(false) { kind,graphics,renderer,catalog,assets,store,packet,layout,retained,width,height,rgba => false };
}
