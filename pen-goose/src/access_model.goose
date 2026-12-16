// An immutable view of one published game and console interface.
// Keys stay stable when widgets are reordered. Parents and siblings are
// indices into the current view only.
import std;
import binary;
import packets;
import ui_tree;

const ACCESS_ROLES: i64[UI_ROLE_COUNT] = [
    99,29,83,43,7,62,51,52,31,32,16,33,35,38,37,39,63,27,54,42,99,44,79,111,
];

struct AccessText { start: i64 = 0, end: i64 = 0 }
struct AccessItem {
    key: i64, role: i64, parent: i64, index: i64 = 0,
    first: i64 = -1, last: i64 = -1, next: i64 = -1, count: i64 = 0,
    ui_role: i64 = 0, promoted: bool = false, plain: bool = false,
    name: AccessText = AccessText {}, description: AccessText = AccessText {}, text: AccessText = AccessText {},
    states: u64 = 0, actions: i64 = 0, live: i64 = 0,
    numeric: bool = false,
    value: f32 = 0.0, minimum: f32 = 0.0, maximum: f32 = 0.0, step: f32 = 0.0,
    x: f32 = 0.0,y: f32 = 0.0,w: f32 = 0.0,h: f32 = 0.0,
}

root struct AccessTree {
    generation: u32 = 0,
    items: AccessItem[>..] = [],
    strings: u8[>..] = [],
    focus: i64 = 1,
    slots: i64[>..] = [],
}

fn access_text(tree: const AccessTree&,span: AccessText) -> const u8[:] {
    return tree.strings[span.start..span.end];
}

fn access_string(tree: AccessTree&,s: const u8[:]) -> AccessText {
    let at = tree.strings.len;
    tree.strings.append(s);
    return AccessText {at,tree.strings.len};
}

fn access_points(tree: AccessTree&,s: const f32[:]) -> AccessText {
    let at = tree.strings.len;
    for value in s {
        if value > 0.0 && value <= 1114111.0 && (value < 55296.0 || value > 57343.0) {
            push_utf8(tree.strings,value as i64);
        } else { push_utf8(tree.strings,0xfffd); }
    }
    return AccessText {at,tree.strings.len};
}

fn access_add(tree: AccessTree&,item: AccessItem) {
    let i = tree.items.len;
    let p = item.parent;
    tree.items.push(item);
    if p < 0 { return; }
    let prev = tree.items[p].last;
    if prev < 0 { tree.items[p].first = i; }
    else { tree.items[prev].next = i; }
    tree.items[p].last = i;
    tree.items[i].index = tree.items[p].count;
    tree.items[p].count += 1;
}

// AT-SPI state bit positions from AtspiStateType.
fn state_bit(bit: i64) -> u64 { return (1 as u64) << bit; }
fn visible_states() -> u64 { return state_bit(25)|state_bit(30); }
fn enabled_states() -> u64 { return state_bit(8)|state_bit(24); }

