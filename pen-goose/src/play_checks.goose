// Headless gameplay checks. Each trial starts a fresh session, even
// when replaying a shorter sequence against the same compiled module.
import std;
import os;
import commands;
import script;
import play_steps;
import tunables;
import assets;
import protocol;
import packets;
import guest;
import wasm_dec;
import wasm_vm;
import retained_scene;
import aot_client;
import edits;
import reload;
import ink_saved;
import recording;
import saves;
import extensions;
import services;

root struct PlayWords { text: u8[>..] = [], items: StrSpan[>..] = [] }
root struct PlayOutcome { kind: i64 = 0, frame: i64 = 0, message: u8[>..] = [] }
const PLAY_TRAP: i64 = 1;
const PLAY_PACKET: i64 = 2;
const PLAY_STATE: i64 = 3;

fn play_label(kind: i64) -> const u8[:] {
    if kind == PLAY_STATE { return "a finite state"; }
    if kind == PLAY_PACKET { return "a valid packet"; }
    return "no trap";
}

fn play_fail(result: PlayOutcome&,kind: i64,frame: i64,message: const u8[:]) -> bool {
    result.kind = kind;
    result.frame = frame;
    for b in message { if b == '\n' || b == '\r' { break; } result.message.push(b); }
    return true;
}

fn play_services(platform: HostServices&,packet: const f32[:],layout: const PacketLayout&,cat: const Catalog&) {
    var at = layout.services_start;
    var empty: f32[>..] = [];
    for _ in layout.services_count {
        let r = service_request(packet,at);
        at = r.vals_start+r.vals_len;
        if r.service == SERVICE_PLATFORM || r.service == SERVICE_STEAM ||
           r.service == SERVICE_CLIPBOARD || r.service == SERVICE_URL {
            services_answer_one(platform,r,packet[r.vals_start..at],cat);
        } else {
            push_service_answer_events(r.request_id,SERVICE_STATUS_UNKNOWN,0.0,empty,platform.pending_answers);
        }
    }
}

fn play_start(game: LiveGame&,edits: EditHistory&,path: const u8[:]) -> bool {
    retained_clear(game.scene);
    game.sess.err.clear();
    var empty: f32[>..] = [];
    var state: f32[>..] = [];
    if !session_open(game.sess,game.code,game.vm) || !session_state_lanes(game,OP_CREATE,state) { return false; }
    state.clear();
    if path.len > 0 && read_saved(path,game.sess.schema,state) &&
       !load_scene_state(game.adapter,game.sess,game.code,game.vm,state) { return false; }
    var events: EventRecord[>..] = [];
    var input: f32[>..] = [];
    var packet: f32[>..] = [];
    events.push(ev_make(EV_SESSION_STARTED,0.0,0.0,0.0,0.0));
    if !encode_input_frame(0.0,960,640,events,empty,input) ||
       !session_request(game.sess,game.code,game.vm,OP_FRAME,input,packet) { return false; }
    let layout = validate_scene(game.scene,packet,game.sess.schema,game.cat,game.sess.err);
    if !layout.valid { return false; }
    session_accept(game.sess);
    return checkpoint_scene(game,edits);
}

