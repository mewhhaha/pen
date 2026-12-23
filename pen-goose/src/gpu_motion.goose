// Previous transforms for immediate draws. A game that sends its scene as
// plain draws gives no motion records, so temporal passes would reproject a
// moving object as if it stood still and smear it across the background.
// Match each draw to the last picture's by mesh, material and order.
import std;
import binary;
import dictionary;
import packets;
import protocol;
import retained_scene;
import scene_data;
import math_ext;

struct DrawGroup {
    before: i64 = 0, now: i64 = 0, first: i64 = -1, last: i64 = -1,
}

fn draw_key(row: const f32[:]) -> u64 {
    return ((row[LANE_DRAW_MESH] as! u64) << 32) | (row[LANE_DRAW_MATERIAL] as! u64);
}

fn placed_key(key: u64, model: const f32[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325 ^ key;
    for value in model { h = (h ^ (binary::bits_of_f32(value) as u64))*0x100000001b3; }
    return h;
}

// Fill `out` with the draws that moved, as indices into the packet's draws.
// A group that gained or lost members has no reliable order, so only the
// camera moves it. Remember this picture's transforms for the next one.
fn moved_draws(old_keys: u64[>..]&, old_models: f32[>..]&, p: const f32[:], lay: const PacketLayout&, valid: bool,
               out: InstanceMotion[>..]&) {
    let n = lay.draws_count;
    var keys: u64[>..] = [];
    var models: f32[>..] = [];
    for i in n {
        let row = p[lay.draws_start+i*DRAW_FLOATS..lay.draws_start+(i+1)*DRAW_FLOATS];
        keys.push(draw_key(row));
        models.append(row[LANE_DRAW_TRANSFORM..LANE_DRAW_TRANSFORM+16]);
    }
    if valid && old_keys.len > 0 && models[..] != old_models[..] {
        var groups = dictionary<u64,DrawGroup> {};
        var placed = dictionary<u64,bool> {};
        var next: i64[>..] = [];
        for key,i in old_keys {
            next.push(-1);
            var group .= groups.get_or_insert(key,DrawGroup {});
            group.before += 1;
            if group.first < 0 { group.first = i; } else { next[group.last] = i; }
            group.last = i;
            let _ = placed.insert(placed_key(key,old_models[16*i..16*i+16]),true);
        }
        for key in keys {
            var group .= groups.get_or_insert(key,DrawGroup {});
            group.now += 1;
        }
        for key,i in keys {
            var group .= groups.get_or_insert(key,DrawGroup {});
            let from = group.first;
            if group.before != group.now { continue; }
            group.first = next[from];
            let now = models[16*i..16*i+16];
            // Still where one of its kind stood, even if the order changed.
            if now == old_models[16*from..16*from+16] || placed.contains(placed_key(key,now)) { continue; }
            out.push(InstanceMotion { draw: i, previous: mat4_from_f32(old_models,16*from) });
        }
    }
    old_keys.clear();
    old_keys.append(keys);
    old_models.clear();
    old_models.append(models);
}
