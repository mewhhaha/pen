// Accepted frames can ask for edits and loads. Live replacements are
// validated in the spare instance. Ordinary rejected frames never use
// this path and never restore the simulation.
import std;
import engine;
import browser_saves;
import browser_hooks;
import os;
import protocol;
import packets;
import guest;
import wasm_dec;
import wasm_vm;
import retained_scene;
import aot_client;
import recording;
import reload;
import saves;
import assets;
import ink_saved;

root struct Replacement {
    width: i64,
    height: i64,
    gpu: bool = false,
    assets: u8[>..] = [],
    changed: bool = false,
    checkpoint: bool = false,
    diagnostic: u8[>..] = [],
    packet: f32[>..] = [],
    layout: PacketLayout,
}

fn session_state_lanes(game: LiveGame&, op: i64, data: f32[>..]&) -> bool {
    var empty: f32[>..] = [];
    if !session_request(game.sess,game.code,game.vm,op,empty,data) { return false; }
    session_accept(game.sess);
    return true;
}

fn checkpoint_scene(game: LiveGame&, edits: EditHistory&) -> bool {
    if !game.sess.has_scenes { return true; }
    var scene: f32[>..] = [];
    if !session_state_lanes(game,OP_SCENE,scene) { return false; }
    record_scene(edits,scene);
    return true;
}

fn prepare_replacement<Display>(candidate: LiveGame&, state: const f32[:], with_scene: bool, scene: const f32[:],
                       result: Replacement&) -> bool {
    retained_clear(candidate.scene);
    if !restore_fresh(candidate.adapter,candidate.sess,candidate.code,candidate.vm,state) { return false; }
    if with_scene && !load_scene_state(candidate.adapter,candidate.sess,candidate.code,candidate.vm,scene) { return false; }
    var events: EventRecord[>..] = [];
    var empty: f32[>..] = [];
    var input: f32[>..] = [];
    var packet: f32[>..] = [];
    if !encode_input_frame(0.0,result.width,result.height,events,empty,input) ||
       !session_request(candidate.sess,candidate.code,candidate.vm,OP_FRAME,input,packet) { return false; }
    let layout = validate_scene(candidate.scene,packet,candidate.sess.schema,candidate.cat,candidate.sess.err);
    if !layout.valid {
        // Stopping the spare guest reuses its error buffer.
        const if WEB_GUEST {
            result.diagnostic.clear();
            if layout.has_diagnostic { result.diagnostic.append(candidate.sess.err); }
        }
        return false;
    }
    if result.gpu && !trial_picture<Display>(result.assets,candidate.cat,candidate.scene,packet,layout,
                                    result.width,result.height,true,candidate.sess.err) { return false; }
    if result.checkpoint {
        // A recording starts from precisely this moment. Discard effects
        // of the validation frame before committing the new instance.
        if !restore_fresh(candidate.adapter,candidate.sess,candidate.code,candidate.vm,state) { return false; }
        candidate.scene.started = false;
    } else { session_accept(candidate.sess); }
    result.packet.clear();
    result.packet.append(packet);
    result.layout = layout;
    result.changed = true;
    return true;
}

fn exchange_instances(game: LiveGame&, spare: LiveGame&) {
    // Both instances run the same immutable module and catalog. Only
    // mutable guest state and retained scene storage change ownership.
    let old_sess: PenSession& = game.sess;
    let old_vm: WasmVm& = game.vm;
    let old_scene: RetainedScene& = game.scene;
    game.sess .= spare.sess;
    game.vm .= spare.vm;
    game.scene .= spare.scene;
    spare.sess .= old_sess;
    spare.vm .= old_vm;
    spare.scene .= old_scene;
}

fn replace_state<Display>(game: LiveGame&, spare: LiveGame?, state: const f32[:], with_scene: bool,
                 scene: const f32[:], result: Replacement&) -> bool {
    if !game.adapter.valid { write_stderr("cannot restore with an invalid saved.json\n"); return false; }
    if !spare {
        // A two-build comparison uses both guest slots. It stops on the
        // first failed load, so no continuing instance needs protection.
        return restart_program(game.sess,game.code,game.vm) &&
               prepare_replacement<Display>(game,state,with_scene,scene,result);
    }
    var candidate = LiveGame {spare.sess,game.code,spare.vm,game.bytes,game.cat,spare.scene,game.adapter};
    candidate.sess.err.clear();
    if !copy_game_module(candidate.sess,game.sess) || !session_open(candidate.sess,candidate.code,candidate.vm) ||
       candidate.sess.schema != game.sess.schema || !prepare_replacement<Display>(candidate,state,with_scene,scene,result) {
        write_stderr(str("state replacement rejected: ",candidate.sess.err,"\n"));
        let _ = session_stop(candidate.sess,candidate.code,candidate.vm);
        return false;
    }
    if !session_stop(game.sess,game.code,game.vm) {
        write_stderr(str("warning: previous guest cleanup failed: ",game.sess.err,"\n"));
    }
    exchange_instances(game,spare);
    return true;
}

fn replace_scene<Display>(game: LiveGame&, spare: LiveGame?, scene: const f32[:], result: Replacement&) -> bool {
    var state: f32[>..] = [];
    return game.sess.has_scenes && session_state_lanes(game,OP_SNAPSHOT,state) &&
           replace_state<Display>(game,spare,state,true,scene,result);
}

