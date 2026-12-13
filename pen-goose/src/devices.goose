// Device readings to protocol events, shared by scripted sessions and packet dumps.
import std;
import math;
import math_ext;
import packets;
import protocol;

fn distance(x: f32, y: f32) -> f32 {
    let a = x as f64;
    let b = y as f64;
    return sqrt(a * a + b * b) as! f32;
}

// The script controls one standard pad. Keep raw stick positions separate from
// the last events so the radial dead zone and change threshold don't compound.
struct ScriptPad {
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
        events.push(ev_make(EV_GAMEPAD_BUTTON, index as f32, 0.0, v, pressed));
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
            events.push(ev_make(EV_GAMEPAD_AXIS, i as f32, 0.0, v, 0.0));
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
        events.push(ev_make(EV_GAMEPAD_DISCONNECTED, 0.0, 0.0, 0.0, 0.0));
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

fn touch_update(t: TouchState&, id: u64, lift: bool, x: f32, y: f32, events: EventRecord[>..]&) {
    if !is_finite_f32(x) || !is_finite_f32(y) { return; }
    var free: i64 = -1;
    var slot: i64 = -1;
    for pt, i in t.points {
        if pt.active && pt.id == id { slot = i; break; }
        if !pt.active && free < 0 { free = i; }
    }
    if lift {
        if slot < 0 { return; }
        let pt = t.points[slot];
        t.points[slot].active = false;
        t.count -= 1;
        events.push(ev_make(EV_TOUCH, slot as f32, pt.x, pt.y, TOUCH_PHASE_END as f32));
        if t.pointer == slot {
            events.push(ev_make(EV_POINTER_UP, 0.0, pt.x, pt.y, 0.0));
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
        if free < 0 { return; }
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
