// Linux device process. Goose's native FFI supplies SDL2. The AOT player
// owns the guest VM, software renderer, audio mixing and all file access.
import std;
import os;
import binary;
import packets;
import protocol;
import devices;
import window_wire;
import window_keys;

extern "libSDL2-2.0.so.0" {
    fn SDL_Init(flags: u32) -> i32;
    fn SDL_InitSubSystem(flags: u32) -> i32;
    fn SDL_Quit();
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
    fn SDL_StartTextInput();
    fn SDL_PollEvent(event: u8&) -> i32;
    fn SDL_GameControllerOpen(index: i32) -> u64;
    fn SDL_GameControllerGetAttached(controller: u64) -> i32;
    fn SDL_GameControllerGetButton(controller: u64, index: i32) -> u8;
    fn SDL_GameControllerGetAxis(controller: u64, index: i32) -> i16;
    fn SDL_GameControllerClose(controller: u64);
    fn SDL_OpenAudioDevice(name: u64, capture: i32, spec: const u8&, obtained: u64, changes: i32) -> u32;
    fn SDL_PauseAudioDevice(device: u32, pause_on: i32);
    fn SDL_GetQueuedAudioSize(device: u32) -> u32;
    fn SDL_QueueAudio(device: u32, data: const u8&, len: u32) -> i32;
    fn SDL_CloseAudioDevice(device: u32);
}

// Decode from the supplied bytes only. No path or file handle leaves the AOT host.
extern "libopusfile.so.0" {
    fn op_open_memory(data: const u8&, len: u64, err: u64) -> u64;
    fn op_pcm_total(file: u64, link: i32) -> i64;
    fn op_read_float_stereo(file: u64, pcm: f32&, size: i32) -> i32;
    fn op_free(file: u64);
}

fn decode_opus(data: const u8[:]) {
    let file = op_open_memory(data[0],data.len as u64,0);
    if file == 0 { send_word(0); return; }
    let frames = op_pcm_total(file,-1);
    var samples: f32[>..] = [];
    if frames > 0 && frames <= MAX_OPUS_FRAMES {
        samples.resize(frames*2,0.0);
        var pos: i64 = 0;
        while pos < frames {
            let n = op_read_float_stereo(file,samples[pos*2],((frames-pos)*2) as i32);
            if n <= 0 { samples.clear(); break; }
            pos += n;
        }
    }
    op_free(file);
    send_word((samples.len/2) as u32);
    if samples.len > 0 { write_stdout(bytes_of(samples[..])); flush_stdout(); }
}

fn device_error() {
    write_stderr("SDL2 window or presentation failed\n");
    exit(1);
}

fn integer(data: const u8[:], at: i64) -> i32 { binary::u32le(data,at) as! i32 }

fn read_pad(controller: u64&, state: ScriptPad&, events: EventRecord[>..]&) {
    if controller == 0 { return; }
    if SDL_GameControllerGetAttached(controller) == 0 {
        pad_update(state,EV_GAMEPAD_DISCONNECTED,0,0.0,events);
        SDL_GameControllerClose(controller);
        controller = 0;
        return;
    }
    let buttons: i32[17] = [0,1,2,3,9,10,-1,-1,4,6,7,8,11,12,13,14,5];
    for button,i in buttons {
        let value = if button < 0 { SDL_GameControllerGetAxis(controller,(i-2) as i32) / 32767.0 }
                    else { SDL_GameControllerGetButton(controller,button) as f64 };
        pad_update(state,EV_GAMEPAD_BUTTON,i,value as! f32,events);
    }
    for i in 4 {
        let value = SDL_GameControllerGetAxis(controller,i as i32);
        let norm = if value < 0 { 32768.0 } else { 32767.0 };
        pad_update(state,EV_GAMEPAD_AXIS,i,(value / norm) as! f32,events);
    }
}

