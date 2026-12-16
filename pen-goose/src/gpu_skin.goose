// Palette construction happens in packet order, before batching and
// material sorting. Targets in insets count from the start of that inset.
import std;
import packets;
import protocol;
import animation;
import asset_data;
import gpu;
import gpu_wire;
import gpu_velocity;

struct PaletteFrames {
    epoch: i64 = 0,
    slot: i64 = 0,
    buffers: u32[2] = [0;2],
    capacity: i64[2] = [0;2],
}

fn draw_offsets(p: const f32[:], lay: const PacketLayout&, offsets: i64[:]) {
    offsets[0] = 0;
    offsets[1] = lay.draws_count;
    for i in lay.insets_count {
        offsets[i+2] = offsets[i+1]+(p[lay.insets_start+i*INSET_FLOATS+LANE_INSET_DRAWS] as! i64);
    }
}

fn mesh_at_draw(p: const f32[:], lay: const PacketLayout&, draw: i64) -> i64 {
    let at = if draw < lay.draws_count { lay.draws_start+draw*DRAW_FLOATS }
             else { lay.inset_draws_start+(draw-lay.draws_count)*DRAW_FLOATS };
    return p[at+LANE_DRAW_MESH] as! i64;
}

// Linked lists in the original submission order. Inserting in reverse
// needs one pass over the records and avoids a scan for every draw.
fn target_lists(p: const f32[:], offsets: const i64[:], first: i64, count: i64, stride: i64,
                inset_lane: i64, draw_lane: i64, head: i64[:], next: i64[>..]&) {
    next.resize(count,0);
    for reverse in count {
        let i = count-1-reverse;
        let at = first+i*stride;
        let inset = p[at+inset_lane] as! i64;
        if inset+1 >= offsets.len { continue; }
        let draw = offsets[inset]+(p[at+draw_lane] as! i64);
        next[i] = head[draw];
        head[draw] = i;
    }
}

const IDENTITY_JOINT: f32[16] = [
    1.0,0.0,0.0,0.0, 0.0,1.0,0.0,0.0, 0.0,0.0,1.0,0.0, 0.0,0.0,0.0,1.0,
];

fn joint_palette(g: GpuFrame&, frames: PaletteFrames&, palettes: SkinSlot[>..]&, assets: const AssetStore&,
                 p: const f32[:], lay: const PacketLayout&, layout: u32, groups: u32[>..]&) -> bool {
    frames.epoch += 1;
    frames.slot = 0;
    let poses = p[HDR_POSE_COUNT] as! i64;
    if poses == 0 && lay.bones_count == 0 { return true; }
    let draws = lay.draws_count+lay.inset_draws_count;
    let base = lay.emitters_start-poses*POSE_FLOATS;
    var offsets: i64[MAX_INSETS+2] = [0;MAX_INSETS+2];
    draw_offsets(p,lay,offsets);
    var first_pose: i64[>..] = [];
    var first_bone: i64[>..] = [];
    var next_pose: i64[>..] = [];
    var next_bone: i64[>..] = [];
    first_pose.resize(draws,-1);
    first_bone.resize(draws,-1);
    target_lists(p,offsets[..lay.insets_count+2],base,poses,POSE_FLOATS,LANE_POSE_INSET,LANE_POSE_DRAW,first_pose,next_pose);
    target_lists(p,offsets[..lay.insets_count+2],lay.bones_start,lay.bones_count,BONE_MATRIX_FLOATS,
                 LANE_BONE_MATRIX_INSET,LANE_BONE_MATRIX_DRAW,first_bone,next_bone);
    let frame = frames.epoch%2;
    if frames.buffers[frame] == 0 { frames.buffers[frame] = g_id(g); }
    let buffer = frames.buffers[frame];
    if palettes.len < draws { palettes.resize(draws,SkinSlot {}); }
    groups.resize(draws,0);
    var layers: PoseLayer[>..] = [];
    var bones: f32[>..] = [];
    for draw in draws {
        if first_pose[draw] < 0 && first_bone[draw] < 0 { continue; }
        let mesh = mesh_at_draw(p,lay,draw);
        let rec = assets.meshes[mesh];
        if rec.joints < 0 || rec.rig < 0 || rec.rig_bytes == 0 { continue; }
        let raw = assets.rigs[rec.rig..rec.rig+rec.rig_bytes];
        let n = rig_joint_count(raw);
        let start = (bones.len+63)/64*64;
        let end = start+n*16;
        if end > 33554432 { return false; }
        layers.clear();
        var index = first_pose[draw];
        while index >= 0 {
            let at = base+index*POSE_FLOATS;
            layers.push(PoseLayer { clip: p[at+LANE_POSE_CLIP] as! i64,
                                    time: p[at+LANE_POSE_TIME], weight: p[at+LANE_POSE_WEIGHT] });
            index = next_pose[index];
        }
        if layers.len > 0 {
            bones.resize(end,0.0);
            animation_palette(raw,layers,bones[start..end]);
        } else { bones.resize(start,0.0); }
        // A full explicit palette normally arrives in joint order. Copy
        // each submitted matrix once and fill only gaps with identities.
        // Repeated or out-of-order joints still override previous values.
        index = first_bone[draw];
        while index >= 0 {
            let at = lay.bones_start+index*BONE_MATRIX_FLOATS;
            let joint = p[at+LANE_BONE_MATRIX_JOINT] as! i64;
            if joint < n {
                let dest = start+joint*16;
                let src = at+LANE_BONE_MATRIX_MATRIX;
                while bones.len < dest { bones.append(IDENTITY_JOINT); }
                if bones.len == dest { bones.append(p[src..src+16]); }
                else { copy_from(bones[dest..dest+16],p[src..src+16]); }
            }
            index = next_bone[index];
        }
        while bones.len < end { bones.append(IDENTITY_JOINT); }
        var slot = palettes[draw];
        frames.slot = frame;
        if slot.groups[frame] == 0 { slot.groups[frame] = g_id(g); }
        slot.before = slot.now;
        slot.now = SkinRange { buffer: buffer, offset: (start*4) as u32, size: (n*64) as u32,
                               epoch: frames.epoch, mesh: mesh };
        palettes[draw] = slot;
        groups[draw] = slot.groups[frame];
    }
    if bones.len == 0 { return true; }
    if bones.len > frames.capacity[frame] {
        let size = max(bones.len,min(2*frames.capacity[frame],33554432));
        frames.capacity[frame] = size;
        g_words(g,[G_BUFFER,buffer,(size*4) as u32,G_BUF_STORAGE]);
    }
    g_upload(g,buffer,0,bytes_of(bones[..]));
    for group,i in groups {
        if group != 0 {
            let range = palettes[i].now;
            let old = palettes[i].bound[frame];
            if old.offset == range.offset && old.size == range.size &&
               palettes[i].capacities[frame] == frames.capacity[frame] { continue; }
            palettes[i].bound[frame] = range;
            palettes[i].capacities[frame] = frames.capacity[frame];
            g_words(g,[G_GROUP,group,layout,1,0,buffer,range.offset,range.size]);
        }
    }
    return true;
}
