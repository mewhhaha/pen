// The browser device receives DOM operations. Tree ownership and action
// routing stay with the host and use only validated, copied UI lanes.
import std;
import packets;
import protocol;
import services;
import locale;
import math_ext;
import tunables;
import ui_tree;

extern fn ui_begin(tools: bool) -> i32 = "pen_ui_begin";
extern fn ui_node(id: i32,parent: i32) = "pen_ui_node";
extern fn ui_attr(name: const u8[:],value: const u8[:]) = "pen_ui_attr";
extern fn ui_listen(event: const u8[:],action: i32) = "pen_ui_listen";
extern fn ui_end(id: i32) = "pen_ui_end";
extern fn ui_language(tag: const u8[:],rtl: bool) = "pen_ui_language";
extern fn ui_caption(value: const u8[:]) = "pen_ui_caption";
extern fn ui_cursor(hide: bool) = "pen_ui_cursor";

root struct PageAccess {
    ui: f32[>..] = [],
    language: u8[>..] = [],
    caption: u8[>..] = [],
    tools: bool = false,
    hidden: bool = false,
}

fn page_actions(events: EventRecord[>..]&,console: EventRecord[>..]&,running: bool) {
    var kept: i64 = 0;
    for i in events.len {
        var ev = events[i];
        if ev.a == EV_UI_ACTION as f32 && ev.e != 0.0 {
            ev.e = 0.0;
            if running { console.push(ev); }
        } else {
            events[kept] = ev;
            kept += 1;
        }
    }
    events.resize(kept,ev_make(0,0.0,0.0,0.0,0.0));
}

// Motion and the numerical step do not change the accessible interface.
fn same_interface(old: const f32[:],ui: const f32[:]) -> bool {
    if old.len != ui.len { return false; }
    var at: i64 = 0;
    while at < ui.len {
        let end = at+UI_NODE_FLOATS+(ui[at+LANE_UI_NODE_TEXT_LENGTH] as i64);
        if old[at..at+LANE_UI_NODE_X] != ui[at..at+LANE_UI_NODE_X] ||
           old[at+LANE_UI_NODE_FOCUSABLE..at+LANE_UI_NODE_STEP] != ui[at+LANE_UI_NODE_FOCUSABLE..at+LANE_UI_NODE_STEP] ||
           old[at+LANE_UI_NODE_ACTIONS..end] != ui[at+LANE_UI_NODE_ACTIONS..end] { return false; }
        at = end;
    }
    return true;
}

struct Exposure {
    disabled: bool = false,
    blocked: bool = false,
    promoted: bool = false,
}

fn ui_text(attribute: const u8[:],points: const f32[:]) {
    if points.len == 0 { return; }
    var text: u8[>..] = [];
    codepoints_to_utf8(points,text);
    ui_attr(attribute,text);
}

fn ui_number(attribute: const u8[:],value: f32) {
    if is_finite_f32(value) { ui_attr(attribute,lane_decimal(value)); }
}

fn ui_state(attribute: const u8[:],value: f32,mixed: bool) {
    if value == UI_STATE_NONE as f32 { return; }
    if mixed && value == UI_STATE_MIXED as f32 { ui_attr(attribute,"mixed"); }
    else { ui_attr(attribute,if value == UI_STATE_FALSE as f32 { "false" } else { "true" }); }
}

fn offers(actions: i64,k: i64) -> bool { return (actions & (1<<k)) != 0; }

fn ui_listeners(actions: i64,expanded: f32) {
    if offers(actions,UI_ACTION_FOCUS) { ui_listen("focus",UI_ACTION_FOCUS as i32); }
    if offers(actions,UI_ACTION_BLUR) { ui_listen("blur",UI_ACTION_BLUR as i32); }
    var click = UI_ACTION_ACTIVATE;
    if !offers(actions,click) {
        click = if expanded >= UI_STATE_TRUE as f32 { UI_ACTION_COLLAPSE } else { UI_ACTION_EXPAND };
    }
    if offers(actions,click) { ui_listen("click",click as i32); }
    if offers(actions,UI_ACTION_INCREMENT) {
        ui_listen("ArrowUp",UI_ACTION_INCREMENT as i32);
        ui_listen("ArrowRight",UI_ACTION_INCREMENT as i32);
    }
    if offers(actions,UI_ACTION_DECREMENT) {
        ui_listen("ArrowDown",UI_ACTION_DECREMENT as i32);
        ui_listen("ArrowLeft",UI_ACTION_DECREMENT as i32);
    }
}