fn play_frames(game: LiveGame&,path: const u8[:],t: const Tunables&,frames: i64,seed: u64,
              generate: bool,sc: ScriptRunner&,words: PlayWords&,result: PlayOutcome&) -> bool {
    var r = PlayInputs {seed:seed};
    var edits = EditHistory {};
    var swap = Replacement {width:960,height:640,layout:empty_layout()};
    var decl = Declarations {};
    var events: EventRecord[>..] = [];
    var empty: f32[>..] = [];
    var input: f32[>..] = [];
    var packet: f32[>..] = [];
    var state: f32[>..] = [];
    var saved: f32[>..] = [];
    var has_save = false;
    var platform = HostServices {};
    platform.os_name.append("fuzz");
    platform.device_name.append("fuzz");
    platform.locale_tag.append("en-US");
    platform.has_locale_tag = true;
    if !play_start(game,edits,path) { return false; }
    for i in frames {
        // Waiting and drags consume their step at the first tick in Pen.
        // Our script runner keeps it at the cursor while it drains.
        let consumed = sc.pos+(sc.sub_frame != 0) as i64;
        if generate && consumed == sc.steps.len {
            let at = words.text.len;
            play_word(r,t,words.text);
            words.items.push(StrSpan {start:at,len:words.text.len-at});
            var builder = ScriptBuilder { steps: sc.steps, text: sc.text };
            if !script_add_token(builder,decl,words.text[at..],game.sess.err) { return false; }
        }
        events.clear();
        if i == 0 { events.push(ev_make(EV_RENDERER_READY,0.0,0.0,0.0,0.0)); }
        script_tick(sc,960,events);
        events.append(platform.pending_answers);
        platform.pending_answers.clear();
        let dt = if i == 0 { 0.0 } else { 1.0/60.0 };
        if !encode_input_frame(dt,960,640,events,empty,input) {
            game.sess.err.append("invalid script input"); return false;
        }
        if !session_request(game.sess,game.code,game.vm,OP_FRAME,input,packet) {
            return play_fail(result,PLAY_TRAP,i,game.sess.err);
        }
        let layout = validate_scene(game.scene,packet,game.sess.schema,game.cat,game.sess.err);
        if !layout.valid { return play_fail(result,PLAY_PACKET,i,game.sess.err); }
        session_accept(game.sess);
        let edited = follow_edits(game,null,edits,layout,swap) {
            kind,events,rgba,catalog,frame,lay,path,graphics,renderer,store,retained => false
        };
        if !edited { return play_fail(result,PLAY_TRAP,i,game.sess.err); }
        play_services(platform,packet,layout,game.cat);
        if layout.save_requested {
            if !session_state_lanes(game,OP_SNAPSHOT,saved) { return false; }
            has_save = true;
        }
        if layout.load_requested && has_save {
            let loaded = apply_load(game,null,edits,swap,false,saved) {
                kind,events,rgba,catalog,frame,lay,path,graphics,renderer,store,retained => false
            };
            if !loaded { return play_fail(result,PLAY_TRAP,i,game.sess.err); }
            platform.pending_answers.clear();
        }
        if ((i+1)%30 == 0 || i+1 == frames) && !session_state_lanes(game,OP_SNAPSHOT,state) {
            return play_fail(result,PLAY_STATE,i,game.sess.err);
        }
        play_nodes(r,packet,layout);
        if layout.exit_requested { break; }
    }
    return true;
}

fn play_trial(game: LiveGame&,path: const u8[:],t: const Tunables&,frames: i64,seed: u64,
              generate: bool,sc: ScriptRunner&,words: PlayWords&,result: PlayOutcome&) -> bool {
    if !play_frames(game,path,t,frames,seed,generate,sc,words,result) { return false; }
    // A packet or state mismatch can leave the AOT worker awaiting a
    // request. Stop it before the next trial opens a new instance.
    if !session_stop(game.sess,game.code,game.vm) { return false; }
    game.sess.err.clear();
    return true;
}

fn play_recheck(game: LiveGame&,path: const u8[:],t: const Tunables&,frames: i64,words: PlayWords&,
                skip: i64,end: i64,result: PlayOutcome&) -> bool {
    var sc = ScriptRunner {};
    var decl = Declarations {};
    for span,i in words.items {
        if i >= skip && i < end { continue; }
        var builder = ScriptBuilder { steps: sc.steps, text: sc.text };
        if !script_add_token(builder,decl,words.text[span.start..span.start+span.len],game.sess.err) { return false; }
    }
    return play_trial(game,path,t,frames,0,false,sc,words,result);
}

// Remove groups of gameplay steps while preserving the original failed
// invariant. Confirm the final replay before publishing its script.
fn play_reduce(game: LiveGame&,path: const u8[:],t: const Tunables&,words: PlayWords&,seed: u64,
               original: const PlayOutcome&,dir: const u8[:]) -> bool {
    let frames = original.frame+1;
    var chunk = max(1,(words.items.len+1)/2);
    var tries: i64 = 0;
    while true {
        var i: i64 = 0;
        var dropped = false;
        while i < words.items.len {
            let end = min(i+chunk,words.items.len);
            var outcome = PlayOutcome {};
            tries += 1;
            if !play_recheck(game,path,t,frames,words,i,end,outcome) { return false; }
            if outcome.kind != original.kind { i = end; continue; }
            let n = words.items.len-end;
            for k in n { words.items[i+k] = words.items[end+k]; }
            words.items.resize(i+n,StrSpan {start:0,len:0});
            dropped = true;
        }
        if !dropped {
            if chunk == 1 { break; }
            chunk = (chunk+1)/2;
        }
    }
    var final = PlayOutcome {};
    if !play_recheck(game,path,t,frames,words,0,0,final) { return false; }
    if final.kind != original.kind { game.sess.err.append("shortened script stopped failing"); return false; }
    let file = str(dir,"/seed-",seed,".steps");
    var text = str("# pen fuzz, seed ",seed,": breaks \"",play_label(final.kind),"\" at frame ",final.frame,"\n# ",final.message,"\n");
    for span in words.items {
        text.append(words.text[span.start..span.start+span.len]); text.push('\n');
    }
    if !ensure_directory(dir) || !write_file_atomic(file,text) {
        game.sess.err.append(str("cannot write ",file)); return false;
    }
    write_stderr(str("  cut down to ",words.items.len," steps in ",tries," runs, written to ",file,"\n"));
    return true;
}

