// Device readings to protocol events, shared by scripted sessions and packet dumps.
import std;
import math;
import math_ext;
import packets;
import protocol;

// The position of the active input method comes from the displayed
// packet. Never retain a reference to the guest's variable-length UI.
struct TextField {
    active: bool = false,
    x: f32 = 0.0, y: f32 = 0.0,
    width: f32 = 0.0, height: f32 = 0.0,
}

fn focused_field(packet: const f32[:], layout: const PacketLayout&) -> TextField {
    var at = layout.ui_start;
    for _ in layout.ui_count {
        if packet[at+LANE_UI_NODE_FOCUSED] != 0.0 && packet[at+LANE_UI_NODE_HIDDEN] == 0.0 &&
           packet[at+LANE_UI_NODE_ROLE] == UI_ROLE_TEXTBOX as f32 {
            return TextField { active: true, x: packet[at+LANE_UI_NODE_X], y: packet[at+LANE_UI_NODE_Y],
                width: packet[at+LANE_UI_NODE_WIDTH], height: packet[at+LANE_UI_NODE_HEIGHT] };
        }
        at += UI_NODE_FLOATS + packet[at+LANE_UI_NODE_TEXT_LENGTH] as i64;
    }
    return TextField {};
}

fn printable(cp: f32) -> bool {
    return cp >= 32.0 && (cp < 127.0 || cp > 159.0);
}

// A key identifier occupies one UTF-16 unit. TextInput carries the full scalar.
fn character_key(cp: f32) -> f32 {
    if cp > 65535.0 { return 0.0; }
    if cp >= 97.0 && cp <= 122.0 { return cp-32.0; }
    return cp;
}

// Browser carets are UTF-16 offsets. SDL2 supplies character positions.
// Both length and caret in the protocol count Unicode scalar values.
fn text_events(value: u8[:], composing: bool, cursor: i64, utf16: bool, events: EventRecord[>..]&) {
    let start = events.len;
    if composing { events.push(ev_make(EV_COMPOSITION,0.0,0.0,0.0,0.0)); }
    var units: i64 = 0;
    var caret: i64 = 0;
    each_utf8(value) {
        if units < cursor { caret += 1; }
        units += if utf16 && it > 65535 { 2 } else { 1 };
        if printable(it as f32) {
            events.push(ev_make(EV_TEXT_INPUT,it as f32,if composing { 1.0 } else { 0.0 },0.0,0.0));
        }
    }
    if composing {
        let n = events.len-start-1;
        events[start].b = n as f32;
        events[start].c = if cursor < 0 { n as f32 } else { min(n,caret) as f32 };
    }
}

fn distance(x: f32, y: f32) -> f32 {
    let a = x as f64;
    let b = y as f64;
    return sqrt(a * a + b * b) as! f32;
}

// The script controls one standard pad. Keep raw stick positions separate from
// the last events so the radial dead zone and change threshold don't compound.
struct ScriptPad {
    slot: f32 = 0.0,
    connected: bool = false,
    buttons: f32[GAMEPAD_BUTTON_COUNT] = [0.0; GAMEPAD_BUTTON_COUNT],
    axes: f32[GAMEPAD_AXIS_COUNT] = [0.0; GAMEPAD_AXIS_COUNT],
    sent: f32[GAMEPAD_AXIS_COUNT] = [0.0; GAMEPAD_AXIS_COUNT],
}

fn pad_changed(prev: f32, now: f32) -> bool {
    return prev != now && (abs(now - prev) >= 0.0078125 || now == 0.0 || abs(now) == 1.0);
}

fn pad_button(dev: ScriptPad&, index: i64, v: f32, events: EventRecord[>..]&) {
    let prev = dev.buttons[index];
    if pad_changed(prev, v) || (v >= 0.5) != (prev >= 0.5) {
        dev.buttons[index] = v;
        let pressed: f32 = if v >= 0.5 { 1.0 } else { 0.0 };
        events.push(ev_make(EV_GAMEPAD_BUTTON, index as f32, dev.slot, v, pressed));
    }
}

fn pad_stick(dev: ScriptPad&, start: i64, events: EventRecord[>..]&) {
    let len = distance(dev.axes[start], dev.axes[start + 1]);
    let zone: f32 = 0.15;
    var scaled: f32 = 0.0;
    if len > zone {
        scaled = (len - zone) / (1.0 - zone);
        if scaled > 1.0 { scaled = 1.0; }
    }
    for j in 2 {
        let i = start + j;
        let v: f32 = if scaled > 0.0 { dev.axes[i] / len * scaled } else { 0.0 };
        if pad_changed(dev.sent[i], v) {
            dev.sent[i] = v;
            events.push(ev_make(EV_GAMEPAD_AXIS, i as f32, dev.slot, v, 0.0));
        }
    }
}

