// Retained instance updates are part of frame validation. Plan all changes
// against the last published scene before committing any of them.
import std;
import packets;
import protocol;
import math_ext;

struct RetainedInst {
    id: u32,
    mesh: i64,
    mat: i64,
    model: Mat4,
    order: i64,
    override_params: bool,
    parameters: f32[4],
}

struct InstanceChange {
    id: u32,
    base: i64,
    slot: i64 = -1,
    remove: bool,
}

struct InstanceMotion {
    draw: i64,
    previous: Mat4,
}

root struct RetainedScene {
    started: bool = false,
    slots: RetainedInst[>..] = [],
    ids: i64[>..] = [],
    order: i64[>..] = [],
    position: i64[>..] = [],
    changes: InstanceChange[>..] = [],
    motions: InstanceMotion[>..] = [],
}

fn retained_clear(scene: RetainedScene&) {
    scene.started = false;
    scene.slots.clear();
    scene.ids.clear();
    scene.order.clear();
    scene.position.clear();
    scene.motions.clear();
}

fn retained_find(scene: const RetainedScene&, id: u32) -> i64 {
    var lo: i64 = 0;
    var hi = scene.ids.len;
    while lo < hi {
        let mid = lo+(hi-lo)/2;
        let slot = scene.ids[mid];
        if scene.slots[slot].id == id { return slot; }
        if scene.slots[slot].id < id { lo = mid+1; }
        else { hi = mid; }
    }
    return -1;
}

fn instance_change(p: const f32[:], at: i64, remove: bool) -> InstanceChange {
    let low = p[at] as! u32;
    let high = p[at+1] as! u32;
    return InstanceChange { id: low|(high<<16), base: at, remove: remove };
}

fn instance_draw(p: const f32[:], change: const InstanceChange&) -> RetainedInst {
    let base = change.base;
    let params = base+LANE_INSTANCE_PARAMETERS;
    var values: f32[4] = [0.0;4];
    if p[params] == 4.0 {
        for j in 4 { values[j] = p[params+1+j]; }
    }
    return RetainedInst {
        id: change.id, mesh: p[base+LANE_INSTANCE_MESH] as! i64,
        mat: p[base+LANE_INSTANCE_MATERIAL] as! i64,
        model: mat4_from_f32(p,base+LANE_INSTANCE_TRANSFORM),
        order: p[base+LANE_INSTANCE_ORDER] as! i64,
        override_params: p[params] == 4.0, parameters: values,
    };
}

// Sorting small indices leaves the transforms in place. Sparse transform
// updates reuse both indices when the membership and order stay the same.
fn retained_index(scene: RetainedScene&, topology: bool) {
    if topology {
        scene.ids.clear();
        scene.order.clear();
        for i in scene.slots.len { scene.ids.push(i); scene.order.push(i); }
        sort(scene.ids) { i,j => scene.slots[i].id < scene.slots[j].id };
    }
    sort(scene.order) { i,j =>
        scene.slots[i].order < scene.slots[j].order ||
        (scene.slots[i].order == scene.slots[j].order && scene.slots[i].id < scene.slots[j].id)
    };
    scene.position.resize(scene.slots.len,0);
    for slot,i in scene.order { scene.position[slot] = i; }
}

fn retained_apply(scene: RetainedScene&, p: const f32[:], lay: const PacketLayout&, err: u8[>..]&) -> bool {
    if !lay.retained_enabled {
        if lay.retained_reset || lay.instances_count != 0 || lay.instance_removals_count != 0 {
            err.append("retained updates require retained_enabled"); return false;
        }
        retained_clear(scene);
        return true;
    }
    if !scene.started && !lay.retained_reset {
        err.append("first retained frame requires a reset"); return false;
    }
    if lay.retained_after > lay.draws_count {
        err.append("retained insertion exceeds immediate draws"); return false;
    }
    scene.changes.clear();
    for i in lay.instance_removals_count {
        scene.changes.push(instance_change(p,lay.instance_removals_start+i*INSTANCE_REMOVAL_FLOATS,true));
    }
    for i in lay.instances_count {
        scene.changes.push(instance_change(p,lay.instances_start+i*INSTANCE_FLOATS,false));
    }
    sort(scene.changes) { a,b => a.id < b.id };
    var total: i64 = if lay.retained_reset { 0 } else { scene.slots.len };
    var topology = lay.retained_reset || lay.instance_removals_count > 0;
    var reorder = false;
    for i in scene.changes.len {
        let change = scene.changes[i];
        if i > 0 && scene.changes[i-1].id == change.id {
            format(err,"duplicate retained instance identity ",change.id);
            return false;
        }
        let slot: i64 = if lay.retained_reset { -1 } else { retained_find(scene,change.id) };
        if change.remove {
            if slot < 0 { format(err,"removing unknown retained instance ",change.id); return false; }
            total -= 1;
        } else if slot < 0 {
            total += 1;
            topology = true;
        } else if scene.slots[slot].order != (p[change.base+LANE_INSTANCE_ORDER] as! i64) {
            reorder = true;
        }
        scene.changes[i].slot = slot;
    }
    if total+lay.draws_count > MAX_DRAWS { err.append("too many resolved draws"); return false; }

    // Nothing below can reject. A removed slot cannot be targeted twice,
    // so compact after all lookups against the old indices are complete.
    scene.motions.clear();
    if lay.retained_reset { retained_clear(scene); }
    scene.started = true;
    for change in scene.changes {
        if change.slot < 0 { continue; }
        if change.remove {
            scene.slots[change.slot].order = -1;
        } else {
            let item = instance_draw(p,change);
            let old = scene.slots[change.slot].model;
            for k in 16 {
                if old.m[k] != item.model.m[k] {
                    scene.motions.push(InstanceMotion { draw: change.id as i64, previous: old });
                    break;
                }
            }
            scene.slots[change.slot] = item;
        }
    }
    if lay.instance_removals_count > 0 {
        var kept: i64 = 0;
        for i in scene.slots.len {
            if scene.slots[i].order < 0 { continue; }
            if kept != i { scene.slots[kept] = scene.slots[i]; }
            kept += 1;
        }
        while scene.slots.len > kept { let _ = scene.slots.pop(); }
    }
    for change in scene.changes {
        if change.slot < 0 { scene.slots.push(instance_draw(p,change)); }
    }
    if topology || reorder { retained_index(scene,topology); }
    if scene.motions.len > 0 {
        // Motions are ordered by resolved draw, just like explicit ones.
        for i in scene.motions.len {
            let slot = retained_find(scene,scene.motions[i].draw as u32);
            scene.motions[i].draw = lay.retained_after+scene.position[slot];
        }
        sort(scene.motions) { a,b => a.draw < b.draw };
    }
    return true;
}

fn validate_scene(scene: RetainedScene&, p: const f32[:], schema: i64,
                  cat: const Catalog&, err: u8[>..]&) -> PacketLayout {
    var lay = validate_render_packet(p,schema,cat,err);
    if lay.valid && lay.state_lanes != 0 {
        err.append("program frame must keep its state inside the guest");
        lay.valid = false;
    }
    if lay.valid && !retained_apply(scene,p,lay,err) { lay.valid = false; }
    return lay;
}
