// Desktop device process. Goose's native FFI supplies SDL2. The AOT player
// owns the guest VM, renderer, audio mixing and player data. The optional
// Steam device reads installed Workshop scenes and stages copies for upload.
import std;
import window_access;
import access_model;
import device_entry;
import os;
import binary;
import packets;
import protocol;
import devices;
import window_wire;
import opus_device;
import window_keys;
import window_modes;
import steam_device;
import steam_workshop;

extern "libSDL2-2.0.so.0" {
    fn SDL_ShowWindow(window:u64);
    fn access_version(version:u8&) = "SDL_GetVersion";
    fn SDL_Init(flags: u32) -> i32;
    fn SDL_GetError() -> u64;
    fn SDL_SetHint(name: const u8&, value: const u8&) -> i32;
    fn SDL_InitSubSystem(flags: u32) -> i32;
    fn SDL_Quit();
    fn SDL_OpenURL(url: const u8&) -> i32;
    fn SDL_SetClipboardText(text: const u8&) -> i32;
    fn SDL_HasClipboardText() -> i32;
    fn SDL_GetClipboardText() -> u64;
    fn SDL_free(ptr: u64);
    fn SDL_strlen(ptr: u64) -> u64;
    fn SDL_memcpy(dst: u8&, src: u64, n: u64) -> u64;
    fn SDL_CreateWindow(title: const u8&, x: i32, y: i32, w: i32, h: i32, flags: u32) -> u64;
    fn SDL_CreateRenderer(window: u64, index: i32, flags: u32) -> u64;
    fn SDL_RenderSetLogicalSize(renderer: u64, w: i32, h: i32) -> i32;
    fn SDL_CreateTexture(renderer: u64, format: u32, access: i32, w: i32, h: i32) -> u64;
    fn SDL_UpdateTexture(texture: u64, rect: u64, pixels: const u8&, pitch: i32) -> i32;
    fn SDL_RenderClear(renderer: u64) -> i32;
    fn SDL_RenderCopy(renderer: u64, texture: u64, src: u64, dst: u64) -> i32;
    fn SDL_RenderPresent(renderer: u64);
    fn SDL_DestroyTexture(texture: u64);
    fn SDL_DestroyRenderer(renderer: u64);
    fn SDL_DestroyWindow(window: u64);
    fn SDL_GetWindowWMInfo(window: u64, info: u8&) -> i32;
    fn SDL_SetRelativeMouseMode(enabled: i32) -> i32;
    fn SDL_ShowCursor(visible: i32) -> i32;
    fn SDL_StartTextInput();
    fn SDL_SetTextInputRect(rect: const i32&);
    fn SDL_RenderLogicalToWindow(renderer: u64, x: f32, y: f32, wx: i32&, wy: i32&);
    fn SDL_PollEvent(event: u8&) -> i32;
    fn SDL_GameControllerOpen(index: i32) -> u64;
    fn SDL_GameControllerGetAttached(controller: u64) -> i32;
    fn SDL_GameControllerGetButton(controller: u64, index: i32) -> u8;
    fn SDL_GameControllerGetAxis(controller: u64, index: i32) -> i16;
    fn SDL_GameControllerRumble(controller: u64, low: u16, high: u16, duration: u32) -> i32;
    fn SDL_GameControllerClose(controller: u64);
    fn SDL_OpenAudioDevice(name: u64, capture: i32, spec: const u8&, obtained: u64, changes: i32) -> u32;
    fn SDL_PauseAudioDevice(device: u32, pause_on: i32);
    fn SDL_GetQueuedAudioSize(device: u32) -> u32;
    fn SDL_QueueAudio(device: u32, data: const u8&, len: u32) -> i32;
    fn SDL_CloseAudioDevice(device: u32);
}

fn device_error(operation: const u8[:]) {
    let ptr = SDL_GetError();
    var message: u8[>..] = [];
    if ptr != 0 {
        let n = min(SDL_strlen(ptr),4096 as u64);
        if n > 0 {
            message.resize(n as i64,0);
            let _ = SDL_memcpy(message[0],ptr,n);
        }
    }
    write_stderr(str(operation," failed: ",message,"\n"));
    exit(1);
}

