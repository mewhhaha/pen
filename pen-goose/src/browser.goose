// Goose web standard library bindings. The browser only supplies the
// canvas, events, audio device and virtual files to the shared player.
import std;
import os;
import commands;
import gfx;
import audio;
import vec;
import protocol;
import packets;
import assets;
import wasm_vm;
import text_util;

fn button_code(scan: i32, key: i32) -> f32 {
    if scan >= 58 && scan <= 69 { return (KEY_F1 + scan - 58) as f32; }
    if scan >= 73 && scan <= 82 {
        let codes: i64[10] = [KEY_INSERT,KEY_HOME,KEY_PAGE_UP,KEY_DELETE,KEY_END,
            KEY_PAGE_DOWN,KEY_ARROW_RIGHT,KEY_ARROW_LEFT,KEY_ARROW_DOWN,KEY_ARROW_UP];
        return codes[scan-73] as f32;
    }
    if scan >= 224 && scan <= 231 {
        let codes: i64[4] = [KEY_CONTROL,KEY_SHIFT,KEY_ALT,KEY_META];
        return codes[scan%4] as f32;
    }
    if scan == 40 || scan == 88 { return KEY_ENTER as f32; }
    if scan == 41 { return KEY_ESCAPE as f32; }
    if scan == 42 { return KEY_BACKSPACE as f32; }
    if scan == 43 { return KEY_TAB as f32; }
    if key >= 97 && key <= 122 { return (key-32) as f32; }
    if key > 0 && key <= 65535 { return key as f32; }
    return 0.0;
}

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

fn pcm_sound(raw: const u8[:]) -> audio::Sound {
    let none = audio::Sound { 0 };
    if raw.len < 12 || raw[..4] != "RIFF" || raw[8..12] != "WAVE" { return none; }
    var off: i64 = 12;
    var rate: i64 = 0;
    var channels: i64 = 0;
    while off+8 <= raw.len {
        let tag = raw[off..off+4];
        let n = mem_r32(raw,off+4) as i64;
        off += 8;
        if off+n > raw.len { return none; }
        if tag == "fmt " && n >= 16 {
            if mem_r16(raw,off) != 1 || mem_r16(raw,off+14) != 16 { return none; }
            channels = mem_r16(raw,off+2) as i64;
            rate = mem_r32(raw,off+4) as i64;
        }
        if tag == "data" && rate > 0 && (channels == 1 || channels == 2) && n%(2*channels) == 0 {
            var samples: f32[>..] = [];
            for i in n/2 {
                let sample = mem_r16(raw,off+2*i) as! i16;
                samples.push((sample as f32)/32768.0);
            }
            return audio::create_sound(samples,rate,channels);
        }
        off += n + n%2;
    }
    return none;
}

fn clip(id: i64, cat: const Catalog&, clips: audio::Sound[>..]&) -> audio::Sound {
    if id < 0 || id >= cat.sounds.len { return audio::Sound { 0 }; }
    if clips.len == 0 { clips.resize(cat.sounds.len,audio::Sound { 0 }); }
    if clips[id].id == 0 {
        clips[id] = audio::Sound { 0xffff_ffff_ffff_ffff };
        let path = catalog_str(cat,cat.sounds[id]);
        var raw: u8[>..] = [];
        if safe_relative(path) && ends_with(path,".wav") && read_file(str("game/assets/",path),raw) {
            let decoded = pcm_sound(raw);
            if decoded.id != 0 { clips[id] = decoded; }
        }
    }
    if clips[id].id == 0xffff_ffff_ffff_ffff { return audio::Sound { 0 }; }
    return clips[id];
}

fn play_sounds(cat: const Catalog&, clips: audio::Sound[>..]&, packet: const f32[:], lay: const PacketLayout&) {
    for i in lay.sounds_count {
        let at = lay.sounds_start + i*SOUND_FLOATS;
        let sound = clip(packet[at+LANE_SOUND_CLIP] as i64,cat,clips);
        if sound.id != 0 {
            let _ = audio::play(sound,packet[at+LANE_SOUND_GAIN],packet[at+LANE_SOUND_PAN],packet[at+LANE_SOUND_PITCH]);
        }
    }
}

fn main() {
    var opts = RunOpts {};
    opts.game_dir.append("game");
    opts.data_dir.append("data");
    opts.headless = false;
    opts.browser = true;
    opts.frames = 2147483647;
    if !gfx::open("Pen",opts.width,opts.height) { abort(gfx::error()); }
    gfx::text_input(true);
    let sound_on = audio::open();
    var clips: audio::Sound[>..] = [];
    let image = gfx::texture2d(opts.width,opts.height);
    let filter = gfx::sampler(gfx::NEAREST,gfx::CLAMP);
    let pipe = gfx::pipeline(embed_shader("web.vert"),embed_shader("web.frag"));
    if pipe.id == 0 { abort(gfx::error()); }
    let status = run_game(opts) { presenting, events, rgba, catalog, packet, layout =>
        var running = true;
        if presenting {
            if sound_on { play_sounds(catalog,clips,packet,layout); }
            if !gfx::update_texture(image,rgba) || !gfx::begin_screen(float4 {0.0,0.0,0.0,1.0}) { abort(gfx::error()); }
            gfx::bind(pipe);
            gfx::bind_texture(gfx::FRAGMENT,0,image,filter);
            gfx::draw(3);
            gfx::end_pass();
        } else { running = read_window(events); }
        running
    };
    if sound_on { audio::close(); }
    gfx::close();
    exit(status);
}
