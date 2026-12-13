// Read the accepted UI section in frame order. A parent is a one-based
// index to an earlier node, and only the first occurrence of an ID counts.
import std;
import json;
import math;
import protocol;
import packets;
import commands;
import scenario_io;

fn node_name(packet: const f32[:], at: i64, text: u8[>..]&) {
    text.clear();
    let n = packet[at+LANE_UI_NODE_NAME_LENGTH] as! i64;
    for x in packet[at+UI_NODE_FLOATS..at+UI_NODE_FLOATS+n] {
        let cp,ok = whole_nonneg(x);
        if ok && cp > 0 && cp <= 0x10ffff && !(cp >= 0xd800 && cp <= 0xdfff) { push_utf8(text,cp); }
        else { push_utf8(text,0xfffd); }
    }
}

fn scenario_target(p: const f32[:], at: i64) -> ScenarioTarget {
    return ScenarioTarget {
        id: p[at+LANE_UI_NODE_ID] as! i64,
        x: p[at+LANE_UI_NODE_X], y: p[at+LANE_UI_NODE_Y],
        width: p[at+LANE_UI_NODE_WIDTH], height: p[at+LANE_UI_NODE_HEIGHT],
        disabled: p[at+LANE_UI_NODE_DISABLED] != 0.0,
    };
}

fn scenario_ui(p: const f32[:], layout: const PacketLayout&, out: u8[>..]&) {
    out.push('[');
    var at = layout.ui_start;
    var name: u8[>..] = [];
    for i in layout.ui_count {
        if i > 0 { out.push(','); }
        let node = scenario_target(p,at);
        node_name(p,at,name);
        format(out,"{\"id\":",node.id,",\"role\":",p[at+LANE_UI_NODE_ROLE] as! i64,",\"name\":");
        json::format_string(out,name);
        format(out,",\"bounds\":[",node.x as f64,",",node.y as f64,",",node.width as f64,",",node.height as f64,
               "],\"hidden\":",p[at+LANE_UI_NODE_HIDDEN] != 0.0,",\"disabled\":",node.disabled,"}");
        at += UI_NODE_FLOATS+(p[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
    }
    out.append("]\n");
}

fn scenario_select(p: const f32[:], layout: const PacketLayout&, role: i64, name: const u8[:]) -> ScenarioTarget,bool {
    var at = layout.ui_start;
    var ids: i64[>..] = [];
    var visible: bool[>..] = [];
    var size: i64 = 8;
    while size < 2*layout.ui_count { size *= 2; }
    ids.resize(size,-1);
    var found = ScenarioTarget {};
    var text: u8[>..] = [];
    for i in layout.ui_count {
        let id = p[at+LANE_UI_NODE_ID] as! i64;
        var index = id & (size-1);
        while ids[index] != -1 && ids[index] != id { index = (index+1) & (size-1); }
        let parent = (p[at+LANE_UI_NODE_PARENT] as! i64)-1;
        let included = ids[index] < 0 && p[at+LANE_UI_NODE_HIDDEN] == 0.0 &&
                       (parent < 0 || parent >= i || visible[parent]);
        ids[index] = id;
        visible.push(included);
        if included && (p[at+LANE_UI_NODE_ROLE] as! i64) == role {
            node_name(p,at,text);
            if text[..] == name {
                if found.id != -1 { return found,false; }
                found = scenario_target(p,at);
            }
        }
        at += UI_NODE_FLOATS+(p[at+LANE_UI_NODE_TEXT_LENGTH] as! i64);
    }
    return found,true;
}

fn target_center(node: ScenarioTarget, w: i64, h: i64) -> f32,f32,bool {
    let l: f32 = max(node.x,0.0);
    let t: f32 = max(node.y,0.0);
    let r = min(node.x+node.width,w as f32);
    let b = min(node.y+node.height,h as f32);
    return (l+r)*0.5,(t+b)*0.5,r > l && b > t;
}

fn same_target(a: ScenarioTarget, b: ScenarioTarget) -> bool {
    return a.id == b.id && abs(a.x-b.x) <= 0.25 && abs(a.y-b.y) <= 0.25 &&
           abs(a.width-b.width) <= 0.25 && abs(a.height-b.height) <= 0.25;
}

fn scenario_locate(s: Scenario&, p: const f32[:], layout: const PacketLayout&,
                   events: EventRecord[>..]&) -> i64 {
    if s.phase >= 3 { return SCENARIO_REPLY; }
    if s.phase == 2 {
        // Release where the button went down, even if the click removed it.
        let x,y,_ = target_center(s.previous,s.width,s.height);
        events.push(ev_make(EV_POINTER_UP,0.0,x,y,0.0));
        s.phase = 3;
        return DRIVE_TICK;
    }
    let node,unique = scenario_select(p,layout,s.role,s.text);
    if !unique {
        format(s.error,"ambiguous selector: more than one visible ",UI_ROLE_NAMES[s.role]," named ",s.text);
        return DRIVE_STOP;
    }
    let found = node.id != -1;
    if (s.op == TEST_DRIVER_OP_VISIBLE && found) || (s.op == TEST_DRIVER_OP_HIDDEN && !found) {
        s.assertions += 1;
        return SCENARIO_REPLY;
    }
    if s.op == TEST_DRIVER_OP_CLICK {
        let x,y,onscreen = target_center(node,s.width,s.height);
        if s.phase == 1 {
            if !found || node.id != s.previous.id || node.disabled || !onscreen {
                s.error.append("click target changed after pointer movement");
                return DRIVE_STOP;
            }
            format(s.trace,",\"pointer\":[",x as f64,",",y as f64,"]");
            s.previous = node;
            events.push(ev_make(EV_POINTER_DOWN,0.0,x,y,0.0));
            s.phase = 2;
            return DRIVE_TICK;
        }
        if found && !node.disabled && onscreen && same_target(node,s.previous) {
            events.push(ev_make(EV_POINTER_MOVE,0.0,x,y,0.0));
            s.phase = 1;
        }
        s.previous = node;
        if s.phase == 1 { return DRIVE_TICK; }
    }
    if s.ticks < s.stop_at { return DRIVE_TICK; }
    format(s.error,"timed out waiting for ",UI_ROLE_NAMES[s.role]," ",s.text," to be ",
           if s.op == TEST_DRIVER_OP_CLICK { "enabled, onscreen and stable" }
           else if s.op == TEST_DRIVER_OP_HIDDEN { "hidden" } else { "visible" });
    return DRIVE_STOP;
}