fn play_run(game: LiveGame&,opts: const RunOpts&,path: const u8[:],dir: const u8[:],
            t: const Tunables&,seed: u64,runs: i64) -> bool {
    let count = if opts.frames < 0 { 600 } else { opts.frames };
    var sc = ScriptRunner {};
    var decl = Declarations {};
    if !read_script(opts,sc,decl) { return false; }
    if sc.steps.len > 0 {
        var words = PlayWords {};
        var result = PlayOutcome {};
        if !play_trial(game,path,t,count,0,false,sc,words,result) { return false; }
        if result.kind != 0 {
            write_stderr(str("the script breaks \"",play_label(result.kind),"\" at frame ",result.frame,": ",result.message,"\n"));
            return false;
        }
        write_stderr(str("fuzz: the script broke nothing in ",count," frames\n"));
        return true;
    }
    var broken: i64 = 0;
    for i in runs {
        let current = seed+(i as u64);
        var random_script = ScriptRunner {};
        var steps = PlayWords {};
        var trial = PlayOutcome {};
        if !play_trial(game,path,t,count,current,true,random_script,steps,trial) { return false; }
        if trial.kind == 0 {
            write_stderr(str("fuzz: seed ",current,": ",steps.items.len," steps, ",count," frames, nothing broken\n"));
            continue;
        }
        broken += 1;
        write_stderr(str("fuzz: seed ",current," broke ",play_label(trial.kind)," at frame ",trial.frame,
                         " after ",steps.items.len," steps: ",trial.message,"\n"));
        if !play_reduce(game,path,t,steps,current,trial,dir) { return false; }
    }
    if broken != 0 { write_stderr(str("fuzzing broke the game's invariants ",broken," times\n")); }
    return broken == 0;
}

fn cmd_play_checks(opts: const RunOpts&,out: const u8[:],seed: u64,runs: i64) -> i64 {
    var sess = PenSession {};
    var code = WasmModule {};
    var vm = WasmVm {};
    var cat = Catalog {};
    var scene = RetainedScene {};
    var adapter = StateAdapter {};
    var wasm: u8[>..] = [];
    var assets: u8[>..] = [];
    var path: u8[>..] = [];
    var dir: u8[>..] = [];
    if out.len > 0 { dir.append(out); }
    else if opts.checkout { path_join(opts.game_dir,".pen/fuzz",dir); }
    else { dir.append(".pen/fuzz"); }
    let root_dir = if opts.game_dir.len > 0 { opts.game_dir[..] } else { "." };
    if !load_game_and_catalog(root_dir,wasm,assets,path,cat,sess.err,opts,false) ||
       !decode_game(sess,code,wasm) { write_stderr(str("fuzz: ",sess.err,"\n")); return 1; }
    if opts.aot {
        sess.aot_slot = 1;
        if !aot_compile(sess,wasm,code) { write_stderr(str("fuzz: ",sess.err,"\n")); return 1; }
    }
    var t = Tunables {};
    var raw: u8[>..] = [];
    if opts.checkout && read_file(str(root_dir,"/src/tunables.json"),raw) && !read_tunables(raw,t) {
        t.items.clear(); t.names.clear();
    }
    var game = LiveGame {sess,code,vm,wasm,cat,scene,adapter};
    if !play_run(game,opts,path,dir,t,seed,runs) {
        if sess.err.len > 0 { write_stderr(str("fuzz: ",sess.err,"\n")); }
        let _ = session_stop(sess,code,vm);
        return 1;
    }
    return 0;
}
