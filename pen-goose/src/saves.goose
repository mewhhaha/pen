// Player saves use GDEVSAVE v2. Explicit script snapshots stay at v1.
import std;
import binary;
import os;
import assets;
import guest;
import ink_saved;
import ink_restore;
import protocol;
import retained_scene;
import wasm_dec;
import math_ext;
import packets;
import recording;
import sha256;
import wasm_vm;

fn read_saved(path: const u8[:], schema: i64, state: f32[>..]&) -> bool {
    var bytes: u8[>..] = [];
    if !file_exists(path) { return false; }
    if read_file(path, bytes) {
        var err: u8[>..] = [];
        let saved, ok = decode_save_file(bytes, state, err);
        if ok && saved == schema { return true; }
    }
    write_stderr("warning: unreadable or incompatible save "); write_stderr(path); write_stderr("\n");
    state.clear();
    return false;
}

fn backup_path(path: const u8[:], index: i64, out: u8[>..]&) {
    let dir = path_dir(path);
    let stem = path_stem(path);
    path_join(dir, "backups/", out);
    format(out, stem, ".", index, if stem == "main" { ".scene" } else { ".bin" });
}

fn keep_backup(path: const u8[:], bytes: const u8[:]) -> bool {
    var from: u8[>..] = [];
    var dest: u8[>..] = [];
    backup_path(path, 1, dest);
    if !ensure_directory(path_dir(dest)) { return false; }
    for i in 4 {
        backup_path(path, 4-i, from);
        backup_path(path, 5-i, dest);
        if file_exists(from) && !rename_file(from, dest) { return false; }
    }
    backup_path(path, 1, dest);
    return write_file_atomic(dest, bytes);
}

fn write_kept(path: const u8[:], schema: i64, state: const f32[:]) -> bool {
    if state.len > MAX_STATE_FLOATS || !ensure_directory(path_dir(path)) { return false; }
    for v in state { if !is_finite_f32(v) { return false; } }
    var old: u8[>..] = [];
    let exists = file_exists(path);
    var inherited: i64 = 0;
    if exists {
        if !read_file(path, old) { return false; }
        // Preserve a version written by another device before replacing it.
        var latest: u8[>..] = [];
        var previous: u8[>..] = [];
        backup_path(path, 1, latest);
        if !read_file(latest, previous) || previous[..] != old[..] {
            if !keep_backup(path, old) { return false; }
        }
        var values: f32[>..] = [];
        var err: u8[>..] = [];
        let _, ok = decode_save_file(old, values, err);
        if ok && mem_r32(old, 8) == 2 {
            inherited = mem_r32(old, 28) as i64;
            if inherited > 7 { inherited = 7; }
        }
    }

    var out: u8[>..] = [];
    out.append("GDEVSAVE");
    rec_put_u32(out, 2);
    rec_put_u32(out, schema as! u32);
    rec_put_u32(out, state.len as! u32);
    out.resize(28, 0);
    mem_w64(out, 20, (time_ns() / 1000000) as! u64);
    if exists {
        rec_put_u32(out, (1 + inherited) as! u32);
        var hash = fnv1a_init();
        for b in old { hash = (hash ^ (b as u64)) * 0x0100000001b3; }
        out.resize(40, 0);
        mem_w64(out, 32, hash);
        if inherited > 0 { out.append(old[32..32+inherited*8]); }
    } else { rec_put_u32(out, 0); }
    for v in state { rec_put_u32(out, binary::bits_of_f32(v)); }
    return write_file_atomic(path, out) && keep_backup(path, out);
}

fn restart_program(sess: PenSession&, m: const WasmModule&, vm: WasmVm&) -> bool {
    let schema = sess.schema;
    if !session_stop(sess,m,vm) || !session_open(sess,m,vm) { return false; }
    if sess.schema != schema { sess.err.append("state schema changed on restart"); return false; }
    return true;
}

// The caller starts with a fresh instance. Give the guest first refusal,
// then retry at most once if it reported a reset we can migrate.
fn restore_fresh(adapter: const StateAdapter&, sess: PenSession&, m: const WasmModule&, vm: WasmVm&,
                 state: const f32[:]) -> bool {
    if !adapter.valid { sess.err.append("invalid saved.json"); return false; }
    var answer: f32[>..] = [];
    if !session_request(sess,m,vm,OP_RESTORE,state,answer) { return false; }
    session_accept(sess);
    var before: SectionResult[>..] = [];
    if !read_outcomes(adapter,answer,before) { return true; }
    var converted: f32[>..] = [];
    var keys: i64[>..] = [];
    if !migrate_resets(adapter,state,before,converted,keys,sess.err) { return false; }
    var after: SectionResult[>..] = [];
    if keys.len == 0 { describe_restore(before,after,keys); return true; }
    if !restart_program(sess,m,vm) || !session_request(sess,m,vm,OP_RESTORE,converted,answer) { return false; }
    session_accept(sess);
    if read_outcomes(adapter,answer,after) { describe_restore(after,before,keys); }
    return true;
}

fn restore_game(adapter: const StateAdapter&, sess: PenSession&, m: const WasmModule&, vm: WasmVm&,
                state: const f32[:]) -> bool {
    return adapter.valid && restart_program(sess,m,vm) && restore_fresh(adapter,sess,m,vm,state);
}

fn load_scene_state(adapter: const StateAdapter&, sess: PenSession&, m: const WasmModule&, vm: WasmVm&,
                    state: const f32[:]) -> bool {
    if !adapter.valid { sess.err.append("invalid saved.json"); return false; }
    var answer: f32[>..] = [];
    if !session_request(sess,m,vm,OP_LOAD_SCENE,state,answer) { return false; }
    session_accept(sess);
    describe_scene(adapter,answer);
    return true;
}

// Apply accepted live requests in Pen order. Embed each successful load
// in the recording so replay can proceed without accessing player files.
fn player_requests(
    adapter: const StateAdapter&, retained: RetainedScene&, sess: PenSession&, m: const WasmModule&, vm: WasmVm&, history: RecordingData&,
    lay: const PacketLayout&, quicksave: const u8[:], edited: const u8[:], bundled: const u8[:],
) -> bool, bool {
    var loaded = false;
    for pass in 2 {
        let scene = pass == 0;
        if scene && !sess.has_scenes { continue; }
        let dest = if scene { edited } else { quicksave };
        let save = if scene { lay.scene_save_requested } else { lay.save_requested };
        let load = if scene { lay.scene_load_requested } else { lay.load_requested };
        var state: f32[>..] = [];
        if save {
            let op = if scene { OP_SCENE } else { OP_SNAPSHOT };
            var empty: f32[>..] = [];
            if !session_request(sess, m, vm, op, empty, state) {
                write_stderr("error: save request failed\n"); return false, loaded;
            }
            session_accept(sess);
            if !write_kept(dest, sess.schema, state) {
                write_stderr("error: could not keep save "); write_stderr(dest); write_stderr("\n");
                return false, loaded;
            }
        }
        if !load { continue; }
        let path = if scene && !file_exists(dest) { bundled } else { dest };
        if !read_saved(path, sess.schema, state) { continue; }
        if scene {
            if !load_scene_state(adapter,sess,m,vm,state) {
                write_stderr("error: scene load failed\n"); return false, loaded;
            }
            rec_push_load(history, state, 1);
        } else {
            if !restore_game(adapter,sess,m,vm,state) {
                write_stderr("error: quicksave load failed\n"); return false, loaded;
            }
            retained.started = false;
            rec_push_save(history, state);
        }
        loaded = true;
    }
    return true, loaded;
}
