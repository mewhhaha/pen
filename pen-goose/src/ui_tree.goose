// Decode copied, validated UI lanes in wire order. The audit uses
// the first visible occurrence of an ID. The accessibility tree
// reserves the first occurrence even when the node is hidden.
import std;
import packets;

struct InterfaceNode {
    id: i64, role: i64, parent: i64, start: i64, name: i64,
    spoken: bool, included: bool, interactive: bool, focusable: bool, focused: bool, modal: bool,
    x: f32, y: f32, w: f32, h: f32,
}

fn interface_nodes(ui: const f32[:],first_visible: bool,nodes: InterfaceNode[>..]&) {
    // Parent references are one-based indices into the original packet.
    var ids: i64[>..] = [];
    var capacity: i64 = 8;
    while capacity < 2*(ui.len/UI_NODE_FLOATS) && capacity < 2*MAX_UI_NODES { capacity *= 2; }
    ids.resize(capacity,-1);
    var at: i64 = 0;
    while at < ui.len {
        let id = ui[at+LANE_UI_NODE_ID] as! i64;
        var parent = (ui[at+LANE_UI_NODE_PARENT] as! i64)-1;
        if parent >= nodes.len { parent = -1; }
        var keep = ui[at+LANE_UI_NODE_HIDDEN] == 0.0 && (parent < 0 || nodes[parent].included);
        if keep || !first_visible {
            var slot = id & (capacity-1);
            while ids[slot] != -1 && ids[slot] != id { slot = (slot+1)&(capacity-1); }
            keep = keep && ids[slot] == -1;
            ids[slot] = id;
        }
        let length = ui[at+LANE_UI_NODE_TEXT_LENGTH] as! i64;
        let name = ui[at+LANE_UI_NODE_NAME_LENGTH] as! i64;
        let description = ui[at+LANE_UI_NODE_DESCRIPTION_LENGTH] as! i64;
        let focusable = ui[at+LANE_UI_NODE_FOCUSABLE] != 0.0;
        nodes.push(InterfaceNode {
            id:id, role:ui[at+LANE_UI_NODE_ROLE] as! i64, parent:parent, start:at+UI_NODE_FLOATS, name:name,
            spoken:name != 0 || length > name+description, included:keep,
            interactive:focusable || ui[at+LANE_UI_NODE_ACTIONS] != 0.0, focusable:focusable,
            focused:ui[at+LANE_UI_NODE_FOCUSED] != 0.0, modal:ui[at+LANE_UI_NODE_MODAL] != 0.0,
            x:ui[at+LANE_UI_NODE_X], y:ui[at+LANE_UI_NODE_Y], w:ui[at+LANE_UI_NODE_WIDTH], h:ui[at+LANE_UI_NODE_HEIGHT],
        });
        at += UI_NODE_FLOATS+length;
    }
}