fn pad_update(dev: ScriptPad&, tag: i64, index: i64, value: f32, events: EventRecord[>..]&) {
    if tag == EV_GAMEPAD_DISCONNECTED {
        if !dev.connected { return; }
        for i in GAMEPAD_BUTTON_COUNT { pad_button(dev, i, 0.0, events); }
        for i in GAMEPAD_AXIS_COUNT { dev.axes[i] = 0.0; }
        pad_stick(dev, GAMEPAD_AXIS_LEFT_X, events);
        pad_stick(dev, GAMEPAD_AXIS_RIGHT_X, events);
        events.push(ev_make(EV_GAMEPAD_DISCONNECTED, dev.slot, 0.0, 0.0, 0.0));
        dev.connected = false;
        return;
    }
    if !dev.connected {
        dev.connected = true;
        events.push(ev_make(EV_GAMEPAD_CONNECTED, 0.0, 1.0, 0.0, 0.0));
    }
    if tag == EV_GAMEPAD_BUTTON { pad_button(dev, index, value, events); }
    if tag == EV_GAMEPAD_AXIS {
        dev.axes[index] = value;
        pad_stick(dev, index - index % 2, events);
    }
}

// Device keys (browser indices or SDL handles) stay host-side. Games see
// stable, dense slot numbers and releases before a disconnect.
struct Gamepads {
    slots: ScriptPad[MAX_GAMEPADS] = [ScriptPad {};MAX_GAMEPADS],
    keys: u64[MAX_GAMEPADS] = [0;MAX_GAMEPADS],
    seen: bool[MAX_GAMEPADS] = [false;MAX_GAMEPADS],
}

fn device_lane(v: f32, low: f32) -> f32 {
    return if is_finite_f32(v) { clamp_f32(v,low,1.0) } else { 0.0 };
}

fn pad_sample(p: Gamepads&, key: u64, standard: bool, buttons: const f32[:], axes: const f32[:],
              events: EventRecord[>..]&) {
    var slot: i64 = -1;
    for i in MAX_GAMEPADS {
        if p.slots[i].connected {
            if p.keys[i] == key { slot = i; break; }
        } else if slot < 0 { slot = i; }
    }
    if slot < 0 { return; }
    p.seen[slot] = true;
    var state: ScriptPad& = p.slots[slot];
    if !state.connected {
        p.keys[slot] = key;
        state.slot = slot as f32;
        state.connected = true;
        events.push(ev_make(EV_GAMEPAD_CONNECTED,state.slot,if standard { 1.0 } else { 0.0 },0.0,0.0));
    }
    for i in GAMEPAD_BUTTON_COUNT { pad_button(state,i,device_lane(buttons[i],0.0),events); }
    // Both components must be from the same observation before applying
    // the radial dead zone. A diagonal move must not emit a horizontal step.
    for i in GAMEPAD_AXIS_COUNT { state.axes[i] = device_lane(axes[i],-1.0); }
    pad_stick(state,GAMEPAD_AXIS_LEFT_X,events);
    pad_stick(state,GAMEPAD_AXIS_RIGHT_X,events);
}

fn pad_finish(p: Gamepads&, events: EventRecord[>..]&) {
    for i in MAX_GAMEPADS {
        if p.slots[i].connected && !p.seen[i] {
            pad_update(p.slots[i],EV_GAMEPAD_DISCONNECTED,0,0.0,events);
        }
        p.seen[i] = false;
    }
}

fn each_haptic<Send>(packet: const f32[:], layout: const PacketLayout&) {
    if !layout.valid || packet.len <= HDR_HAPTIC_COUNT { return; }
    let count = packet[HDR_HAPTIC_COUNT] as i64;
    let start = layout.reverb_start-count*HAPTIC_FLOATS;
    for i in count {
        let cmd = packet[start+i*HAPTIC_FLOATS..];
        let seconds = cmd[LANE_HAPTIC_DURATION];
        let ms: f32 = if is_finite_f32(seconds) && seconds > 0.0 { clamp_f32(seconds,0.016,10.0)*1000.0 } else { 50.0 };
        Send(cmd[LANE_HAPTIC_PAD] as i64,device_lane(cmd[LANE_HAPTIC_LOW],0.0),device_lane(cmd[LANE_HAPTIC_HIGH],0.0),ms);
    }
}

// A locked mouse sends unscaled device deltas, followed by a new
// pointer position in game coordinates. Buttons and wheels use that
// same position even if the system cursor has stopped at a window edge.
struct MouseState {
    x: f32 = 0.0,
    y: f32 = 0.0,
    locked: bool = false,
}

fn mouse_position(m: MouseState&, x: f32, y: f32, events: EventRecord[>..]&) {
    m.x = x;
    m.y = y;
    events.push(ev_make(EV_POINTER_MOVE,0.0,x,y,0.0));
}

fn mouse_motion(m: MouseState&, dx: f32, dy: f32, sx: f32, sy: f32, events: EventRecord[>..]&) {
    events.push(ev_make(EV_MOUSE_MOTION,0.0,dx,dy,0.0));
    mouse_position(m,m.x+dx*sx,m.y+dy*sy,events);
}