fn access_widgets(tree: AccessTree&,ui: const f32[:],parent: i64,base: i64) {
    var nodes: InterfaceNode[>..] = [];
    var scope: Exposure[>..] = [];
    interface_nodes(ui,false,nodes);
    interface_scope(nodes,ui,scope);
    var places: i64[>..] = [];
    places.resize(nodes.len,-1);
    var found = false;
    for n,i in nodes {
        if !n.included { continue; }
        let v = ui[n.start-UI_NODE_FLOATS..n.start];
        let a = n.start+n.name;
        let b = a+(v[LANE_UI_NODE_DESCRIPTION_LENGTH] as i64);
        let end = n.start+(v[LANE_UI_NODE_TEXT_LENGTH] as i64);
        let name = access_points(tree,ui[n.start..a]);
        let desc = access_points(tree,ui[a..b]);
        let text = access_points(tree,ui[b..end]);
        let enabled = !scope[i].disabled && !scope[i].blocked;
        var states = visible_states();
        var actions = v[LANE_UI_NODE_ACTIONS] as i64;
        if n.focusable { actions |= 1<<UI_ACTION_FOCUS; }
        if enabled {
            states |= enabled_states();
            if (actions & (1<<UI_ACTION_FOCUS)) != 0 { states |= state_bit(11); }
            if !found && n.focused { tree.focus = tree.items.len; found = true; }
        } else { actions = 0; }
        if n.modal { states |= state_bit(16); }
        if v[LANE_UI_NODE_CHECKED] != 0.0 { states |= state_bit(41); }
        if v[LANE_UI_NODE_CHECKED] == UI_STATE_TRUE as f32 { states |= state_bit(4); }
        if v[LANE_UI_NODE_CHECKED] == UI_STATE_MIXED as f32 { states |= state_bit(32); }
        if v[LANE_UI_NODE_EXPANDED] != 0.0 { states |= state_bit(9); }
        if v[LANE_UI_NODE_EXPANDED] == UI_STATE_TRUE as f32 { states |= state_bit(10); }
        if v[LANE_UI_NODE_SELECTED] != 0.0 { states |= state_bit(22); }
        if v[LANE_UI_NODE_SELECTED] == UI_STATE_TRUE as f32 { states |= state_bit(23); }
        let role = if scope[i].promoted && n.role == UI_ROLE_LIST { 98 } else { ACCESS_ROLES[n.role] };
        let numeric = role == 51 || role == 52 || role == 42 ||
            (actions & ((1<<UI_ACTION_INCREMENT)|(1<<UI_ACTION_DECREMENT)|(1<<UI_ACTION_SET_VALUE))) != 0;
        if numeric && (actions & (1<<UI_ACTION_SET_VALUE)) == 0 { states |= state_bit(43); }
        places[i] = tree.items.len;
        access_add(tree,AccessItem {key:base+n.id,role:role,parent:if n.parent < 0 { parent } else { places[n.parent] },
            ui_role:n.role,promoted:scope[i].promoted,plain:n.role == UI_ROLE_GROUP && b == n.start && !n.interactive,
            name:if n.role == UI_ROLE_TEXT && n.name == 0 { text } else { name },description:desc,text:text,
            states:states,actions:actions,live:v[LANE_UI_NODE_LIVE] as i64,numeric:numeric,
            value:v[LANE_UI_NODE_VALUE],minimum:v[LANE_UI_NODE_MINIMUM],maximum:v[LANE_UI_NODE_MAXIMUM],step:v[LANE_UI_NODE_STEP],
            x:n.x,y:n.y,w:n.w,h:n.h});
    }
}

// Read only complete snapshots published by the local host.
fn access_snapshot(tree: AccessTree&,raw: const u8[:]) -> bool {
    if raw.len < 28 { return false; }
    let title_len = binary::u32le(raw,12) as i64;
    let caption_len = binary::u32le(raw,16) as i64;
    let game_len = binary::u32le(raw,20) as i64;
    let tools_len = binary::u32le(raw,24) as i64;
    let at = 28+title_len+caption_len;
    if at+4*(game_len+tools_len) != raw.len { return false; }
    tree.generation = binary::u32le(raw,0);
    let title = access_string(tree,raw[28..28+title_len]);
    let caption = access_string(tree,raw[28+title_len..at]);
    let states = enabled_states()|visible_states();
    access_add(tree,AccessItem {key:0,role:75,parent:-1,name:title,states:states});
    access_add(tree,AccessItem {key:1,role:23,parent:0,name:title,states:states|state_bit(1)|state_bit(11),
        w:binary::u32le(raw,4) as f32,h:binary::u32le(raw,8) as f32});
    var ui: f32[>..] = [];
    for i in game_len+tools_len { ui.push(binary::f32_of_bits(binary::u32le(raw,at+i*4))); }
    access_widgets(tree,ui[..game_len],1,ACCESS_GAME);
    if caption_len > 0 {
        let label = access_string(tree,"Captions");
        access_add(tree,AccessItem {key:2,role:54,parent:1,name:label,text:caption,description:caption,live:1,states:states});
    }
    if tools_len > 0 {
        let graft = tree.items.len;
        access_add(tree,AccessItem {key:3,role:39,parent:1,states:states});
        access_widgets(tree,ui[game_len..],graft,ACCESS_TOOLS);
    }
    var capacity: i64 = 8;
    while capacity < 2*tree.items.len { capacity *= 2; }
    tree.slots.resize(capacity,-1);
    for item,i in tree.items {
        var slot = item.key & (capacity-1);
        while tree.slots[slot] >= 0 { slot = (slot+1)&(capacity-1); }
        tree.slots[slot] = i;
    }
    tree.items[tree.focus].states |= state_bit(12);
    return true;
}

fn access_index(tree: const AccessTree&,key: i64) -> i64 {
    if tree.slots.len == 0 { return -1; }
    var slot = key & (tree.slots.len-1);
    while tree.slots[slot] >= 0 {
        let i = tree.slots[slot];
        if tree.items[i].key == key { return i; }
        slot = (slot+1)&(tree.slots.len-1);
    }
    return -1;
}
