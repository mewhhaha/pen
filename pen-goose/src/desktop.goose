// Device exchange over the player's standard streams. A poll always
// precedes a tick, even when the previous picture was rejected.
import std;
import os;
import binary;
import commands;
import protocol;
import window_wire;
import mixer;
import gpu_scene;

fn desktop_run(opts: const RunOpts&) -> i64 {
    send_word(opts.width as u32);
    send_word(opts.height as u32);
    var mix = Mixer {};
    var bytes: u8[>..] = [];
    var failed = false;
    let status = run_game(opts) { kind, events, rgba, catalog, packet, layout, assets, graphics, renderer, store, retained =>
        var running = true;
        if kind == WINDOW_GPU {
            running = gpu_present(graphics,renderer,assets,store,packet,layout,retained,opts.width,opts.height,rgba);
        } else if kind == WINDOW_SHOW || kind == WINDOW_PAUSED {
            if kind == WINDOW_PAUSED {
                bytes.clear();
                bytes.resize(WINDOW_SAMPLES*8,0);
            } else { mix_frame(mix,assets,catalog,packet,layout,bytes); }
            send_word(WINDOW_SHOW);
            write_stdout(rgba);
            write_stdout(bytes);
            flush_stdout();
        } else {
            send_word(WINDOW_POLL);
            if !read_exact(bytes,4) { failed = true; }
            else {
                let n = binary::u32le(bytes,0);
                if n == WINDOW_CLOSE { running = false; }
                else if n > WINDOW_EVENTS || !read_exact(bytes,(n as i64)*20) { failed = true; }
                else {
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
