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
// Keys and composition updates reference ranges of the same UTF-8 batch.
extern fn browser_input(data: f64[:], text: u8[:]) -> i32 = "pen_input";
extern fn browser_field(active: i32, x: f32, y: f32, w: f32, h: f32) = "pen_text_field";

fn browser_key(key: u8[:], down: bool, repeat: bool, typed: bool, events: EventRecord[>..]&) {
    var code = key_code(key);
    if code == KEY_F11 as f32 { return; }
    var count: i64 = 0;
    var cp: f32 = 0.0;
    each_utf8(key) { count += 1; cp = it as f32; }
    if count == 1 { code = character_key(cp); }
    if !down || !repeat {
        events.push(ev_make(if down { EV_KEY_DOWN } else { EV_KEY_UP },code,0.0,0.0,0.0));
    }
    if down && typed && count == 1 && printable(cp) {
        events.push(ev_make(EV_TEXT_INPUT,cp,0.0,0.0,0.0));
    }
}

fn read_window(pads: Gamepads&, mouse: MouseState&, touches: TouchState&, events: EventRecord[>..]&) -> bool {
    if !gfx::frame() { return false; }
    var raw: f64[5120] = [0.0;5120];
    var text: u8[16384] = [0;16384];
    let count = browser_input(raw,text) as i64;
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
            else if kind >= 6 && kind <= 9 {
                let start = x as i64;
                let end = start + y as i64;
                if start >= 0 && end >= start && end <= text.len {
                    if kind <= 7 { browser_key(text[start..end],kind == 6,u != 0.0,v != 0.0,events); }
                    else { text_events(text[start..end],kind == 8,u as i64,true,events); }
                }
            } else if kind == 10 {
                cancel_touches(touches,events);
                events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
            }
        }
    }
    poll_browser_pads(pads,events);
    return true;
}

// The accessibility filter runs on copied pixels in Goose. Upload its
// result to the same canvas that normally receives GPU texture copies.
extern fn browser_pixels(rgba: const u8[:]) = "wgpu_pixels";

fn run_browser<Render>(use_gpu: bool) {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    opts.data_dir.append("data");
    opts.headless = false;
    opts.browser = true;
    if file_exists("dev/build") { opts.dev_dir.append("dev"); }
    opts.gpu = use_gpu;
    opts.frames = 2147483647;
    // Keep the frame clock in both modes. Only the software player
    // needs a WebGL context and a full-screen presentation pipeline.
    var image = gfx::Texture {0};
    var filter = gfx::Sampler {0};
    var pipe = gfx::Pipeline {0};
    if use_gpu {
        if !gfx::open_headless(opts.width,opts.height) { abort(gfx::error()); }
    } else {
        if !gfx::open("Pen",opts.width,opts.height) { abort(gfx::error()); }
        image = gfx::texture2d(opts.width,opts.height);
        filter = gfx::sampler(gfx::NEAREST,gfx::CLAMP);
        pipe = gfx::pipeline(embed_shader("web.vert"),embed_shader("web.frag"));
        if pipe.id == 0 { abort(gfx::error()); }
    }
    var pads = Gamepads {};
    var touches = TouchState {};
    var mouse = MouseState {};
    var mix = Mixer { web: true };
    var pcm: u8[>..] = [];
    let status = run_game(opts,mix.monitor) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_GPU {
            running = Render(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height,rgba);
        } else if kind == WINDOW_SHOW {
            let field = focused_field(packet,layout);
            browser_field(if field.active { 1 } else { 0 },field.x,field.y,field.width,field.height);
            each_haptic(packet,layout) { slot,low,high,ms =>
                if pads.slots[slot].connected { browser_rumble(pads.keys[slot],low,high,ms); }
            };
            mix_using(mix,assets,catalog,packet,layout,pcm) { raw, start, dst =>
                browser_opus(raw,start,dst)
            };
            write_stdout(pcm);
            if use_gpu {
                if !graphics.local_picture { browser_pixels(rgba); }
            } else {
                if !gfx::update_texture(image,rgba) || !gfx::begin_screen(float4 {0.0,0.0,0.0,1.0}) { abort(gfx::error()); }
                gfx::bind(pipe);
                gfx::bind_texture(gfx::FRAGMENT,0,image,filter);
                gfx::draw(3);
                gfx::end_pass();
            }
        } else { running = read_window(pads,mouse,touches,events); }
        running
    };
    gfx::close();
    exit(status);
}