fn integer(data: const u8[:], at: i64) -> i32 { binary::u32le(data,at) as! i32 }

struct Controllers {
    handles: u64[MAX_GAMEPADS] = [0;MAX_GAMEPADS],
    pads: Gamepads = Gamepads {},
}

fn read_pads(dev: Controllers&, events: EventRecord[>..]&) {
    let order: i32[GAMEPAD_BUTTON_COUNT] = [0,1,2,3,9,10,-1,-1,4,6,7,8,11,12,13,14,5];
    for slot in MAX_GAMEPADS {
        let controller = dev.handles[slot];
        if controller == 0 { continue; }
        if SDL_GameControllerGetAttached(controller) == 0 {
            SDL_GameControllerClose(controller);
            dev.handles[slot] = 0;
            continue;
        }
        var buttons: f32[GAMEPAD_BUTTON_COUNT] = [0.0;GAMEPAD_BUTTON_COUNT];
        var axes: f32[GAMEPAD_AXIS_COUNT] = [0.0;GAMEPAD_AXIS_COUNT];
        for button,i in order {
            let value = if button < 0 { SDL_GameControllerGetAxis(controller,(i-2) as i32) / 32767.0 }
                        else { SDL_GameControllerGetButton(controller,button) as f64 };
            buttons[i] = value as! f32;
        }
        for i in GAMEPAD_AXIS_COUNT {
            let value = SDL_GameControllerGetAxis(controller,i as i32);
            let norm = if value < 0 { 32768.0 } else { 32767.0 };
            axes[i] = (value / norm) as! f32;
        }
        pad_sample(dev.pads,controller,true,buttons,axes,events);
    }
    pad_finish(dev.pads,events);
}

struct WindowSurface {
    window: u64 = 0,
    renderer: u64 = 0,
    texture: u64 = 0,
    flags: u32 = 0,
    w: i32 = 0,
    h: i32 = 0,
}

fn ensure_sdl_surface(s: WindowSurface&) {
    if s.renderer != 0 { return; }
    var renderer = SDL_CreateRenderer(s.window,-1,s.flags);
    if renderer == 0 && s.flags != 0 { renderer = SDL_CreateRenderer(s.window,-1,0); }
    if renderer == 0 { device_error("SDL_CreateRenderer"); }
    if SDL_RenderSetLogicalSize(renderer,s.w,s.h) != 0 { device_error("SDL_RenderSetLogicalSize"); }
    let texture = SDL_CreateTexture(renderer,0x16762004,1,s.w,s.h);
    if texture == 0 { device_error("SDL_CreateTexture"); }
    s.renderer = renderer;
    s.texture = texture;
}

struct InputMethod {
    window: u64 = 0,
    fullscreen: DesktopFallback = DesktopFallback {},
    renderer: u64 = 0,
    w: i32 = 0,
    h: i32 = 0,
    field: TextField = TextField {},
    composing: bool = false,
    held: bool[56] = [false;56],
    modifiers: u32 = 0,
}

fn locate_field(ime: const InputMethod&) {
    let box = ime.field;
    if !box.active { return; }
    var rect: i32[4] = [0;4];
    if ime.renderer != 0 {
        SDL_RenderLogicalToWindow(ime.renderer,box.x,box.y,rect[0],rect[1]);
        SDL_RenderLogicalToWindow(ime.renderer,box.x+box.width,box.y+box.height,rect[2],rect[3]);
    } else {
        let vx,vy,vw,vh = logical_viewport(ime.window,ime.w,ime.h);
        let sx = vw/(ime.w as f64);
        let sy = vh/(ime.h as f64);
        rect[0] = (vx + (box.x as f64)*sx) as! i32;
        rect[1] = (vy + (box.y as f64)*sy) as! i32;
        rect[2] = (vx + ((box.x+box.width) as f64)*sx) as! i32;
        rect[3] = (vy + ((box.y+box.height) as f64)*sy) as! i32;
    }
    rect[2] = max(rect[2]-rect[0],1);
    rect[3] = max(rect[3]-rect[1],1);
    SDL_SetTextInputRect(rect[0]);
}

fn end_composition(ime: InputMethod&, events: EventRecord[>..]&) {
    if ime.composing {
        events.push(ev_make(EV_COMPOSITION,0.0,0.0,0.0,0.0));
        ime.composing = false;
    }
}

