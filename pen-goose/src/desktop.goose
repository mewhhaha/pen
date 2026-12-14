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

fn desktop_run(opts: const RunOpts&) -> i64 {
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
    var mix = Mixer {};
    var offline = Mixer {};
    var field = TextField {};
    var capture = Movie {};
    var bytes: u8[>..] = [];
    // The device sees the first poll before it can measure an interval.
    // Include the length of a fixed tick so a slow run starts with enough audio.
    var poll = WINDOW_POLL;
    if opts.steady_fps || opts.movie_dir.len > 0 {
        let span = 48000.0/opts.fps+0.5;
        let hint: u32 = if span >= 32767.0 { 32767 } else { span as! u32 };
        poll |= hint<<16;
    }
    var requested: u32 = 0;
    var failed = false;
    let status = run_game(opts,mix.monitor) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_MOVIE {
            running = movie_frame(capture,offline,opts.movie_dir,opts.width,opts.height,opts.fps,opts.mute,
                                  true,rgba,assets,catalog,packet,layout);
        } else if kind == WINDOW_GPU {
            running = gpu_present(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height,rgba);
        } else if kind == WINDOW_SHOW || kind == WINDOW_PAUSED {
            if opts.mute || kind == WINDOW_PAUSED {
                bytes.clear();
                bytes.resize((requested as i64)*8,0);
            } else {
                mix_schedule(mix,assets,catalog,packet,layout) { raw,start,dst => false };
                mix_samples(mix,requested as i64,bytes) { raw,start,dst => false };
            }
            if kind == WINDOW_SHOW {
                let next_field = focused_field(packet,layout);
                if next_field.active != field.active || next_field.x != field.x || next_field.y != field.y ||
                   next_field.width != field.width || next_field.height != field.height {
                    field = next_field;
                    send_word(WINDOW_TEXT_FIELD);
                    send_word(if field.active { 1 } else { 0 });
                    send_word(binary::bits_of_f32(field.x));
                    send_word(binary::bits_of_f32(field.y));
                    send_word(binary::bits_of_f32(field.width));
                    send_word(binary::bits_of_f32(field.height));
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
            if graphics.local_picture { send_word(WINDOW_SHOW_LOCAL | (requested<<16)); }
            else { send_word(WINDOW_SHOW | (requested<<16)); write_stdout(rgba); }
            requested = 0;
            write_stdout(bytes);
            flush_stdout();
        } else {
            send_word(poll);
            if !read_exact(bytes,4) { failed = true; }
            else {
                let header = binary::u32le(bytes,0);
                let n = header & 65535;
                if header == WINDOW_CLOSE { running = false; }
                else if n > WINDOW_EVENTS || !read_exact(bytes,(n as i64)*20) { failed = true; }
                else {
                    requested = header>>16;
                    for i in n as i64 {
                        let j = i*20;
                        events.push(EventRecord {
                            binary::f32_of_bits(binary::u32le(bytes,j)),
                            binary::f32_of_bits(binary::u32le(bytes,j+4)),
                            binary::f32_of_bits(binary::u32le(bytes,j+8)),
                            binary::f32_of_bits(binary::u32le(bytes,j+12)),
                            binary::f32_of_bits(binary::u32le(bytes,j+16)),
                        });
                    }
                }
            }
        }
        running && !failed
    };
    if failed { write_stderr("lost desktop device connection\n"); return 1; }
    send_word(0);
    return status;
}
