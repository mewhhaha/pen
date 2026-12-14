// Goose web standard library bindings. The browser only supplies the
// canvas, events, audio device and virtual files to the shared player.
import std;
import os;
import commands;
import gfx;
import mixer;
import gpu_scene;
import window_wire;
import vec;
import protocol;
import packets;
import window_keys;
import devices;

extern fn browser_opus(data: const u8[:], skip: i64, pcm: f32[:]) -> bool = "pen_decode_opus";

// The browser copies one observation per connected device. The protocol
// numbering, filtering, disconnects and haptic routing live in Goose.
extern fn browser_gamepads(data: f64[:], buttons: i32, axes: i32) -> i32 = "pen_gamepads";
extern fn browser_rumble(key: u64, low: f32, high: f32, ms: f32) = "pen_rumble";

const PAD_READING: i64 = 2+GAMEPAD_BUTTON_COUNT+GAMEPAD_AXIS_COUNT;

fn poll_browser_pads(p: Gamepads&, events: EventRecord[>..]&) {
    var data: f64[PAD_READING*MAX_GAMEPADS] = [0.0;PAD_READING*MAX_GAMEPADS];
    let count = browser_gamepads(data,GAMEPAD_BUTTON_COUNT as i32,GAMEPAD_AXIS_COUNT as i32) as i64;
    if count < 0 || count > MAX_GAMEPADS { return; }
    for i in count {
        let row = data[i*PAD_READING..];
        var buttons: f32[GAMEPAD_BUTTON_COUNT] = [0.0;GAMEPAD_BUTTON_COUNT];
        var axes: f32[GAMEPAD_AXIS_COUNT] = [0.0;GAMEPAD_AXIS_COUNT];
        for j in GAMEPAD_BUTTON_COUNT { buttons[j] = row[2+j] as! f32; }
        for j in GAMEPAD_AXIS_COUNT { axes[j] = row[2+GAMEPAD_BUTTON_COUNT+j] as! f32; }
        pad_sample(p,row[0] as u64,row[1] != 0.0,buttons,axes,events);
    }
    pad_finish(p,events);
}

// Each record from the DOM adapter has a kind and four numeric fields.
// Use one queue for touches and mouse events so they retain their order.
extern fn browser_pointers(data: f64[:]) -> i32 = "pen_pointers";

fn read_window(pads: Gamepads&, mouse: MouseState&, touches: TouchState&, events: EventRecord[>..]&) -> bool {
    if !gfx::frame() { return false; }
    var raw: f64[5120] = [0.0;5120];
    let count = browser_pointers(raw) as i64;
    if count < 0 {
        cancel_touches(touches,events);
        events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
    } else {
        for i in count {
            let at = i*5;
            let kind = raw[at] as i64;
            let x = raw[at+1] as! f32;
            let y = raw[at+2] as! f32;
            let u = raw[at+3] as! f32;
            let v = raw[at+4] as! f32;
            if kind == 0 { touch_input(touches,raw[at+1] as u64,raw[at+2] as i64,u,v,events); }
            else if kind == 1 { mouse_position(mouse,x,y,events); }
            else if kind == 2 { mouse_motion(mouse,x,y,u,v,events); }
            else if kind == 3 || kind == 4 { mouse_button(mouse,kind == 3,x,events); }
            else if kind == 5 { mouse_wheel(mouse,x,y as i64,u,events); }
        }
    }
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
        } else if kind == gfx::EVENT_FOCUS_LOST {
            cancel_touches(touches,events);
            events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
        }
    }
    poll_browser_pads(pads,events);
    return true;
}

fn run_browser<Render>(use_gpu: bool) {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    opts.data_dir.append("data");
    opts.headless = false;
    opts.browser = true;
    if file_exists("dev/build") { opts.dev_dir.append("dev"); }
    opts.gpu = use_gpu;
    opts.frames = 2147483647;
    if !gfx::open("Pen",opts.width,opts.height) { abort(gfx::error()); }
    gfx::text_input(true);
    var pads = Gamepads {};
    var touches = TouchState {};
    var mouse = MouseState {};
    var mix = Mixer { web: true };
    var pcm: u8[>..] = [];
    let image = gfx::texture2d(opts.width,opts.height);
    let filter = gfx::sampler(gfx::NEAREST,gfx::CLAMP);
    let pipe = gfx::pipeline(embed_shader("web.vert"),embed_shader("web.frag"));
    if pipe.id == 0 { abort(gfx::error()); }
    let status = run_game(opts,mix.monitor) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_GPU {
            running = Render(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height,rgba);
        } else if kind == WINDOW_SHOW {
            each_haptic(packet,layout) { slot,low,high,ms =>
                if pads.slots[slot].connected { browser_rumble(pads.keys[slot],low,high,ms); }
            };
            mix_using(mix,assets,catalog,packet,layout,pcm) { raw, start, dst =>
                browser_opus(raw,start,dst)
            };
            write_stdout(pcm);
            if !gfx::update_texture(image,rgba) || !gfx::begin_screen(float4 {0.0,0.0,0.0,1.0}) { abort(gfx::error()); }
            gfx::bind(pipe);
            gfx::bind_texture(gfx::FRAGMENT,0,image,filter);
            gfx::draw(3);
            gfx::end_pass();
        } else { running = read_window(pads,mouse,touches,events); }
        running
    };
    gfx::close();
    exit(status);
}