fn device_key(ime: InputMethod&, raw: const u8[:], down: bool, events: EventRecord[>..]&) {
    let repeat = raw[13] != 0;
    let scan = integer(raw,16);
    ime.modifiers = binary::u32le(raw,24) & 65535;
    if scan == 68 {
        // F11 switches borderless desktop fullscreen. Neither edge is game input.
        if down && !repeat {
            toggle_fullscreen(ime.window,ime.fullscreen);
        }
        return;
    }
    let key = shortcut_code(scan);
    if key != 0 {
        // Require Ctrl and Shift with neither Alt nor the system key.
        let mods = ime.modifiers;
        let chord = (mods & 0x00c0) != 0 && (mods & 3) != 0 && (mods & 0x0f00) == 0;
        if down && chord && (!repeat || ime.held[scan]) {
            if !repeat || key == ',' || key == '.' {
                events.push(ev_make(WINDOW_SHORTCUT,key as f32,0.0,0.0,0.0));
            }
            ime.held[scan] = true;
            return;
        }
        // A release still belongs to the host after a modifier was released.
        if !down && ime.held[scan] { ime.held[scan] = false; return; }
    }
    if repeat { return; }
    let code = button_code(scan,integer(raw,20));
    if code > 0.0 { events.push(ev_make(if down { EV_KEY_DOWN } else { EV_KEY_UP },code,0.0,0.0,0.0)); }
}

fn lose_focus(ime: InputMethod&, mouse: MouseState&, touches: TouchState&, events: EventRecord[>..]&) {
    end_composition(ime,events);
    ime.modifiers = 0;
    for i in ime.held.len { ime.held[i] = false; }
    if mouse.locked { let _ = SDL_SetRelativeMouseMode(0); mouse.locked = false; }
    cancel_touches(touches,events);
    events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
}

