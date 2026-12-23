// Previous transforms for immediate draws. A game that sends its scene as
// plain draws gives no motion records, so temporal passes would reproject a
// moving object as if it stood still and smear it across the background.
// Match each draw to the last picture's by mesh, material, place and order.
import std;
import binary;
import dictionary;
import packets;
import protocol;
import retained_scene;
import scene_data;
import gpu_draw;
import math_ext;

struct DrawGroup {
    before: i64 = 0, now: i64 = 0, first: i64 = -1, seen: i64 = 0,
}

// Compare every pair in small groups, and only the neighbours in large ones.
const MOTION_PAIRS: i64 = 16;

fn draw_key(row: const f32[:]) -> u64 {
    return ((row[LANE_DRAW_MESH] as! u64) << 32) | (row[LANE_DRAW_MATERIAL] as! u64);
}

fn placed_key(key: u64, model: const f32[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325 ^ key;
    for value in model { h = (h ^ (binary::bits_of_f32(value) as u64))*0x100000001b3; }
    return h;
}

fn take_placed(placed: dictionary<u64,i64>&, key: u64) -> bool {
    let left = placed.get(key);
    if !left || left <= 0 { return false; }
    let _ = placed.insert(key,left-1);
    return true;
}

fn model_gap(a: const f32[:], b: const f32[:]) -> f32 {
    let x = a[12]-b[12];
    let y = a[13]-b[13];
    let z = a[14]-b[14];
    return x*x+y*y+z*z;
}

// A jump beyond the object's own radius, and wide on the screen, is a
// respawn or a wrap around the scene rather than motion.
fn plausible(now: const f32[:], gap: f32, radius: f32, eye: const f64[:]) -> bool {
    var size: f32 = 0.0;
    for k in 3 { size = max(size,now[4*k]*now[4*k]+now[4*k+1]*now[4*k+1]+now[4*k+2]*now[4*k+2]); }
    var away: f32 = 0.0;
    for k in 3 { let d = now[12+k]-(eye[12+k] as! f32); away += d*d; }
    return gap <= radius*radius*size || gap <= 0.01*away;
}

// Fill `out` with the draws that moved, as indices into the packet's draws.
// First set aside whatever stands where one of its kind stood. The rest pair
// up in order, if as many are left on both sides and no other candidate is
// nearer. Without a sure match only the camera moves a draw. Remember this
// picture's transforms for the next one.
fn moved_draws(old_keys: u64[>..]&, old_models: f32[>..]&, p: const f32[:], lay: const PacketLayout&,
               meshes: const MeshBuffers[:], valid: bool, out: InstanceMotion[>..]&) {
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
        var stood = dictionary<u64,i64> {};
        var stands = dictionary<u64,i64> {};
        for key,i in old_keys {
            var count .= stood.get_or_insert(placed_key(key,old_models[16*i..16*i+16]),0);
            count += 1;
        }
        for key,i in keys {
            var count .= stands.get_or_insert(placed_key(key,models[16*i..16*i+16]),0);
            count += 1;
        }
        // The unmatched draws of each side.
        var left: i64[>..] = [];
        var moved: i64[>..] = [];
        for key,i in old_keys {
            if take_placed(stands,placed_key(key,old_models[16*i..16*i+16])) { continue; }
            left.push(i);
            var group .= groups.get_or_insert(key,DrawGroup {});
            group.before += 1;
        }
        for key,i in keys {
            if take_placed(stood,placed_key(key,models[16*i..16*i+16])) { continue; }
            moved.push(i);
            var group .= groups.get_or_insert(key,DrawGroup {});
            group.now += 1;
        }
        // Lay the groups' earlier draws out one after another.
        var order: i64[>..] = [];
        order.resize(left.len,0);
        var used: i64 = 0;
        for i in left {
            var group .= groups.get_or_insert(old_keys[i],DrawGroup {});
            if group.first < 0 { group.first = used; used += group.before; }
            order[group.first+group.seen] = i;
            group.seen += 1;
        }
        let view = mat4_from_f32(p,HDR_VIEW);
        let eye = mat4_inverse(view);
        for i in moved {
            var group .= groups.get_or_insert(keys[i],DrawGroup {});
            if group.before != group.now { continue; }
            let k = group.before-group.seen;
            group.seen -= 1;
            let now = models[16*i..16*i+16];
            let from = order[group.first+k];
            let gap = model_gap(now,old_models[16*from..16*from+16]);
            let all = group.before <= MOTION_PAIRS;
            let mesh = (keys[i] >> 32) as i64;
            let radius: f32 = if mesh < meshes.len { meshes[mesh].sphere[3] } else { 0.0 };
            var sure = plausible(now,gap,radius,eye.m[..]);
            for j in (if all { 0 } else { max(k-1,0) })..(if all { group.before } else { min(k+2,group.before) }) {
                let other = order[group.first+j];
                if model_gap(now,old_models[16*other..16*other+16]) < gap { sure = false; break; }
            }
            if sure { out.push(InstanceMotion { draw: i, previous: mat4_from_f32(old_models,16*from) }); }
        }
    }
    old_keys.clear();
    old_keys.append(keys);
    old_models.clear();
    old_models.append(models);
}
