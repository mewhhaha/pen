// AccessKit C 0.24 adapters for the SDL2 Win32 and Cocoa backends.
// Linux uses the same snapshot with the separate AT-SPI device.
import std;
import os;
import binary;
import packets;
import protocol;
import math_ext;
import ui_tree;
import access_model;
import native_library;
import window_wire;
import window_modes;

// AccessKit role for each Pen UiRole and action for each UiAction.
const KIT_ROLES: u8[UI_ROLE_COUNT] = [
    78,3,80,18,15,29,113,114,24,7,66,30,11,121,120,122,127,4,116,101,102,16,17,88,
];
const KIT_ACTIONS: u8[UI_ACTION_COUNT] = [1,2,0,7,6,20,4,3];
struct KitRect { x0:f64,y0:f64,x1:f64,y1:f64 }

extern "libaccesskit.so" {
    fn accesskit_windows_subclassing_adapter_new(hwnd:u64,start:u64,context:u64,action:u64,code:u64) -> u64;
    fn accesskit_windows_subclassing_adapter_update_if_active(adapter:u64,factory:u64,update:u64) -> u64;
    fn accesskit_windows_queued_events_raise(events:u64);
    fn accesskit_windows_subclassing_adapter_free(adapter:u64);
    fn accesskit_macos_add_focus_forwarder_to_window_class(name:const u8&);
    fn accesskit_macos_subclassing_adapter_for_window(window:u64,start:u64,context:u64,action:u64,code:u64) -> u64;
    fn accesskit_macos_subclassing_adapter_update_if_active(adapter:u64,factory:u64,update:u64) -> u64;
    fn accesskit_macos_subclassing_adapter_update_view_focus_state(adapter:u64,focus:bool) -> u64;
    fn accesskit_macos_queued_events_raise(events:u64);
    fn accesskit_macos_subclassing_adapter_free(adapter:u64);
    fn accesskit_action_request_free(request:u64);
    fn accesskit_tree_update_with_capacity_and_focus(capacity:u64,focus:u64) -> u64;
    fn accesskit_tree_update_free(update:u64);
    fn accesskit_tree_update_push_node(update:u64,id:u64,node:u64);
    fn accesskit_node_new(role:u8) -> u64;
    fn accesskit_node_push_child(node:u64,id:u64);
    fn accesskit_node_set_label(node:u64,s:const u8&);
    fn accesskit_node_set_description(node:u64,s:const u8&);
    fn accesskit_node_set_value(node:u64,s:const u8&);
    fn accesskit_node_add_action(node:u64,action:u8);
    fn accesskit_node_set_bounds(node:u64,bounds:KitRect);
    fn accesskit_node_set_numeric_value(node:u64,n:f64);
    fn accesskit_node_set_min_numeric_value(node:u64,n:f64);
    fn accesskit_node_set_max_numeric_value(node:u64,n:f64);
    fn accesskit_node_set_numeric_value_step(node:u64,n:f64);
    fn accesskit_node_set_expanded(node:u64,b:bool);
    fn accesskit_node_set_selected(node:u64,b:bool);
    fn accesskit_node_set_toggled(node:u64,state:u8);
    fn accesskit_node_set_live(node:u64,live:u8);
    fn accesskit_node_set_modal(node:u64);
    fn accesskit_node_set_disabled(node:u64);
}
extern "libpen-access-callbacks.so" {
    fn kit_initialize(argc:i32,argv:u64) = "goose_init";
    fn pen_access_init();
    fn pen_access_poll() -> u64;
}
extern "libc.so.6" {
    fn kit_copy(dest:u8&,source:u64,size:u64) -> u64 = "memcpy";
    fn kit_strlen(source:u64) -> u64 = "strlen";
}
extern "libSDL2-2.0.so.0" {
    fn SDL_RegisterEvents(count:i32) -> u32;
    fn SDL_PeepEvents(event:u8&,count:i32,operation:i32,first:u32,last:u32) -> i32;
}

struct WindowAccess {
    adapter:u64 = 0, factory:u64 = 0, code:u32 = 0, mac:bool = false,
}