fn poll_input(w: i32, h: i32, controller: u64&, state: ScriptPad&, touches: TouchState&) -> bool {
    // SDL_Event is a 56-byte union. Read each member at its SDL2 offset.
    var raw: u8[64] = [0; 64];
    var events: EventRecord[>..] = [];
    while events.len < WINDOW_EVENTS-128 && SDL_PollEvent(raw[0]) != 0 {
        let kind = integer(raw,0);
        if kind == 0x100 || (kind == 0x200 && raw[12] == 14) { return false; }
        if kind == 0x200 && raw[12] == 13 {
            events.push(ev_make(EV_FOCUS_LOST,0.0,0.0,0.0,0.0));
        } else if (kind == 0x300 || kind == 0x301) && raw[13] == 0 {
            let code = button_code(integer(raw,16),integer(raw,20));
            if code > 0.0 {
                let tag = if kind == 0x300 { EV_KEY_DOWN } else { EV_KEY_UP };
                events.push(ev_make(tag,code,0.0,0.0,0.0));
            }
        } else if kind == 0x303 || kind == 0x302 {
            var end: i64 = 12;
            while end < 44 && raw[end] != 0 { end += 1; }
            let composing = kind == 0x302;
            let start = events.len;
            if composing { events.push(ev_make(EV_COMPOSITION,0.0,integer(raw,44) as f32,0.0,0.0)); }
            each_utf8(raw[12..end]) {
                events.push(ev_make(EV_TEXT_INPUT,it as f32,if composing { 1.0 } else { 0.0 },0.0,0.0));
            }
            if composing { events[start].b = (events.len-start-1) as f32; }
        } else if kind >= 0x400 && kind <= 0x403 && integer(raw,12) != -1 {
            let x = integer(raw,20) as f32;
            let y = integer(raw,24) as f32;
            if kind == 0x400 {
                events.push(ev_make(EV_POINTER_MOVE,0.0,x,y,0.0));
                events.push(ev_make(EV_MOUSE_MOTION,0.0,integer(raw,28) as f32,integer(raw,32) as f32,0.0));
            } else if kind == 0x403 {
                let amount = if integer(raw,24) == 1 { -x } else { x };
                events.push(ev_make(EV_WHEEL,0.0,integer(raw,36) as f32,integer(raw,40) as f32,amount));
            } else if raw[16] != 0 {
                let tag = if kind == 0x401 { EV_POINTER_DOWN } else { EV_POINTER_UP };
                events.push(ev_make(tag,(raw[16]-1) as f32,x,y,0.0));
            }
        } else if kind == 0x653 && controller == 0 {
            controller = SDL_GameControllerOpen(integer(raw,8));
        } else if kind >= 0x700 && kind <= 0x702 {
            let x = binary::f32_of_bits(binary::u32le(raw,24));
            let y = binary::f32_of_bits(binary::u32le(raw,28));
            touch_update(touches,binary::u64le(raw,16),kind == 0x701,x*w,y*h,events);
        }
    }
    read_pad(controller,state,events);
    var out: u8[>..] = [];
    binary::write_u32le(out,events.len as u32);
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

fn open_audio() -> u32 {
    if SDL_InitSubSystem(16) != 0 { return 0; }
    // SDL_AudioSpec on Linux, 48 kHz stereo float, queue mode.
    var spec: u8[32] = [0; 32];
    spec[0] = 0x80; spec[1] = 0xbb;
    spec[4] = 0x20; spec[5] = 0x81;
    spec[6] = 2; spec[9] = 2;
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

fn window_loop<Render>() {
    var bytes: u8[>..] = [];
    if !read_exact(bytes,8) { exit(1); }
    let w = integer(bytes,0);
    let h = integer(bytes,4);
    if w < 1 || h < 1 || w > 8192 || h > 8192 { exit(1); }
    if SDL_Init(32) != 0 { device_error(); }
    let _ = SDL_InitSubSystem(0x2000);
    let title: u8[4] = ['P','e','n',0];
    let window = SDL_CreateWindow(title[0],0x2fff0000,0x2fff0000,w,h,32);
    if window == 0 { device_error(); }
    let renderer = SDL_CreateRenderer(window,-1,0);
    if renderer == 0 || SDL_RenderSetLogicalSize(renderer,w,h) != 0 { device_error(); }
    let texture = SDL_CreateTexture(renderer,0x16762004,1,w,h);
    if texture == 0 { device_error(); }
    SDL_StartTextInput();
    let audio_id = open_audio();
    if audio_id == 0 { write_stderr("SDL2 audio device unavailable\n"); }
    var controller: u64 = 0;
    var state = ScriptPad {};
    var touches = TouchState {};
    var target = clock_ns();
    var finished = false;
    while read_exact(bytes,4) {
        let kind = binary::u32le(bytes,0);
        if kind == 0 { finished = true; break; }
        if kind == WINDOW_POLL {
            let now = clock_ns();
            if target > now { sleep_ms((target-now)/1000000); }
            if now > target+16666667 { target = now; }
            target += 16666667;
            if !poll_input(w,h,controller,state,touches) { send_word(WINDOW_CLOSE); }
        } else if kind == WINDOW_COPY {
            if !read_exact(bytes,4) { break; }
            let n = binary::u32le(bytes,0) as i64;
            if n > WINDOW_CLIPBOARD_BYTES || !read_exact(bytes,n) { break; }
            bytes.push(0);
            send_word(if SDL_SetClipboardText(bytes[0]) == 0 { 0 } else { WINDOW_CLIPBOARD_FAILED });
        } else if kind == WINDOW_PASTE {
            paste_text(bytes);
        } else if kind == WINDOW_OPUS {
            if !read_exact(bytes,4) { break; }
            let n = binary::u32le(bytes,0) as i64;
            if n <= 0 || n > MAX_OPUS_BYTES || !read_exact(bytes,n) { break; }
            decode_opus(bytes);
        } else if kind == WINDOW_GPU {
            if !Render(bytes) { break; }
        } else if kind == WINDOW_SHOW {
            if !read_exact(bytes,(w as i64)*h*4) { break; }
            if SDL_UpdateTexture(texture,0,bytes[0],w*4) != 0 || SDL_RenderClear(renderer) != 0 ||
               SDL_RenderCopy(renderer,texture,0,0) != 0 { device_error(); }
            SDL_RenderPresent(renderer);
            if !read_exact(bytes,WINDOW_SAMPLES*8) { break; }
            if audio_id != 0 && SDL_GetQueuedAudioSize(audio_id) < WINDOW_SAMPLES*32 {
                if SDL_QueueAudio(audio_id,bytes[0],bytes.len as u32) != 0 { device_error(); }
            }
        } else { break; }
    }
    if controller != 0 { SDL_GameControllerClose(controller); }
    if audio_id != 0 { SDL_CloseAudioDevice(audio_id); }
    SDL_DestroyTexture(texture);
    SDL_DestroyRenderer(renderer);
    SDL_DestroyWindow(window);
    SDL_Quit();
    if !finished { exit(1); }
}