fn poll_input(w: i32, h: i32, controllers: Controllers&, mouse: MouseState&, touches: TouchState&, ime: InputMethod&, steam: SteamDevice&,
              workshop: Workshop&, requested: u32, adapter:WindowAccess&, tree:const AccessTree&) -> bool {
    // SDL_Event is a 56-byte union. Read each member at its SDL2 offset.
    var raw: u8[64] = [0; 64];
    var events: EventRecord[>..] = [];
    if adapter.adapter != 0 && pen_access_poll() != 0 {
        events.push(ev_make(WINDOW_ACCESS_ACTION,-1.0,0.0,0.0,0.0));
    }
    let overlay = steam_frame(steam,workshop);
    steam_input_frame(steam.input,events);
    if overlay { lose_focus(ime,mouse,touches,events); }
    if !ime.field.active { end_composition(ime,events); }
    while events.len < WINDOW_EVENTS-MAX_GAMEPADS*(2+GAMEPAD_BUTTON_COUNT+GAMEPAD_AXIS_COUNT)-MAX_TOUCHES-32 && SDL_PollEvent(raw[0]) != 0 {
        let kind = integer(raw,0);
        if adapter.adapter != 0 {
            if kind == adapter.code as i32 {
                let request = binary::u64le(raw,16);
                kit_action(tree,request,events);
                accesskit_action_request_free(request);
                continue;
            }
            if kind == 0x200 && raw[12] == 6 { kit_present(adapter,tree,ime.window); }
            if adapter.mac && kind == 0x200 && (raw[12] == 12 || raw[12] == 13) {
                let changes = accesskit_macos_subclassing_adapter_update_view_focus_state(adapter.adapter,raw[12] == 12);
                if changes != 0 { accesskit_macos_queued_events_raise(changes); }
            }
        }
        if kind == 0x100 || (kind == 0x200 && raw[12] == 14) { return false; }
        if kind == 0x200 && raw[12] == 6 { locate_field(ime); }
        if kind == 0x200 && raw[12] == 13 {
            lose_focus(ime,mouse,touches,events);
        } else if kind == 0x300 || kind == 0x301 {
            device_key(ime,raw,kind == 0x300,events);
        } else if kind == 0x303 || kind == 0x302 {
            if kind == 0x303 && !ime.composing && (ime.modifiers & 0x0cc0) != 0 { continue; }
            var end: i64 = 12;
            while end < 44 && raw[end] != 0 { end += 1; }
            if kind == 0x303 {
                end_composition(ime,events);
                text_events(raw[12..end],false,0,false,events);
            } else if ime.field.active && end > 12 {
                text_events(raw[12..end],true,integer(raw,44) as i64,false,events);
                ime.composing = true;
            } else { end_composition(ime,events); }
        } else if kind >= 0x400 && kind <= 0x403 && integer(raw,12) != -1 {
            if kind == 0x400 {
                if mouse.locked {
                    mouse_motion(mouse,integer(raw,28) as f32,integer(raw,32) as f32,1.0,1.0,events);
                } else {
                    var mx = integer(raw,20) as f32;
                    var my = integer(raw,24) as f32;
                    if ime.renderer == 0 {
                        let vx,vy,vw,vh = logical_viewport(ime.window,w,h);
                        if vw > 0.0 && vh > 0.0 {
                            mx = ((((mx as f64)-vx)*(w as f64))/vw) as! f32;
                            my = ((((my as f64)-vy)*(h as f64))/vh) as! f32;
                        }
                    }
                    mouse_position(mouse,mx,my,events);
                }
            } else if kind == 0x403 {
                // SDL 2.0.18 added fractional wheel steps. Positive Y
                // points up unless SDL_MOUSEWHEEL_FLIPPED is set.
                let precise = binary::f32_of_bits(binary::u32le(raw,32));
                let lines = if precise != 0.0 { precise } else { integer(raw,20) as f32 };
                mouse_wheel(mouse,if integer(raw,24) == 1 { lines } else { -lines },1,0.0,events);
            } else if raw[16] != 0 {
                let down = kind == 0x401;
                if raw[16] == 3 && mouse.locked != down {
                    let result = SDL_SetRelativeMouseMode(if down { 1 } else { 0 });
                    mouse.locked = down && result == 0;
                }
                mouse_button(mouse,down,(raw[16]-1) as f32,events);
            }
        } else if kind == 0x653 {
            for i in MAX_GAMEPADS {
                if controllers.handles[i] == 0 {
                    controllers.handles[i] = SDL_GameControllerOpen(integer(raw,8));
                    break;
                }
            }
        } else if kind >= 0x700 && kind <= 0x702 {
            let x = binary::f32_of_bits(binary::u32le(raw,24));
            let y = binary::f32_of_bits(binary::u32le(raw,28));
            let phase = if kind == 0x700 { TOUCH_PHASE_START } else if kind == 0x701 { TOUCH_PHASE_END } else { TOUCH_PHASE_MOVE };
            touch_input(touches,binary::u64le(raw,16),phase,x*w,y*h,events);
        }
    }
    read_pads(controllers,events);
    var out: u8[>..] = [];
    binary::write_u32le(out,(events.len as u32) | (requested<<16));
    for e in events {
        binary::write_f32le(out,e.a);
        binary::write_f32le(out,e.b);
        binary::write_f32le(out,e.c);
        binary::write_f32le(out,e.d);
        binary::write_f32le(out,e.e);
    }
    write_stdout(out);
    flush_stdout();
    return true;
}

fn open_audio(samples: u32) -> u32 {
    if SDL_InitSubSystem(16) != 0 { return 0; }
    // SDL_AudioSpec on Linux, 48 kHz stereo float, queue mode.
    var spec: u8[32] = [0; 32];
    spec[0] = 0x80; spec[1] = 0xbb;
    spec[4] = 0x20; spec[5] = 0x81;
    spec[6] = 2;
    spec[8] = (samples & 255) as u8; spec[9] = (samples >> 8) as u8;
    let id = SDL_OpenAudioDevice(0,0,spec[0],0,0);
    if id != 0 { SDL_PauseAudioDevice(id,0); }
    return id;
}

