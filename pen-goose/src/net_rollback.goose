// Predicted frames have a checkpoint immediately before them. If a
// previously empty prediction gets events, replace just that suffix.
// Replay never polls devices, repeats service side effects or advances
// the local player's input track.
import std;
import os;
import recording;
import net_inputs;
import net_wire;
import net_link;
import guest;
import protocol;
import canonical;
import edits;
import reload;
import saves;
import retained_scene;

fn net_checkpoint(game: LiveGame&,tl: Timeline&,history: const RecordingData&,edits: const EditHistory&) -> bool {
    let frame = history.frames.len;
    if tl.moments.len > 0 && tl.moments[tl.moments.len-1].frame_idx == frame { return true; }
    var state: f32[>..] = [];
    if !session_state_lanes(game,OP_SNAPSHOT,state) { return false; }
    timeline_push_moment(tl,edits,frame,state,0,0.0);
    return true;
}

fn net_correct(net: NetSession&,game: LiveGame&,spare: LiveGame&,tl: Timeline&,history: RecordingData&,
               edits: EditHistory&,replacement: Replacement&,last: f32[>..]&,layout: PacketLayout&) -> bool {
    let first = net.wrong;
    if first < 0 { return true; }
    let from = first-net.base;
    if from < 0 || first < net.settled || first >= net.next { return false; }
    var index = tl.moments.len-1;
    while index >= 0 && tl.moments[index].frame_idx > from { index -= 1; }
    if index < 0 || tl.moments[index].frame_idx != from {
        write_stderr("net: missing prediction checkpoint\n"); return false;
    }
    let moment = tl.moments[index];
    let span = moment.edits;
    if !read_edits(edits,tl.histories[span.start..span.start+span.len]) ||
       !restore_game(game.adapter,game.sess,game.code,game.vm,
                     tl.states_pool[moment.state_start..moment.state_start+moment.state_len]) { return false; }
    retained_clear(game.scene);
    timeline_truncate(tl,index+1);
    rec_truncate(history,from);
    var input: f32[>..] = [];
    var packet: f32[>..] = [];
    let confirmed = net_confirmed(net);
    for f in first..net.next {
        if (f >= confirmed || f%NET_INTERVAL == 0) && !net_checkpoint(game,tl,history,edits) { return false; }
        if !net_merge(net,f,input) ||
           !session_request(game.sess,game.code,game.vm,OP_FRAME,input,packet) { return false; }
        var error: u8[>..] = [];
        let lay = validate_scene(game.scene,packet,game.sess.schema,game.cat,error);
        if lay.valid {
            session_accept(game.sess);
            last.clear(); last.append(packet); layout = lay;
        }
        net.hashes[f%NET_HISTORY] = hash_published_frame(last,layout,game.scene);
        replacement.changed = false;
        if lay.valid && !follow_edits(game,spare,edits,lay,replacement) { return false; }
        if replacement.changed {
            last.clear(); last.append(replacement.packet); layout = replacement.layout;
        }
        rec_push_frame(history,input);
        if f == first { history.frames[from].restored = true; }
    }
    net.rollbacks += 1;
    net.rerun += net.next-first;
    net.wrong = -1;
    return net_settle(net);
}

// Bound the state history by the unsettled suffix plus the latest
// confirmed checkpoint. Keep input only for a recording or a viewer.
fn net_prune(net: NetSession&,tl: Timeline&,history: RecordingData&,recording: bool) -> i64 {
    if tl.moments.len < 2 { return 0; }
    var keep = tl.moments.len-1;
    while keep > 0 && tl.moments[keep].frame_idx+net.base > net.settled { keep -= 1; }
    if keep == 0 { return 0; }
    let m = tl.moments[keep];
    if keep < 16 && tl.states_pool.len < 1048576 && tl.histories.len < 4194304 && m.frame_idx%NET_INTERVAL != 0 { return 0; }
    let cut = if recording { 0 } else { m.frame_idx };
    if cut > 0 {
        // Net sessions never load a peer's local file.
        let skip = if cut == history.frames.len { history.inputs_pool.len } else { history.frames[cut].input_start };
        for i in history.inputs_pool.len-skip { history.inputs_pool[i] = history.inputs_pool[i+skip]; }
        history.inputs_pool.resize(history.inputs_pool.len-skip,0.0);
        for i in history.frames.len-cut {
            history.frames[i] = history.frames[i+cut];
            history.frames[i].input_start -= skip;
        }
        history.frames.resize(history.frames.len-cut,history.frames[0]);
        net.base += cut;
    }
    for i in tl.states_pool.len-m.state_start { tl.states_pool[i] = tl.states_pool[i+m.state_start]; }
    tl.states_pool.resize(tl.states_pool.len-m.state_start,0.0);
    for i in tl.histories.len-m.edits.start { tl.histories[i] = tl.histories[i+m.edits.start]; }
    tl.histories.resize(tl.histories.len-m.edits.start,0);
    for i in tl.moments.len-keep {
        tl.moments[i] = tl.moments[i+keep];
        tl.moments[i].frame_idx -= cut;
        tl.moments[i].state_start -= m.state_start;
        tl.moments[i].edits.start -= m.edits.start;
    }
    tl.moments.resize(tl.moments.len-keep,m);
    return cut;
}

// A missed packet costs at most the negotiated prediction window. Keep
// enough room for acknowledgments and an explicit restore before each
// speculative frame. Never turn a display rejection into a retry.
fn net_ready(net: NetSession&,link: NetLink&,tl: const Timeline&,published: bool) -> bool {
    if !net_poll(net,link,false) { return false; }
    let window = if !published || tl.states_pool.len > 4194304 || tl.histories.len > 16777216 { 0 } else { net.window };
    while net.next >= net_confirmed(net)+window || net.peers[net.me].known-net_acked(net) >= NET_HISTORY-1 {
        for p in net.peers {
            if p.left && p.known <= net.next { write_stderr("net: peer left the session\n"); return false; }
        }
        net.stalls += 1;
        if !net_poll(net,link,true) { return false; }
    }
    return true;
}
