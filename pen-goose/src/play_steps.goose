// The same seed and visible UI must choose the same gameplay steps as
// crates/pen/src/fuzz.rs. Keep the RNG sequence independent of the host.
import std;
import math;
import packets;
import protocol;
import script;
import tunables;

struct PlayNode { id: i64, actions: i64, low: f32, high: f32 }
root struct PlayInputs {
    seed: u64,
    held: i64[>..] = [],
    nodes: PlayNode[>..] = [],
}

fn play_next(r: PlayInputs&) -> u64 {
    r.seed += 0x9e3779b97f4a7c15;
    var x = r.seed;
    x = (x^(x>>30))*0xbf58476d1ce4e5b9;
    x = (x^(x>>27))*0x94d049bb133111eb;
    return x^(x>>31);
}

fn play_index(r: PlayInputs&,n: i64) -> i64 { return (play_next(r)%(n as u64)) as i64; }
fn play_between(r: PlayInputs&,lo: f32,hi: f32) -> f32 {
    let fraction = ((play_next(r)>>40) as f32)/16777216.0;
    return lo+(hi-lo)*fraction;
}

fn play_nearest(v: f32) -> i64 {
    let n = floor(abs(v as f64)+0.5) as! i64;
    return if v < 0.0 { -n } else { n };
}

fn play_point(r: PlayInputs&,out: u8[>..]&) {
    if play_index(r,100) < 5 {
        let x = play_between(r,-50.0,1010.0);
        let y = play_between(r,-50.0,690.0);
        out.append(lane_decimal(x)); out.push(','); out.append(lane_decimal(y));
    } else {
        let x = play_nearest(play_between(r,0.0,960.0));
        let y = play_nearest(play_between(r,0.0,640.0));
        out.append(str(x,",",y));
    }
}

fn play_nodes(r: PlayInputs&,packet: const f32[:],layout: const PacketLayout&) {
    r.nodes.clear();
    var at = layout.ui_start;
    for _ in layout.ui_count {
        if packet[at+LANE_UI_NODE_DISABLED] == 0.0 && packet[at+LANE_UI_NODE_HIDDEN] == 0.0 {
            r.nodes.push(PlayNode {id:packet[at+LANE_UI_NODE_ID] as! i64,
                actions:packet[at+LANE_UI_NODE_ACTIONS] as! i64,
                low:packet[at+LANE_UI_NODE_MINIMUM],high:packet[at+LANE_UI_NODE_MAXIMUM]});
        }
        at += UI_NODE_FLOATS+(packet[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
    }
}

fn play_ui(r: PlayInputs&,out: u8[>..]&) {
    let index = play_index(r,r.nodes.len);
    let node = r.nodes[index];
    var actions: i64[>..] = [];
    for k in UI_ACTION_COUNT { if (node.actions&(1<<k)) != 0 { actions.push(k); } }
    let choice = if actions.len == 0 || play_index(r,100) < 10 { play_index(r,UI_ACTION_COUNT) }
                 else { actions[play_index(r,actions.len)] };
    let value = play_between(r,min(0.0,node.low)-1.0,max(1.0,node.high)+1.0);
    out.append("ui=0x");
    format_uint(out,node.id as u64,16);
    out.append(str(",",UI_NAMES[choice],","));
    out.append(lane_decimal(value));
}

fn play_word(r: PlayInputs&,t: const Tunables&,out: u8[>..]&) {
    let keys: const u8[:][34] = ["Tab","Escape","Enter","Space","Backspace","Delete",
        "ArrowUp","ArrowDown","ArrowLeft","ArrowRight","F1","F5","F6","F9","F10","KeyA",
        "KeyB","KeyD","KeyE","KeyG","KeyQ","KeyR","KeyS","KeyU","KeyW","KeyZ","Digit1",
        "Digit2","Digit3","Digit4","Digit5","Home","End","PageDown"];
    let modifiers: const u8[:][3] = ["Shift","Control","Alt"];
    while true {
        let kind = play_index(r,100);
        if kind < 18 { out.append(str("key=",keys[play_index(r,34)])); return; }
        if kind < 23 {
            if r.held.len > 0 && play_index(r,100) < 60 {
                let k = play_index(r,r.held.len);
                out.append(str("up=",modifiers[r.held[k]]));
                r.held[k] = r.held[r.held.len-1];
                r.held.resize(r.held.len-1,0);
                return;
            }
            let key = play_index(r,3);
            var held = false;
            for k in r.held { if k == key { held = true; break; } }
            if held { continue; }
            r.held.push(key);
            out.append(str("down=",modifiers[key]));
            return;
        }
        if kind < 60 {
            var xy: u8[>..] = [];
            play_point(r,xy);
            if kind < 38 { out.append(str("click=",xy)); }
            else if kind < 46 { out.append(str("drag=",xy,",")); play_point(r,out); }
            else if kind < 54 { out.append(str("move=",xy)); }
            else {
                let delta = play_nearest(play_between(r,-600.0,600.0));
                out.append(str("wheel=",delta,",",xy));
            }
            return;
        }
        if kind < 64 {
            let code = play_index(r,12); let arg = play_index(r,13);
            out.append(str("console=",code,",",arg)); return;
        }
        if kind < 68 {
            if t.items.len == 0 { continue; }
            let item = t.items[play_index(r,t.items.len)];
            let value = play_between(r,item.low,item.high);
            out.append(str("tune=",tunable_name(t,item),"="));
            out.append(lane_decimal(value)); return;
        }
        if kind < 82 {
            if r.nodes.len == 0 { continue; }
            play_ui(r,out); return;
        }
        out.append(str("wait=",1+play_index(r,30)));
        return;
    }
}
