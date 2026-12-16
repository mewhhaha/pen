// Goose web standard library bindings. The browser only supplies the
// canvas, events, audio device and virtual files to the shared player.
import std;
import os;
import commands;
import frame_profile;
import worker_package;
import gfx;
import browser_sound;
import browser_replay;
import audio_monitor;
import gpu_scene;
import window_wire;
import vec;
import protocol;
import packets;
import devices;
import services;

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
            } else if kind == 11 {
                // The last lane selects the developer guest until dispatch.
                events.push(ev_make(EV_UI_ACTION,x,y,0.0,u));
            } else if kind == 10 {
                cancel_touches(touches,events);
                events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
            }
        }
    }
    poll_browser_pads(pads,events);
    return true;
}

// Limit outstanding pictures before polling input or advancing another tick.
extern fn browser_pace(limit: u32) = "wgpu_pace";

// The accessibility filter runs on copied pixels in Goose. Upload its
// result to the same canvas that normally receives GPU texture copies.
extern fn browser_pixels(rgba: const u8[:]) = "wgpu_pixels";

// Only the live browser entry imports page devices. Replies become copied
// input events on the next poll. Dropping session state retires older reads.
extern fn browser_open(address: const u8[:]) -> i32 = "pen_open";
extern fn browser_clipboard(epoch: u32, id: u32, copy_count: i32, text: const u8[:]) = "pen_clipboard";
extern fn browser_clipboard_poll(epoch: u32, reply: u32[:], text: u8[:]) -> i32 = "pen_clipboard_poll";

fn poll_clipboard(svcs: HostServices&) {
    var reply: u32[3] = [0;3];
    var text: u8[WINDOW_CLIPBOARD_BYTES] = [0;WINDOW_CLIPBOARD_BYTES];
    while true {
        let n = browser_clipboard_poll(svcs.device_epoch,reply,text);
        if n < 0 { break; }
        svcs.clipboard_waiting -= 1;
        var values: f32[>..] = [];
        if n > 0 { utf8_to_codepoints(text[..n],values); }
        let status = if reply[1] == 1 { SERVICE_STATUS_OK } else { SERVICE_STATUS_UNAVAILABLE };
        push_service_answer_events(reply[0],status,reply[2] as f32,values,svcs.pending_answers);
    }
}

fn page_service(svcs: HostServices&, service: i64, op: i64, id: u32, values: const f32[:]) -> bool {
    if service == PAGE_POLL {
        if svcs.clipboard_waiting > 0 { poll_clipboard(svcs); }
        return true;
    }
    var status = SERVICE_STATUS_UNKNOWN;
    var value: f32 = 0.0;
    var text: u8[>..] = [];
    if service == SERVICE_URL && op == URL_OP_OPEN {
        if !openable_url(values,text) { status = SERVICE_STATUS_FAILED; }
        else if browser_open(text) != 0 { status = SERVICE_STATUS_OK; value = 1.0; }
        else { status = SERVICE_STATUS_UNAVAILABLE; }
    } else if service == SERVICE_CLIPBOARD {
        if op == CLIPBOARD_OP_COPY {
            codepoints_to_utf8(values,text);
            svcs.clipboard_waiting += 1;
            browser_clipboard(svcs.device_epoch,id,values.len as! i32,text);
            return true;
        }
        if op == CLIPBOARD_OP_PASTE {
            svcs.clipboard_waiting += 1;
            browser_clipboard(svcs.device_epoch,id,-1,text);
            return true;
        }
    }
    var empty: f32[>..] = [];
    push_service_answer_events(id,status,value,empty,svcs.pending_answers);
    return true;
}

fn page_session<Display,Advance>(opts: const RunOpts&, monitor: AudioMonitor&) -> i64 {
    return drive_devices<Display,Advance>(opts,monitor,null,false) { svcs,service,op,id,values =>
        page_service(svcs,service,op,id,values)
    };
}

fn page_game<Display>(opts: const RunOpts&, monitor: AudioMonitor&) -> i64 {
    return page_session<Display>(opts,monitor) { game,events,packet,layout,fb,pictured,tick,ended => DRIVE_TICK };
}

