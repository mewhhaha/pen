// Read the game only while it is suspended at a host exchange. The AOT
// worker and interpreter report the same copied values, never host addresses.
import std;
import os;
import binary;
import packets;
import protocol;
import session_state;
import reload;
import wasm_dec;
import aot_wire;
import window_wire;

fn probe_aot(s: PenSession&, m: const WasmModule&, globals: const WasmExport[:]) -> bool {
    if !s.alive { return false; }
    var query: u8[>..] = [];
    binary::write_u32le(query,AOT_PROBE);
    binary::write_u32le(query,globals.len as u32);
    for ex in globals {
        let name = mod_str(m,ex.name_span);
        binary::write_u32le(query,name.len as u32);
        query.append(name);
    }
    if !write_file(s.aot_pipe,query) || !read_exact(s.aot_bytes,4+globals.len*4) { return false; }
    let bytes = binary::u32le(s.aot_bytes,0);
    if bytes == AOT_FAILED { return false; }
    s.committed = bytes as i64;
    s.measured_at = s.callbacks;
    return true;
}

fn guest_memory(game: LiveGame&) -> i64 {
    if game.sess.aot_slot == 0 { return game.vm.mem.len; }
    var empty: WasmExport[>..] = [];
    if game.sess.measured_at != game.sess.callbacks && !probe_aot(game.sess,game.code,empty) { return -1; }
    return game.sess.committed;
}

fn memory_counter(reply: f32[>..]&, name: const u8[:], value: u64) {
    let at = reply.len;
    reply.push(0.0);
    utf8_to_codepoints(name,reply);
    reply[at] = (reply.len-at-1) as f32;
    reply.push((value>>24) as f32);
    reply.push((value&0xffffff) as f32);
    reply[2] += 1.0;
}

fn counter_export(m: const WasmModule&, ex: WasmExport) -> bool {
    if ex.kind != 3 || ex.index < 0 || ex.index >= m.globals.len { return false; }
    let name = mod_str(m,ex.name_span);
    if name.len < 6 || name[..6] != "squid:" { return false; }
    for c in m.constants { if mod_str(m,c) == name { return false; } }
    return true;
}

fn memory_answer(game: LiveGame&, peak: i64&, reply: f32[>..]&) -> bool {
    var globals: WasmExport[>..] = [];
    // Reserve room for committed and peak bytes and the three host counters.
    var room = MAX_SERVICE_DATA-65;
    for ex in game.code.exports {
        if !counter_export(game.code,ex) { continue; }
        room -= ex.name_span.len-6+3;
        if room < 0 { return false; }
        globals.push(ex);
    }
    // Like the Pen probe, start observing globals at the next callback.
    if game.sess.observed == 0 { game.sess.observed = game.sess.callbacks; }
    let ready = game.sess.callbacks > game.sess.observed;
    let aot = game.sess.aot_slot > 0;
    if ready && aot && globals.len > 0 && !probe_aot(game.sess,game.code,globals) { return false; }
    let bytes = guest_memory(game);
    if bytes < 0 { return false; }
    peak = max(bytes,peak);
    reply.push(bytes as f32);
    reply.push(peak as f32);
    for ex,i in globals {
        var value: u64 = 0;
        if ready {
            if aot { value = binary::u32le(game.sess.aot_bytes,4+4*i) as u64; }
            else {
                let t = game.code.globals[ex.index].val_type;
                if t == VT_I32 || t == VT_I64 { value = game.vm.globals_lo[ex.index]&0xffffffff; }
            }
        }
        memory_counter(reply,mod_str(game.code,ex.name_span)[6..],value);
    }
    memory_counter(reply,"calls to the host",game.sess.callbacks);
    memory_counter(reply,"calls into the guest",game.sess.calls);
    memory_counter(reply,"calls that failed",game.sess.failed_calls);
    return true;
}
