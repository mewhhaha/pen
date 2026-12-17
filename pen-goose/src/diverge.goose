// Compare two independently loaded bundles at every recorded boundary.
// Inputs are shared read-only. Catalogs, state adapters and guests are private.
import std;
import os;
import protocol;
import commands;
import reload;
import ink_saved;
import guest;
import wasm_dec;
import wasm_vm;
import retained_scene;
import canonical;
import bugreport;
import recording;
import saves;
import differences;
import edits;

root struct ReplayStep {
    state: f32[>..] = [],
    packet: f32[>..] = [],
    hash: u64 = 0,
    valid: bool = false,
}

fn open_replay(game: LiveGame&, slot: i64, dir: const u8[:], reference: bool, rec: const RecordingData&, opts: const RunOpts&) -> bool {
    var assets: u8[>..] = [];
    var scene: u8[>..] = [];
    if !load_game_and_catalog(dir,game.bytes,assets,scene,game.cat,game.sess.err,opts,reference) ||
       !read_adapter(game.adapter,assets,false) ||
       !session_start(game.sess,game.code,game.vm,game.bytes,slot) { return false; }
    if rec.schema != game.sess.schema {
        format(game.sess.err,"recording schema ",rec.schema," differs from game schema ",game.sess.schema);
        return false;
    }
    var validation: f32[>..] = [];
    return restore_fresh(game.adapter,game.sess,game.code,game.vm,rec.start_state) &&
           validate_checkpoint(game,rec.start_state,opts.width,opts.height,validation);
}

fn step_replay(game: LiveGame&, rec: const RecordingData&, i: i64, result: ReplayStep&,
               edits: EditHistory&, replacement: Replacement&) -> bool {
    let frame = rec.frames[i];
    if i > 0 && !replay_prepare(game,frame,replacement.width,replacement.height) { return false; }
    let input = rec.inputs_pool[frame.input_start..frame.input_start+frame.input_len];
    if !session_request(game.sess,game.code,game.vm,OP_FRAME,input,result.packet) { return false; }
    if frame.restored { game.scene.started = false; }
    let layout = validate_scene(game.scene,result.packet,game.sess.schema,game.cat,game.sess.err);
    result.valid = layout.valid && layout.state_lanes == 0;
    if result.valid { session_accept(game.sess); }
    result.hash = if result.valid { hash_published_frame(result.packet,layout,game.scene) } else { 0 as u64 };
    replacement.changed = false;
    if result.valid {
        let edited = follow_edits(game,null,edits,layout,replacement) {
            kind,events,rgba,catalog,frame,lay,path,graphics,renderer,store,retained => false
        };
        if !edited { return false; }
    }
    let loaded = replay_loads(game,null,edits,replacement,rec,i) {
        kind,events,rgba,catalog,frame,lay,path,graphics,renderer,store,retained => false
    };
    if !loaded { return false; }
    var empty: f32[>..] = [];
    if !session_request(game.sess,game.code,game.vm,OP_SNAPSHOT,empty,result.state) { return false; }
    session_accept(game.sess);
    return true;
}

fn compare_replays(ref_game: LiveGame&, game: LiveGame&, rec: const RecordingData&, opts: const RunOpts&) -> bool {
    let dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    let other = if opts.against.len > 0 { opts.against[..] } else { dir };
    if !open_replay(ref_game,1,other,opts.against.len > 0,rec,opts) {
        write_stderr(str("the reference build cannot replay the recording: ",ref_game.sess.err,"\n"));
        return false;
    }
    if !open_replay(game,2,dir,false,rec,opts) {
        write_stderr(str("the builds diverge at the start: ",game.sess.err,"\n"));
        return false;
    }
    var reference = ReplayStep {};
    var current = ReplayStep {};
    var reference_edits = EditHistory {};
    var current_edits = EditHistory {};
    if !read_edits(reference_edits,rec.scene_header) || !read_edits(current_edits,rec.scene_header) { return false; }
    var replacement = Replacement {width: opts.width,height: opts.height,layout: empty_layout()};
    if rec.frames.len > 0 {
        let first = rec.frames[0].input_start;
        let width,ok_w = whole_nonneg(rec.inputs_pool[first+1]);
        let height,ok_h = whole_nonneg(rec.inputs_pool[first+2]);
        if ok_w && ok_h && width > 0 && height > 0 { replacement.width = width; replacement.height = height; }
    }
    var elapsed: f64 = 0.0;
    for frame,i in rec.frames {
        if frame.input_len > 0 { elapsed += rec.inputs_pool[frame.input_start] as f64; }
        if !step_replay(ref_game,rec,i,reference,reference_edits,replacement) {
            write_stderr(str("the reference build failed at frame ",i,": ",ref_game.sess.err,"\n")); return false;
        }
        if !step_replay(game,rec,i,current,current_edits,replacement) {
            write_stderr(str("the builds diverge at frame ",i,": this build failed: ",game.sess.err,"\n")); return false;
        }
        let different_packet = current.valid != reference.valid || current.hash != reference.hash;
        let different_state = bytes_of(reference.state[..]) != bytes_of(current.state[..]);
        if !different_packet && !different_state { continue; }
        let seconds = (clamp(elapsed,0.0,1e15)*100.0+0.5) as! i64;
        var report: u8[>..] = [];
        format(report,"frame ",i," (",seconds/100,".",(seconds/10)%10,seconds%10," s in) differs (reference first):\n");
        if different_packet {
            if current.valid != reference.valid {
                report.append(if current.valid { "reference rejected the frame\n" } else { "this build rejected the frame\n" });
            }
            packet_difference(reference.packet,current.packet,reference.hash,current.hash,report);
        } else { report.append("its packet is the same\n"); }
        if different_state {
            report.append("the state after it:\n");
            state_difference(ref_game.adapter,game.adapter,reference.state,current.state,report);
        } else { report.append("the state after it is the same\n"); }
        format(report,"the builds diverge at frame ",i,"\n");
        write_stderr(report);
        return false;
    }
    return true;
}

fn cmd_diverge(opts: const RunOpts&) -> i64 {
    var raw: u8[>..] = [];
    var rec = RecordingData {};
    var err: u8[>..] = [];
    if !read_file(opts.replay_file,raw) || !read_replay(raw,rec,err) {
        write_stderr(str("error: cannot read recording ",opts.replay_file," ",err,"\n")); return 1;
    }
    var code_a = WasmModule {}; var code_b = WasmModule {};
    var vm_a = WasmVm {}; var vm_b = WasmVm {};
    var sess_a = PenSession {}; var sess_b = PenSession {};
    var bytes_a: u8[>..] = []; var bytes_b: u8[>..] = [];
    var cat_a = Catalog {}; var cat_b = Catalog {};
    var scene_a = RetainedScene {}; var scene_b = RetainedScene {};
    var adapter_a = StateAdapter {}; var adapter_b = StateAdapter {};
    if opts.aot { sess_a.aot_slot = 1; sess_b.aot_slot = 2; }
    var reference = LiveGame {sess_a,code_a,vm_a,bytes_a,cat_a,scene_a,adapter_a};
    var game = LiveGame {sess_b,code_b,vm_b,bytes_b,cat_b,scene_b,adapter_b};
    let identical = compare_replays(reference,game,rec,opts);
    let stopped_a = session_stop(sess_a,code_a,vm_a);
    let stopped_b = session_stop(sess_b,code_b,vm_b);
    if !identical || !stopped_a || !stopped_b { return 1; }
    print("IDENTICAL across all ",rec.frames.len," frames (packets and states)");
    return 0;
}