// Dispatch non-visual instances before probing the presentation device.
fn run_browser_device() -> bool {
    if arg_count() == 3 {
        var mode: u8[>..] = [];
        arg(1,mode);
        if mode[..] == "--sound-device" { sound_device(); return true; }
        if mode[..] == "--kernel-worker" {
            if kernel_worker() != 0 { abort("kernel worker failed"); }
            return true;
        }
    }
    return false;
}

fn open_page(use_gpu: bool,width: i64,height: i64,image: gfx::Texture&,filter: gfx::Sampler&,pipe: gfx::Pipeline&) {
    page_viewport(width as i32,height as i32);
    if use_gpu {
        if !gfx::open_headless(width,height) { abort(gfx::error()); }
    } else {
        if !gfx::open("Pen",width,height) { abort(gfx::error()); }
        image = gfx::texture2d(width,height);
        filter = gfx::sampler(gfx::NEAREST,gfx::CLAMP);
        pipe = gfx::pipeline(embed_shader("web.vert"),embed_shader("web.frag"));
        if pipe.id == 0 { abort(gfx::error()); }
    }
}

fn run_browser<Render>(use_gpu: bool) {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    opts.data_dir.append("data");
    opts.headless = false;
    opts.browser = true;
    if !frame_count_env("PEN_WEB_WIDTH",opts.width) || !frame_count_env("PEN_WEB_HEIGHT",opts.height) ||
       opts.width < 1 || opts.height < 1 || opts.width > 8192 || opts.height > 8192 {
        abort("invalid canvas size");
    }
    if file_exists("dev/build") { opts.dev_dir.append("dev"); }
    opts.gpu = use_gpu;
    // Keep the frame clock in both modes. Only the software player
    // needs a WebGL context and a full-screen presentation pipeline.
    var image = gfx::Texture {0};
    var filter = gfx::Sampler {0};
    var pipe = gfx::Pipeline {0};
    var screen_width = opts.width;
    var screen_height = opts.height;
    open_page(use_gpu,screen_width,screen_height,image,filter,pipe);
    var pads = Gamepads {};
    var touches = TouchState {};
    var mouse = MouseState {};
    var monitor = AudioMonitor {};
    let tools = opts.dev_dir.len > 0 || file_exists("game/.pen/runtime/devtools.wasm");
    if tools { monitor.buffer = -1; monitor.latency = page_latency(); }
    var sound: f32[>..] = [];
    let status = page_game(opts,monitor) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_RESIZE {
            screen_width = graphics.width as i64;
            screen_height = graphics.height as i64;
            open_page(use_gpu,screen_width,screen_height,image,filter,pipe);
        } else if kind == WINDOW_GPU || kind == WINDOW_OVERLAY_MORE || kind == WINDOW_OVERLAY_END {
            running = Render(kind,graphics,renderer,catalog,assets,store,packet,layout,retained,screen_width,screen_height,rgba);
        } else if kind == WINDOW_SHOW || kind == WINDOW_PAUSED {
            let field = focused_field(packet,layout);
            browser_field(if field.active { 1 } else { 0 },field.x,field.y,field.width,field.height);
            if kind == WINDOW_SHOW {
                each_haptic(packet,layout) { slot,low,high,ms =>
                    if pads.slots[slot].connected { browser_rumble(pads.keys[slot],low,high,ms); }
                };
                publish_sound(monitor,catalog.revision,packet,layout,sound);
            }
            if use_gpu {
                if !graphics.local_picture { browser_pixels(rgba); }
            } else {
                if !gfx::update_texture(image,rgba) || !gfx::begin_screen(float4 {0.0,0.0,0.0,1.0}) { abort(gfx::error()); }
                gfx::bind(pipe);
                gfx::bind_texture(gfx::FRAGMENT,0,image,filter);
                gfx::draw(3);
                gfx::end_pass();
            }
        } else {
            let start = if tools { clock_ns() } else { 0 };
            if use_gpu { browser_pace(2); }
            running = gfx::frame();
            if start != 0 { graphics.timing.poll_ns = clock_ns()-start; }
            if monitor.buffer != 0 { read_meters(monitor); }
            if running { running = read_window(pads,mouse,touches,events); }
        }
        running
    };
    gfx::close();
    exit(status);
}
