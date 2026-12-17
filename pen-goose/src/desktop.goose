// Device exchange over the player's standard streams. A poll always
// precedes a tick, even when the previous picture was rejected.
import std;
import os;
import binary;
import commands;
import devices;
import protocol;
import window_wire;
import mixer;
import movie;
import gpu_scene;
import gpu;
import asset_data;
import retained_scene;

fn start_window(opts: const RunOpts&) -> i64 {
    var samples = opts.audio_buffer;
    var setting: u8[>..] = [];
    if samples == 0 && !opts.mute && env("PEN_AUDIO_BUFFER",setting) {
        let n,ok = parse_int(setting);
        if !ok || n <= 0 { write_stderr("invalid PEN_AUDIO_BUFFER\n"); return 2; }
        samples = n;
    }
    // A zero width introduces audio configuration before the viewport.
    // SDL2 uses a power of two in its 16-bit samples field.
    if samples > 0 || opts.mute {
        var request: i64 = 64;
        while request < samples && request < 32768 { request *= 2; }
        send_word(0);
        send_word(if opts.mute { 0 } else { request as u32 });
    }
    send_word(opts.width as u32);
    send_word(opts.height as u32);
    return 0;
}

root struct WindowIO {
    width: i64 = 0, height: i64 = 0,
    poll: u32 = WINDOW_POLL,
    requested: u32 = 0,
    field: TextField = TextField {},
    bytes: u8[>..] = [],
    failed: bool = false,
}

fn window_poll(io: WindowIO&, events: EventRecord[>..]&) -> bool {
    send_word(io.poll);
    if !read_exact(io.bytes,4) { io.failed = true; return false; }
    let header = binary::u32le(io.bytes,0);
    if header == WINDOW_CLOSE { return false; }
    let count = header & 65535;
    if count > WINDOW_EVENTS || !read_exact(io.bytes,(count as i64)*20) {
        io.failed = true;
        return false;
    }
    io.requested = header>>16;
    for i in count as i64 {
        let j = i*20;
        events.push(EventRecord {
            binary::f32_of_bits(binary::u32le(io.bytes,j)),
            binary::f32_of_bits(binary::u32le(io.bytes,j+4)),
            binary::f32_of_bits(binary::u32le(io.bytes,j+8)),
            binary::f32_of_bits(binary::u32le(io.bytes,j+12)),
            binary::f32_of_bits(binary::u32le(io.bytes,j+16)),
        });
    }
    return true;
}

fn window_show(io: WindowIO&, mix: Mixer&, kind: u32, mute: bool, local_picture: bool,
               rgba: const u8[:], assets: const u8[:], catalog: const Catalog&,
               packet: const f32[:], layout: const PacketLayout&) {
    if mute || kind == WINDOW_PAUSED {
        io.bytes.clear();
        io.bytes.resize((io.requested as i64)*8,0);
    } else {
        mix_schedule(mix,assets,catalog,packet,layout) { raw,start,dst => false };
        mix_samples(mix,io.requested as i64,io.bytes) { raw,start,dst => false };
    }
    if kind == WINDOW_SHOW {
        let next_field = focused_field(packet,layout);
        if next_field.active != io.field.active || next_field.x != io.field.x || next_field.y != io.field.y ||
           next_field.width != io.field.width || next_field.height != io.field.height {
            io.field = next_field;
            send_word(WINDOW_TEXT_FIELD);
            send_word(if io.field.active { 1 } else { 0 });
            send_word(binary::bits_of_f32(io.field.x));
            send_word(binary::bits_of_f32(io.field.y));
            send_word(binary::bits_of_f32(io.field.width));
            send_word(binary::bits_of_f32(io.field.height));
        }
        each_haptic(packet,layout) { slot,low,high,ms =>
            let a = (low*65535.0+0.5) as! u32;
            let b = (high*65535.0+0.5) as! u32;
            send_word(WINDOW_RUMBLE);
            send_word(slot as u32);
            send_word(a | (b<<16));
            send_word((ms+0.5) as! u32);
        };
    }
    if local_picture { send_word(WINDOW_SHOW_LOCAL | (io.requested<<16)); }
    else { send_word(WINDOW_SHOW | (io.requested<<16)); write_stdout(rgba); }
    io.requested = 0;
    write_stdout(io.bytes);
    flush_stdout();
}

fn native_display(io: WindowIO&, opts: const RunOpts&, mix: Mixer&, offline: Mixer&, capture: Movie&,
                  kind: u32, events: EventRecord[>..]&, rgba: u8[>..]&, catalog: const Catalog&,
                  packet: const f32[:], layout: const PacketLayout&, assets: const u8[:],
                  graphics: GpuFrame&, renderer: GpuScene&, store: AssetStore&, retained: const RetainedScene&) -> bool {
    if kind == WINDOW_MOVIE {
        return movie_frame(capture,offline,opts.movie_dir,opts.width,opts.height,opts.fps,opts.mute,
                           !opts.headless || opts.gpu || opts.audio_pipe,rgba,assets,catalog,packet,layout);
    }
    if kind == WINDOW_RESIZE {
        io.width = graphics.width as i64;
        io.height = graphics.height as i64;
        send_word(WINDOW_RESIZE);
        send_word(graphics.width);
        send_word(graphics.height);
        return true;
    }
    if kind == WINDOW_GPU {
        return gpu_present(graphics,renderer,assets,store,catalog,packet,layout,retained,io.width,io.height,rgba);
    }
    if opts.headless { return true; }
    if kind == WINDOW_SHOW || kind == WINDOW_PAUSED {
        window_show(io,mix,kind,opts.mute,graphics.local_picture,rgba,assets,catalog,packet,layout);
        return true;
    }
    return window_poll(io,events);
}

// Keep one native session loop for the CLI, shipping player and visual tests.
// Only windowed play sends input polls and live presentation to SDL.
fn cmd_run(opts: const RunOpts&) -> i64 {
    return present_game(opts,null);
}

fn present_game(opts: const RunOpts&, view: Presentation?) -> i64 {
    if !opts.headless {
        let start = start_window(opts);
        if start != 0 { return start; }
    }
    var mix = Mixer {};
    var offline = Mixer {};
    var capture = Movie {};
    var io = WindowIO {width: opts.width, height: opts.height};
    // The device sees the first poll before it can measure an interval.
    // Include the length of a fixed tick so a slow run starts with enough audio.
    if opts.steady_fps || opts.movie_dir.len > 0 {
        let span = 48000.0/opts.fps+0.5;
        let hint: u32 = if span >= 32767.0 { 32767 } else { span as! u32 };
        io.poll |= hint<<16;
    }
    let status = run_game(opts,mix.monitor,view) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        native_display(io,opts,mix,offline,capture,kind,events,rgba,catalog,packet,layout,assets,
                       graphics,renderer,store,retained)
    };
    if io.failed { write_stderr("lost desktop device connection\n"); return 1; }
    if !opts.headless { send_word(0); }
    return status;
}