fn page_tree(ui: const f32[:],tools: bool) {
    var nodes: InterfaceNode[>..] = [];
    interface_nodes(ui,false,nodes);
    var info: Exposure[>..] = [];
    var modal: i64 = -1;
    for n,i in nodes {
        let disabled = ui[n.start-UI_NODE_FLOATS+LANE_UI_NODE_DISABLED] != 0.0 ||
                       (n.parent >= 0 && info[n.parent].disabled);
        info.push(Exposure {disabled:disabled});
        if n.included && n.role == UI_ROLE_DIALOG && n.modal { modal = i; }
    }
    // The last visible modal wins, even when it is below another one.
    for n,i in nodes {
        if !n.included { continue; }
        let p = n.parent;
        info[i].blocked = modal >= 0 && i != modal && (p < 0 || info[p].blocked);
        if !info[i].blocked && n.role == UI_ROLE_LISTITEM && n.focusable &&
           p >= 0 && nodes[p].role == UI_ROLE_LIST && !info[p].blocked {
            info[p].promoted = true;
            info[i].promoted = true;
        }
    }
    let previous = ui_begin(tools) as i64;
    var restore: i64 = -1;
    var focused: i64 = -1;
    for n,i in nodes {
        if !n.included { continue; }
        let e = info[i];
        let row = ui[n.start-UI_NODE_FLOATS..n.start];
        let parent = if i == modal || n.parent < 0 { -1 } else { nodes[n.parent].id };
        ui_node(n.id as i32,parent as i32);
        if e.blocked { ui_attr("inert",""); }
        if e.disabled { ui_attr("aria-disabled","true"); }
        if i == modal { ui_attr("aria-modal","true"); }
        if e.promoted { ui_attr("role",if n.role == UI_ROLE_LIST { "listbox" } else { "option" }); }
        else { ui_attr("role",UI_ROLE_NAMES[n.role]); }
        let a = n.start+n.name;
        let b = a+(row[LANE_UI_NODE_DESCRIPTION_LENGTH] as i64);
        ui_text("aria-label",ui[n.start..a]);
        ui_text("aria-description",ui[a..b]);
        ui_text("aria-valuetext",ui[b..n.start+(row[LANE_UI_NODE_TEXT_LENGTH] as i64)]);
        if row[LANE_UI_NODE_LIVE] == UI_LIVE_POLITE as f32 { ui_attr("aria-live","polite"); }
        if row[LANE_UI_NODE_LIVE] == UI_LIVE_ASSERTIVE as f32 { ui_attr("aria-live","assertive"); }
        ui_state("aria-checked",row[LANE_UI_NODE_CHECKED],true);
        ui_state("aria-selected",row[LANE_UI_NODE_SELECTED],false);
        ui_state("aria-expanded",row[LANE_UI_NODE_EXPANDED],false);
        var actions = row[LANE_UI_NODE_ACTIONS] as i64;
        if n.role == UI_ROLE_SLIDER || n.role == UI_ROLE_SPINBUTTON || n.role == UI_ROLE_PROGRESSBAR ||
           offers(actions,UI_ACTION_INCREMENT) || offers(actions,UI_ACTION_DECREMENT) || offers(actions,UI_ACTION_SET_VALUE) {
            ui_number("aria-valuenow",row[LANE_UI_NODE_VALUE]);
            ui_number("aria-valuemin",row[LANE_UI_NODE_MINIMUM]);
            ui_number("aria-valuemax",row[LANE_UI_NODE_MAXIMUM]);
        }
        if n.focusable { actions |= (1<<UI_ACTION_FOCUS) | (1<<UI_ACTION_BLUR); }
        if e.disabled || e.blocked { actions = 0; }
        let can_focus = offers(actions,UI_ACTION_FOCUS);
        if can_focus || i == modal {
            ui_attr("tabindex","-1");
            if previous == n.id && i != modal { restore = n.id; }
            if can_focus && n.focused && focused < 0 { focused = n.id; }
        }
        ui_listeners(actions,row[LANE_UI_NODE_EXPANDED]);
    }
    if restore < 0 && modal >= 0 { restore = if focused >= 0 { focused } else { nodes[modal].id }; }
    ui_end(restore as i32);
}

fn page_access(view: PageAccess&,svcs: const HostServices&,game: const f32[:],layout: const PacketLayout&,
               console: const f32[:],tools: const PacketLayout&,overlay: bool,over: bool) {
    let hidden = game[HDR_HIDE_CURSOR] != 0.0 && !(overlay && over);
    if hidden != view.hidden { ui_cursor(hidden); view.hidden = hidden; }
    if view.language[..] != svcs.active_locale[..] {
        ui_language(svcs.active_locale,is_rtl_language(svcs.normalized_locale));
        view.language.clear();
        view.language.append(svcs.active_locale);
    }
    let show_tools = overlay && tools.ui_count > 0;
    let ui = if show_tools { console[tools.ui_start..tools.services_start] }
             else { game[layout.ui_start..layout.services_start] };
    if show_tools != view.tools || !same_interface(view.ui,ui) {
        page_tree(ui,show_tools);
        view.ui.clear();
        view.ui.append(ui);
        view.tools = show_tools;
    }
    var text: u8[>..] = [];
    if game[HDR_SHOW_CAPTIONS] != 0.0 { active_captions(svcs,text); }
    if view.caption[..] != text[..] {
        ui_caption(text);
        view.caption.clear();
        view.caption.append(text);
    }
}