fn kit_open(a:WindowAccess&,sub:u32,handle:u64) {
    if handle == 0 || (sub != 1 && sub != 4) { return; }
    var off: u8[>..] = [];
    if env("PEN_A11Y",off) && off[..] == "0" { return; }
    // A missing system runtime must not prevent a game from starting.
    if dlopen("libaccesskit.so\0"[0],2) == 0 {
        write_stderr("pen: AccessKit unavailable\n");
        return;
    }
    let lib = dlopen("libpen-access-callbacks.so\0"[0],2);
    if lib == 0 { return; }
    let start = dlsym(lib,"pen_access_start\0"[0]);
    let action = dlsym(lib,"pen_access_action\0"[0]);
    a.factory = dlsym(lib,"pen_access_update\0"[0]);
    if start == 0 || action == 0 || a.factory == 0 { return; }
    a.code = SDL_RegisterEvents(1);
    if a.code == 0xffffffff { return; }
    kit_initialize(0,0);
    pen_access_init();
    a.mac = sub == 4;
    if a.mac {
        accesskit_macos_add_focus_forwarder_to_window_class("SDLWindow\0"[0]);
        a.adapter = accesskit_macos_subclassing_adapter_for_window(handle,start,0,action,a.code as u64);
    } else {
        a.adapter = accesskit_windows_subclassing_adapter_new(handle,start,0,action,a.code as u64);
    }
}

fn kit_close(a:WindowAccess&) {
    if a.adapter == 0 { return; }
    if a.mac { accesskit_macos_subclassing_adapter_free(a.adapter); }
    else { accesskit_windows_subclassing_adapter_free(a.adapter); }
    var event: u8[64] = [0;64];
    while SDL_PeepEvents(event[0],1,2,a.code,a.code) > 0 {
        accesskit_action_request_free(binary::u64le(event,16));
    }
    a.adapter = 0;
}

fn kit_string(node:u64,s:const u8[:],field:i64) {
    if s.len == 0 { return; }
    var text:u8[>..] = [];
    text.append(s);
    text.push(0);
    if field == 0 { accesskit_node_set_label(node,text[0]); }
    else if field == 1 { accesskit_node_set_description(node,text[0]); }
    else { accesskit_node_set_value(node,text[0]); }
}

fn kit_tree(tree:const AccessTree&,vx:f64,vy:f64,width:f64,height:f64) -> u64 {
    let update = accesskit_tree_update_with_capacity_and_focus((tree.items.len-1) as u64,tree.items[tree.focus].key as u64);
    let sx = width/max(1.0,tree.items[1].w as f64);
    let sy = height/max(1.0,tree.items[1].h as f64);
    for n in tree.items[1..] {
        var role:u8 = KIT_ROLES[n.ui_role];
        if n.key == 1 { role = 133; }
        else if n.key == 2 { role = KIT_ROLES[UI_ROLE_STATUS]; }
        else if n.key == 3 || n.plain { role = 14; }
        else if n.promoted { role = if n.ui_role == UI_ROLE_LIST { 87 } else { 10 }; }
        let node = accesskit_node_new(role);
        kit_string(node,access_text(tree,n.name),if role == KIT_ROLES[UI_ROLE_TEXT] { 2 } else { 0 });
        kit_string(node,access_text(tree,n.description),1);
        if role != KIT_ROLES[UI_ROLE_TEXT] { kit_string(node,access_text(tree,n.text),2); }
        var child = n.first;
        while child >= 0 {
            accesskit_node_push_child(node,tree.items[child].key as u64);
            child = tree.items[child].next;
        }
        if n.w > 0.0 && n.h > 0.0 {
            let x = vx+sx*(n.x as f64);
            let y = vy+sy*(n.y as f64);
            accesskit_node_set_bounds(node,KitRect {x,y,x+sx*(n.w as f64),y+sy*(n.h as f64)});
        }
        for action,i in KIT_ACTIONS {
            if (n.actions & (1<<i)) != 0 { accesskit_node_add_action(node,action); }
        }
        if n.numeric {
            if is_finite_f32(n.value) { accesskit_node_set_numeric_value(node,n.value as f64); }
            if is_finite_f32(n.minimum) { accesskit_node_set_min_numeric_value(node,n.minimum as f64); }
            if is_finite_f32(n.maximum) { accesskit_node_set_max_numeric_value(node,n.maximum as f64); }
            if n.step > 0.0 && is_finite_f32(n.step) { accesskit_node_set_numeric_value_step(node,n.step as f64); }
        }
        if (n.states & state_bit(8)) == 0 { accesskit_node_set_disabled(node); }
        if (n.states & state_bit(16)) != 0 { accesskit_node_set_modal(node); }
        if (n.states & state_bit(9)) != 0 { accesskit_node_set_expanded(node,(n.states & state_bit(10)) != 0); }
        if (n.states & state_bit(22)) != 0 { accesskit_node_set_selected(node,(n.states & state_bit(23)) != 0); }
        if (n.states & state_bit(41)) != 0 {
            let state:u8 = if (n.states & state_bit(32)) != 0 { 2 } else if (n.states & state_bit(4)) != 0 { 1 } else { 0 };
            accesskit_node_set_toggled(node,state);
        }
        if n.live > 0 { accesskit_node_set_live(node,n.live as u8); }
        accesskit_tree_update_push_node(update,n.key as u64,node);
    }
    return update;
}

