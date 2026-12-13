// Goose web standard library bindings. The browser only supplies the
// canvas, events, audio device and virtual files to the shared player.
import std;
import os;
import commands;
import gfx;
import mixer;
import gpu_web;
import gpu_scene;
import window_wire;
import vec;
import protocol;
import packets;
import window_keys;

extern fn browser_opus(data: const u8[:], skip: i64, pcm: f32[:]) -> bool = "pen_decode_opus";

fn read_window(events: EventRecord[>..]&) -> bool {
    if !gfx::frame() { return false; }
    for ev in gfx::events() {
        let kind = ev.kind;
        if kind == gfx::EVENT_KEY_UP || kind == gfx::EVENT_KEY_DOWN {
            let code = button_code(ev.scancode,ev.keycode);
            if code > 0.0 {
                let tag = if kind == gfx::EVENT_KEY_UP { EV_KEY_UP } else { EV_KEY_DOWN };
                events.push(ev_make(tag,code,0.0,0.0,0.0));
            }
        } else if kind == gfx::EVENT_TEXT {
            events.push(ev_make(EV_TEXT_INPUT,ev.keycode as f32,0.0,0.0,0.0));
        } else if kind == gfx::EVENT_MOUSE_MOTION {
            events.push(ev_make(EV_POINTER_MOVE,0.0,ev.x,ev.y,0.0));
            events.push(ev_make(EV_MOUSE_MOTION,0.0,ev.dx,ev.dy,0.0));
        } else if kind == gfx::EVENT_MOUSE_DOWN || kind == gfx::EVENT_MOUSE_UP {
            let tag = if kind == gfx::EVENT_MOUSE_UP { EV_POINTER_UP } else { EV_POINTER_DOWN };
            events.push(ev_make(tag,(ev.button-1) as f32,ev.x,ev.y,0.0));
        } else if kind == gfx::EVENT_MOUSE_WHEEL {
            events.push(ev_make(EV_WHEEL,0.0,ev.x,ev.y,ev.wheel_y));
        } else if kind == gfx::EVENT_FOCUS_LOST {
            events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
        }
    }
    return true;
}

fn main() {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    opts.data_dir.append("data");
    opts.headless = false;
    opts.browser = true;
    if file_exists("dev/build") { opts.dev_dir.append("dev"); }
    opts.gpu = file_exists("webgpu");
    let families: u32 = if opts.gpu { web_open() } else { 0 };
    opts.frames = 2147483647;
    if !gfx::open("Pen",opts.width,opts.height) { abort(gfx::error()); }
    gfx::text_input(true);
    var gpu_device = WebDevice {};
    var candidate = WebDevice { trial: true };
    var mix = Mixer { web: true };
    var pcm: u8[>..] = [];
    let image = gfx::texture2d(opts.width,opts.height);
    let filter = gfx::sampler(gfx::NEAREST,gfx::CLAMP);
    let pipe = gfx::pipeline(embed_shader("web.vert"),embed_shader("web.frag"));
    if pipe.id == 0 { abort(gfx::error()); }
    let status = run_game(opts) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_GPU {
            graphics.texture_families = families;
            var device: WebDevice& = gpu_device;
            if graphics.trial {
                candidate.kind.clear();
                device .= candidate;
                w_trial_begin();
            }
            w_encoder();
            running = gpu_record(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height) { commands =>
                if !web_execute(device,commands.bytes,rgba,false) { abort("WebGPU upload failed"); }
                commands.bytes.clear();
            };
            if running { running = web_execute(device,graphics.bytes,rgba,true); }
            if graphics.trial { running = w_trial_end() && running; }
        } else if kind == WINDOW_SHOW {
            mix_using(mix,assets,catalog,packet,layout,pcm) { raw, start, dst =>
                browser_opus(raw,start,dst)
            };
            write_stdout(pcm);
            if !gfx::update_texture(image,rgba) || !gfx::begin_screen(float4 {0.0,0.0,0.0,1.0}) { abort(gfx::error()); }
            gfx::bind(pipe);
            gfx::bind_texture(gfx::FRAGMENT,0,image,filter);
            gfx::draw(3);
            gfx::end_pass();
        } else { running = read_window(events); }
        running
    };
    gfx::close();
    exit(status);
}