fn paste_text(bytes: u8[>..]&) {
    if SDL_HasClipboardText() == 0 { send_word(WINDOW_CLIPBOARD_FAILED); return; }
    let text = SDL_GetClipboardText();
    if text == 0 { send_word(WINDOW_CLIPBOARD_FAILED); return; }
    let n = min(SDL_strlen(text),WINDOW_CLIPBOARD_BYTES as u64);
    bytes.resize(n as i64,0);
    if n > 0 { let _ = SDL_memcpy(bytes[0],text,n); }
    SDL_free(text);
    send_word(n as u32);
    write_stdout(bytes);
    flush_stdout();
}

// Keep two pictures of audio plus device buffers queued. Estimate the
// picture interval in samples, but advance the mixer only by the actual
// queue deficit. Fast presentations often need no samples at all.
struct AudioDemand {
    last: i64 = 0,
    interval: i64 = WINDOW_SAMPLES,
}

fn request_audio(d: AudioDemand&, device: u32, samples: u32, hint: u32) -> u32 {
    if device == 0 { return 0; }
    let now = clock_ns();
    if d.last == 0 { if hint > 0 { d.interval = hint as i64; } }
    else {
        let span = min(250000000,now-d.last)*48/1000000;
        // Allow for a slower display than the requested game rate.
        // Shrink gradually so alternating short and long ticks stay smooth.
        d.interval = max(hint as i64,max(span,(d.interval*7+span+4)/8));
    }
    d.last = now;
    let goal = min(65535,2*max(128,d.interval)+2*(samples as i64));
    let queued = (SDL_GetQueuedAudioSize(device) as i64)/8;
    return max(0,goal-queued) as u32;
}

fn renderer_flags() -> u32 {
    var mode: u8[>..] = [];
    if !env("PEN_PRESENT_MODE",mode) || mode[..] == "auto-vsync" ||
        mode[..] == "fifo" || mode[..] == "fifo-relaxed" { return 4; } // SDL_RENDERER_PRESENTVSYNC
    if mode[..] == "auto-no-vsync" || mode[..] == "immediate" || mode[..] == "mailbox" { return 0; }
    write_stderr(str("invalid PEN_PRESENT_MODE ",mode,"\n"));
    exit(2);
    return 0;
}

const WIN_EV_SETUP: i64 = 1;
const WIN_EV_GPU: i64 = 2;
const WIN_EV_GPU_LOCAL: i64 = 3;
const WIN_EV_SHOW: i64 = 4;
const WIN_EV_SHOW_LOCAL: i64 = 5;
const WIN_EV_CLOSE: i64 = 6;
const WIN_EV_NEEDS_SDL: i64 = 7;

fn window_loop<Render>() {
    window_run(false) { action,bytes,surf,picture =>
        if action == WIN_EV_GPU || action == WIN_EV_GPU_LOCAL {
            Render(bytes,surf.texture,surf.w,surf.h,action == WIN_EV_GPU_LOCAL)
        } else { false }
    };
}