fn mouse_button(m: MouseState&, down: bool, button: f32, events: EventRecord[>..]&) {
    let tag = if down { EV_POINTER_DOWN } else { EV_POINTER_UP };
    events.push(ev_make(tag,button,m.x,m.y,0.0));
}

fn mouse_wheel(m: MouseState&, amount: f32, mode: i64, page: f32, events: EventRecord[>..]&) {
    let unit = if mode == 1 { 100.0 as f32 } else if mode == 2 { page } else { 1.0 as f32 };
    events.push(ev_make(EV_WHEEL,0.0,m.x,m.y,amount*unit));
}

struct TouchPoint {
    active: bool = false,
    id: u64 = 0,
    x: f32 = 0.0,
    y: f32 = 0.0,
}

struct TouchState {
    points: TouchPoint[MAX_TOUCHES] = [TouchPoint {}; MAX_TOUCHES],
    count: i64 = 0,
    pointer: i64 = -1,
    panning: bool = false,
    pinching: bool = false,
    x: f32 = 0.0,
    y: f32 = 0.0,
    spread: f32 = 0.0,
}

// The reported centre and spread stay at the start until each gesture
// crosses its threshold. Changing the group resets both reference points.
fn touch_gesture(t: TouchState&, regroup: bool, events: EventRecord[>..]&) {
    if t.count < 2 {
        t.panning = false;
        t.pinching = false;
        return;
    }
    let n = t.count as f32;
    var x: f32 = 0.0;
    var y: f32 = 0.0;
    for pt in t.points {
        if pt.active { x += pt.x; y += pt.y; }
    }
    x /= n;
    y /= n;
    var spread: f32 = 0.0;
    for pt in t.points {
        if pt.active { spread += distance(pt.x - x, pt.y - y); }
    }
    spread /= n;
    if regroup { t.x = x; t.y = y; t.spread = spread; return; }
    if distance(x - t.x, y - t.y) >= 8.0 { t.panning = true; }
    if abs(spread - t.spread) >= 8.0 { t.pinching = true; }
    if t.panning && (x != t.x || y != t.y) {
        events.push(ev_make(EV_PAN, n, x - t.x, y - t.y, 0.0));
        t.x = x;
        t.y = y;
    }
    if t.pinching && spread != t.spread && t.spread > 0.0 {
        events.push(ev_make(EV_PINCH, 0.0, x, y, spread / t.spread));
        t.spread = spread;
    }
}

fn cancel_touches(t: TouchState&, events: EventRecord[>..]&) {
    for slot in MAX_TOUCHES {
        let pt = t.points[slot];
        if pt.active { touch_input(t,pt.id,TOUCH_PHASE_CANCEL,pt.x,pt.y,events); }
    }
}

fn touch_input(t: TouchState&, id: u64, phase: i64, x: f32, y: f32, events: EventRecord[>..]&) {
    if !is_finite_f32(x) || !is_finite_f32(y) { return; }
    var free: i64 = -1;
    var slot: i64 = -1;
    for pt, i in t.points {
        if pt.active && pt.id == id { slot = i; break; }
        if !pt.active && free < 0 { free = i; }
    }
    if phase == TOUCH_PHASE_END || phase == TOUCH_PHASE_CANCEL {
        if slot < 0 { return; }
        t.points[slot].active = false;
        t.count -= 1;
        events.push(ev_make(EV_TOUCH, slot as f32, x, y, phase as f32));
        if t.pointer == slot {
            events.push(ev_make(EV_POINTER_UP, 0.0, x, y, 0.0));
            t.pointer = -1;
        }
    } else if slot >= 0 {
        if t.points[slot].x == x && t.points[slot].y == y { return; }
        t.points[slot].x = x;
        t.points[slot].y = y;
        events.push(ev_make(EV_TOUCH, slot as f32, x, y, TOUCH_PHASE_MOVE as f32));
        if t.pointer == slot { events.push(ev_make(EV_POINTER_MOVE, 0.0, x, y, 0.0)); }
        touch_gesture(t, false, events);
        return;
    } else {
        if phase != TOUCH_PHASE_START || free < 0 { return; }
        t.points[free] = TouchPoint { active: true, id: id, x: x, y: y };
        t.count += 1;
        events.push(ev_make(EV_TOUCH, free as f32, x, y, TOUCH_PHASE_START as f32));
        if t.count == 1 {
            t.pointer = free;
            events.push(ev_make(EV_POINTER_MOVE, 0.0, x, y, 0.0));
            events.push(ev_make(EV_POINTER_DOWN, 0.0, x, y, 0.0));
        } else if t.pointer >= 0 {
            let pt = t.points[t.pointer];
            events.push(ev_make(EV_POINTER_UP, 0.0, pt.x, pt.y, 0.0));
            t.pointer = -1;
        }
    }
    touch_gesture(t, true, events);
}