fn kit_present(a:WindowAccess&,tree:const AccessTree&,window:u64) {
    if a.adapter == 0 || tree.items.len < 2 { return; }
    let root = tree.items[1];
    if root.w < 1.0 || root.h < 1.0 { return; }
    // Match pointer input, including the margins when the window is resized.
    let x,y,w,h = logical_viewport(window,root.w as i32,root.h as i32);
    let update = kit_tree(tree,x,y,w,h);
    if a.mac {
        let changes = accesskit_macos_subclassing_adapter_update_if_active(a.adapter,a.factory,update);
        if changes != 0 { accesskit_macos_queued_events_raise(changes); }
        else { accesskit_tree_update_free(update); }
    } else {
        let changes = accesskit_windows_subclassing_adapter_update_if_active(a.adapter,a.factory,update);
        if changes != 0 { accesskit_windows_queued_events_raise(changes); }
        else { accesskit_tree_update_free(update); }
    }
}

// accesskit_action_request on both 64-bit targets has the action at byte
// zero, target node at 24, optional data flag at 32, tag at 40 and union
// at 48. Copy each occupied field before freeing the request.
fn kit_action(tree:const AccessTree&,request:u64,events:EventRecord[>..]&) {
    var data:u8[56] = [0;56];
    let _ = kit_copy(data[0],request,33);
    // Pen publishes only AccessKit's root tree (the nil UUID).
    for byte in data[1..17] { if byte != 0 { return; } }
    let key = binary::u64le(data,24);
    if key < ACCESS_GAME as u64 || key > (ACCESS_TOOLS+MAX_UI_ID) as u64 { return; }
    let at = access_index(tree,key as i64);
    if at < 0 { return; }
    for action,i in KIT_ACTIONS {
        if action != data[0] || (tree.items[at].actions & (1<<i)) == 0 { continue; }
        var value:f64 = 0.0;
        if i == UI_ACTION_SET_VALUE {
            if data[32] == 0 { return; }
            let _ = kit_copy(data[40],request+40,16);
            let tag = binary::u32le(data,40);
            let payload = binary::u64le(data,48);
            if tag == 2 { value = binary::f64_of_bits(payload); }
            else if tag == 1 && payload != 0 {
                let length = kit_strlen(payload);
                if length == 0 || length > 256 { return; }
                var number:u8[256] = [0;256];
                let _ = kit_copy(number[0],payload,length);
                let v,ok = parse_flt(trim(number[..length as i64]));
                if !ok { return; }
                value = v;
            } else { return; }
            if !is_finite_f64(value) || abs(value) > 3.4028234663852886e38 { return; }
        }
        let tools = key >= ACCESS_TOOLS as u64;
        let id = (key as i64)-(if tools { ACCESS_TOOLS } else { ACCESS_GAME });
        events.push(ev_make(WINDOW_ACCESS_ACTION,i as f32,id as f32,value as f32,if tools { 1.0 } else { 0.0 }));
        return;
    }
}