fn window_run<OnEvent>(defer_renderer: bool) {
    let flags = renderer_flags();
    var bytes: u8[>..] = [];
    if !read_exact(bytes,8) { exit(1); }
    var samples: u32 = 512;
    if integer(bytes,0) == 0 {
        samples = binary::u32le(bytes,4);
        if samples > 32768 || !read_exact(bytes,8) { exit(1); }
    }
    let w = integer(bytes,0);
    let h = integer(bytes,4);
    if w < 1 || h < 1 || w > 8192 || h > 8192 { exit(1); }
    // A software renderer may still try to accelerate the window framebuffer.
    // Avoid that extra GL context on X servers without GLX.
    var driver: u8[>..] = [];
    if env("SDL_RENDER_DRIVER",driver) && driver[..] == "software" {
        var hint: u8[>..] = [];
        hint.append("SDL_FRAMEBUFFER_ACCELERATION");
        hint.push(0);
        let off: u8[2] = ['0',0];
        let _ = SDL_SetHint(hint[0],off[0]);
    }
    if SDL_Init(32) != 0 { device_error("SDL_Init"); }
    let _ = SDL_InitSubSystem(0x2000);
    let title: u8[4] = ['P','e','n',0];
    let window = SDL_CreateWindow(title[0],0x2fff0000,0x2fff0000,w,h,if WINDOW_ACCESS { 40 } else { 32 });
    if window == 0 { device_error("SDL_CreateWindow"); }
    var surf = WindowSurface { window: window, flags: flags, w: w, h: h };
    if !defer_renderer { ensure_sdl_surface(surf); }
    var picture: u8[>..] = [];
    let _ = OnEvent(WIN_EV_SETUP,bytes,surf,picture);
    var adapter = WindowAccess {};
    var tree = AccessTree {};
    const if WINDOW_ACCESS {
        var wm:u8[72] = [0;72];
        access_version(wm[0]);
        if SDL_GetWindowWMInfo(window,wm[0]) != 0 { kit_open(adapter,binary::u32le(wm,4),binary::u64le(wm,8)); }
        SDL_ShowWindow(window);
    }
    SDL_StartTextInput();
    var opus = OpusDevice {};
    let audio_id: u32 = if samples > 0 { open_audio(samples) } else { 0 };
    if samples > 0 && audio_id == 0 { write_stderr("SDL2 audio device unavailable\n"); }
    var steam = SteamDevice {};
    var workshop = Workshop {};
    steam_init(steam,workshop);
    var controllers = Controllers {};
    var touches = TouchState {};
    var mouse = MouseState {};
    var ime = InputMethod { window: window, renderer: surf.renderer, w: w, h: h };
    var uploaded = false;
    var demand = AudioDemand {};
    var finished = false;
    while read_exact(bytes,4) {
        let header = binary::u32le(bytes,0);
        let kind = header & 65535;
        if kind == 0 { finished = true; break; }
        if kind == WINDOW_POLL {
            ime.renderer = surf.renderer;
            let requested = request_audio(demand,audio_id,samples,header>>16);
            if !poll_input(surf.w,surf.h,controllers,mouse,touches,ime,steam,workshop,requested,adapter,tree) { send_word(WINDOW_CLOSE); }
        } else if kind == WINDOW_RESIZE {
            if !read_exact(bytes,8) { break; }
            let width = integer(bytes,0);
            let height = integer(bytes,4);
            if width < 1 || height < 1 || width > 8192 || height > 8192 { break; }
            if surf.renderer != 0 {
                let texture = SDL_CreateTexture(surf.renderer,0x16762004,1,width,height);
                if texture == 0 { device_error("SDL_CreateTexture"); }
                if SDL_RenderSetLogicalSize(surf.renderer,width,height) != 0 { device_error("SDL_RenderSetLogicalSize"); }
                SDL_DestroyTexture(surf.texture);
                surf.texture = texture;
            }
            surf.w = width;
            surf.h = height;
            ime.w = width;
            ime.h = height;
            uploaded = false;
            locate_field(ime);
        } else if kind == WINDOW_ACCESS_TREE {
            if adapter.adapter == 0 || !read_exact(bytes,4) { break; }
            let size = binary::u32le(bytes,0);
            if size > 67108864 || !read_exact(bytes,size as i64) { break; }
            tree.items.clear(); tree.strings.clear(); tree.slots.clear(); tree.focus = 1;
            if !access_snapshot(tree,bytes) { break; }
            kit_present(adapter,tree,window);
        } else if kind == WINDOW_CURSOR {
            if !read_exact(bytes,4) { break; }
            let _ = SDL_ShowCursor(if binary::u32le(bytes,0) != 0 { 1 } else { 0 });
        } else if kind == WINDOW_DISPLAY_QUERY || kind == WINDOW_DISPLAY_APPLY {
            if !display_request(window,ime.fullscreen,kind,bytes) { break; }
            if kind == WINDOW_DISPLAY_APPLY { locate_field(ime); }
        } else if kind == WINDOW_TEXT_FIELD {
            if !read_exact(bytes,20) { break; }
            ime.renderer = surf.renderer;
            ime.field = TextField { active: binary::u32le(bytes,0) != 0,
                x: binary::f32_of_bits(binary::u32le(bytes,4)), y: binary::f32_of_bits(binary::u32le(bytes,8)),
                width: binary::f32_of_bits(binary::u32le(bytes,12)), height: binary::f32_of_bits(binary::u32le(bytes,16)) };
            locate_field(ime);
        } else if kind == WINDOW_RUMBLE {
            if !read_exact(bytes,12) { break; }
            let slot = binary::u32le(bytes,0) as i64;
            if slot < MAX_GAMEPADS && controllers.pads.slots[slot].connected {
                let _ = SDL_GameControllerRumble(controllers.pads.keys[slot],binary::u16le(bytes,4),
                                                 binary::u16le(bytes,6),binary::u32le(bytes,8));
            }
        } else if kind == WINDOW_AUDIO {
            send_word(if audio_id != 0 { samples } else { 0 });
        } else if kind == WINDOW_WORKSHOP_POLL {
            workshop_replies(workshop);
        } else if kind == WINDOW_STEAM_BIND {
            if !steam_bind(steam.input,bytes) { break; }
        } else if kind == WINDOW_STEAM {
            if !steam_request(steam,workshop,bytes) { break; }
        } else if kind == WINDOW_URL {
            if !read_exact(bytes,4) { break; }
            let n = binary::u32le(bytes,0) as i64;
            if n > WINDOW_URL_BYTES || !read_exact(bytes,n) { break; }
            bytes.push(0);
            send_word(if SDL_OpenURL(bytes[0]) == 0 { 1 } else { 0 });
        } else if kind == WINDOW_COPY {
            if !read_exact(bytes,4) { break; }
            let n = binary::u32le(bytes,0) as i64;
            if n > WINDOW_CLIPBOARD_BYTES || !read_exact(bytes,n) { break; }
            bytes.push(0);
            send_word(if SDL_SetClipboardText(bytes[0]) == 0 { 0 } else { WINDOW_CLIPBOARD_FAILED });
        } else if kind == WINDOW_PASTE {
            paste_text(bytes);
        } else if kind == WINDOW_OPUS || kind == WINDOW_OPUS_READ || kind == WINDOW_OPUS_RESET {
            if !opus_request(opus,kind,bytes) { break; }
        } else if kind == WINDOW_GPU || kind == WINDOW_GPU_LOCAL {
            let local = kind == WINDOW_GPU_LOCAL;
            if local && surf.renderer == 0 && OnEvent(WIN_EV_NEEDS_SDL,bytes,surf,picture) {
                ensure_sdl_surface(surf);
            }
            let ev = if local { WIN_EV_GPU_LOCAL } else { WIN_EV_GPU };
            if !OnEvent(ev,bytes,surf,picture) { break; }
            if local { uploaded = true; }
        } else if kind == WINDOW_SHOW || kind == WINDOW_SHOW_LOCAL {
            let local = kind == WINDOW_SHOW_LOCAL;
            if !local {
                if !read_exact(picture,(surf.w as i64)*surf.h*4) { break; }
            } else if !uploaded { break; }
            uploaded = false;
            let frames = (header>>16) as i64;
            if frames > 0 {
                if audio_id == 0 || !read_exact(bytes,frames*8) { break; }
                if SDL_QueueAudio(audio_id,bytes[0],bytes.len as u32) != 0 { device_error("SDL_QueueAudio"); }
            }
            let ev = if local { WIN_EV_SHOW_LOCAL } else { WIN_EV_SHOW };
            if !OnEvent(ev,bytes,surf,picture) {
                ensure_sdl_surface(surf);
                if !local {
                    if SDL_UpdateTexture(surf.texture,0,picture[0],surf.w*4) != 0 { device_error("SDL_UpdateTexture"); }
                }
                if SDL_RenderClear(surf.renderer) != 0 { device_error("SDL_RenderClear"); }
                if SDL_RenderCopy(surf.renderer,surf.texture,0,0) != 0 { device_error("SDL_RenderCopy"); }
                SDL_RenderPresent(surf.renderer);
            }
            picture.clear();
        } else { break; }
    }
    kit_close(adapter);
    let _ = OnEvent(WIN_EV_CLOSE,bytes,surf,picture);
    for controller in controllers.handles {
        if controller != 0 { SDL_GameControllerClose(controller); }
    }
    steam_shutdown(steam,workshop);
    close_tracks(opus);
    if audio_id != 0 { SDL_CloseAudioDevice(audio_id); }
    if surf.texture != 0 { SDL_DestroyTexture(surf.texture); }
    if surf.renderer != 0 { SDL_DestroyRenderer(surf.renderer); }
    SDL_DestroyWindow(window);
    SDL_Quit();
    if !finished { exit(1); }
}