fn travel_history<Display>(game: LiveGame&, spare: LiveGame?, edits: EditHistory&, result: Replacement&, forward: bool) -> bool {
    let next = if forward { edits.step+1 } else { edits.step-1 };
    if edits.step < 0 || next < 0 || next >= edits.scenes.len {
        write_stderr(if forward { "nothing to redo\n" } else { "nothing to undo\n" });
        return true;
    }
    if !replace_scene<Display>(game,spare,edit_scene(edits,next),result) { return false; }
    edits.step = next;
    edits.revision += 1;
    if forward { write_stderr(str("redid an edit (",edits.scenes.len-1-next," more to redo)\n")); }
    else { write_stderr(str("undid an edit (",next," more to undo)\n")); }
    return true;
}

fn follow_edits<Display>(game: LiveGame&, spare: LiveGame?, edits: EditHistory&,
                layout: const PacketLayout&, result: Replacement&) -> bool {
    if layout.checkpoint_requested && !checkpoint_scene(game,edits) { return false; }
    if layout.undo_requested && !travel_history<Display>(game,spare,edits,result,false) { return false; }
    if layout.redo_requested && !travel_history<Display>(game,spare,edits,result,true) { return false; }
    return true;
}

fn apply_load<Display>(game: LiveGame&, spare: LiveGame?, edits: EditHistory&, result: Replacement&,
              scene: bool, lanes: const f32[:]) -> bool {
    if scene {
        if !replace_scene<Display>(game,spare,lanes,result) { return false; }
    } else {
        var empty: f32[>..] = [];
        if !replace_state<Display>(game,spare,lanes,false,empty,result) { return false; }
    }
    return checkpoint_scene(game,edits);
}

// A failed Continue leaves the existing menu running. Its accepted
// frames must not erase the reason that the save could not be loaded.
fn load_on_page<Display>(game: LiveGame&, spare: LiveGame&, edits: EditHistory&, result: Replacement&,
                         scene: bool, state: const f32[:], name: const u8[:]) -> bool {
    result.diagnostic.clear();
    if apply_load<Display>(game,spare,edits,result,scene,state) {
        page_rejection("");
        return true;
    }
    if result.diagnostic.len > 0 {
        page_rejection(str("could not load ",name,": ",result.diagnostic));
    }
    return false;
}

fn replay_loads<Display>(game: LiveGame&, spare: LiveGame?, edits: EditHistory&, result: Replacement&,
                rec: const RecordingData&, idx: i64) -> bool {
    let frame = rec.frames[idx];
    for i in frame.load_count {
        let item = rec.loads[frame.load_start+i];
        if (item.schema as i64) != game.sess.schema { return false; }
        let state = rec.load_states[item.start..item.start+item.len];
        if !apply_load<Display>(game,spare,edits,result,item.kind == 1,state) { return false; }
    }
    return true;
}

// Embed successful file loads, so replay can proceed without player files.
// An unreadable or refused save leaves the running game and its edits intact.
fn load_player_file<Display>(game: LiveGame&, spare: LiveGame&, edits: EditHistory&, result: Replacement&,
                    history: RecordingData&, path: const u8[:], scene: bool) -> bool {
    var state: f32[>..] = [];
    if !read_saved(path,game.sess.schema,state) { return false; }
    if !apply_load<Display>(game,spare,edits,result,scene,state) { return false; }
    rec_push_load(history,state,if scene { 1 } else { 0 });
    return true;
}

fn player_requests<Display>(game: LiveGame&, spare: LiveGame&, edits: EditHistory&, result: Replacement&,
                   history: RecordingData&, lay: const PacketLayout&,
                   quicksave: const u8[:], edited: const u8[:], bundled: const u8[:], kept_scene: bool) -> bool {
    for pass in 2 {
        let scene = pass == 0;
        if scene && !game.sess.has_scenes { continue; }
        let dest = if scene { edited } else { quicksave };
        let name = if scene { "pen.scene" } else { "pen.quicksave" };
        let save = if scene { lay.scene_save_requested } else { lay.save_requested };
        let load = if scene { lay.scene_load_requested } else { lay.load_requested };
        if save {
            let op = if scene { OP_SCENE } else { OP_SNAPSHOT };
            var state: f32[>..] = [];
            if !session_state_lanes(game,op,state) { return false; }
            const if WEB_GUEST {
                if !write_page_save(name,game.sess.schema,state) {
                    write_stderr(str("warning: could not keep ",name,"\n"));
                }
            } else {
                if scene && !kept_scene {
                    var bytes: u8[>..] = [];
                    encode_save_file(game.sess.schema,state,bytes);
                    if !ensure_directory(path_dir(dest)) || !write_file_atomic(dest,bytes) {
                        write_stderr(str("warning: could not write scene ",dest,"\n"));
                    }
                } else if !write_kept(dest,game.sess.schema,state) {
                    write_stderr(str("warning: could not keep save ",dest,"\n"));
                }
            }
        }
        if load {
            const if WEB_GUEST {
                var state: f32[>..] = [];
                if read_page_save(name,game.sess.schema,state) && load_on_page<Display>(game,spare,edits,result,scene,state,name) {
                    rec_push_load(history,state,if scene { 1 } else { 0 });
                }
                continue;
            }
            let path = if scene && !file_exists(dest) { bundled } else { dest };
            let _ = load_player_file<Display>(game,spare,edits,result,history,path,scene);
        }
    }
    return true;
}
