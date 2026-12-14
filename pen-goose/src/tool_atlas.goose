// Private timeline thumbnails and mesh previews for the checkout console.
// Only the slot and the timeline position cross the service boundary.
import std;
import math;
import math_ext;
import protocol;
import packets;
import asset_data;
import assets;
import render;
import texture;

const SLOT_W: i64 = 128;
const SLOT_H: i64 = 80;
const SLOT_COLS: i64 = 8;
const SLOT_COUNT: i64 = 64;
const TIMELINE_SLOTS: i64 = 16;

struct ToolPreview {
    kind: i64,
    index: i64,
    other: i64,
    slot: i64,
    drawn: bool = false,
}

struct ToolPicture {
    position: i64,
    slot: i64,
}

root struct ToolAtlas {
    material: i64 = -1,
    taking: bool = false,
    pictures: ToolPicture[>..] = [],
    previews: ToolPreview[>..] = [],
    pixels: u8[>..] = [],
    info: TextureInfo = TextureInfo {},
    revision: i64 = 0,
    opened: i64 = 0,
    written: i64[64] = [0;64],
}

fn atlas_reset(a: ToolAtlas&) {
    a.pixels.clear();
    a.pictures.clear();
    a.info = TextureInfo {};
    for &p in a.previews { p.drawn = false; }
    a.revision += 1;
}

fn atlas_request(a: ToolAtlas&, request: const f32[:], reply: f32[>..]&) -> bool {
    let index,b = whole_nonneg(request[4]);
    if request[2] == DEVTOOLS_OP_PICTURES as f32 {
        if b && index != a.material {
            a.material = index;
            atlas_reset(a);
        }
        a.taking = request[3] == 1.0 && a.material >= 0;
        reply[2] = a.pictures.len as f32;
        for pic in a.pictures { reply.push(pic.slot as f32); reply.push(pic.position as f32); }
        return true;
    }
    let kind,k = whole_nonneg(request[3]);
    let other,c = whole_nonneg(request[5]);
    let slot,d = whole_nonneg(request[6]);
    if !k || !b || !c || !d || a.material < 0 || slot < TIMELINE_SLOTS || slot >= SLOT_COUNT ||
       kind > DEVTOOLS_ASSET_MATERIAL { return false; }
    let asked = ToolPreview {kind:kind,index:index,other:other,slot:slot};
    for &p in a.previews {
        if p.slot != slot { continue; }
        if p.kind != kind || p.index != index || p.other != other { p = asked; }
        if p.drawn { reply[2] = 1.0; }
        return true;
    }
    a.previews.push(asked);
    return true;
}

fn atlas_open(a: ToolAtlas&, dir: const u8[:], store: AssetStore&) -> bool {
    if a.info.levels > 0 { return true; }
    if a.material < 0 || a.material >= store.materials.len { return false; }
    let id = store.materials[a.material].texture_id;
    if id < 0 || id >= store.textures.len { return false; }
    ensure_texture_loaded(dir,store,id);
    let tex = store.textures[id];
    if tex.levels == 0 || tex.channels != 4 || tex.compression != 0 ||
       tex.width < SLOT_W*SLOT_COLS || tex.height < SLOT_H*(SLOT_COUNT/SLOT_COLS) { return false; }
    let start = tex.offsets[0];
    a.pixels.append(store.pixels[start..start+tex.width*tex.height*4]);
    a.info = tex;
    a.info.offsets[0] = 0;
    a.info.levels = 1;
    a.revision += 1;
    a.opened = a.revision;
    return true;
}

// The headless texture already carries display-encoded colors. Bilinear
// blits in a UNORM target round to bytes at each successive halving.
fn atlas_resize(src: const u8[:], w: i64, h: i64, dest: u8[:], width: i64, height: i64) {
    for y in height {
        let y0,y1,ty = sample_axis((y+0.5)/height,h);
        for x in width {
            let x0,x1,tx = sample_axis((x+0.5)/width,w);
            for c in 4 {
                let top = src[(y0*w+x0)*4+c]*(1.0-tx) + src[(y0*w+x1)*4+c]*tx;
                let bottom = src[(y1*w+x0)*4+c]*(1.0-tx) + src[(y1*w+x1)*4+c]*tx;
                dest[(y*width+x)*4+c] = display_u8((top*(1.0-ty)+bottom*ty)/255.0);
            }
        }
    }
}

fn atlas_put(a: ToolAtlas&, slot: i64, image: const u8[:], width: i64, height: i64) {
    let factor = min_f64((SLOT_W as f64)/width,(SLOT_H as f64)/height);
    let goal_w = max(1,min(SLOT_W,(factor*width+0.5) as! i64));
    let goal_h = max(1,min(SLOT_H,(factor*height+0.5) as! i64));
    var w = width;
    var h = height;
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    // Reserve each buffer for its largest pass before borrowing either.
    let goal = goal_w*goal_h*4;
    second.resize(max(goal,(w/2)*(h/2)*4),0);
    if w > 2*goal_w && h > 2*goal_h { first.resize(max(goal,(w/4)*(h/4)*4),0); }
    var from: u8[>..]& = first;
    var to: u8[>..]& = second;
    loop {
        let halve = w > 2*goal_w && h > 2*goal_h;
        let nw = if halve { w/2 } else { goal_w };
        let nh = if halve { h/2 } else { goal_h };
        if w == width { atlas_resize(image,w,h,to,nw,nh); }
        else { atlas_resize(from,w,h,to,nw,nh); }
        if !halve { break; }
        w = nw; h = nh;
        let old: u8[>..]& = from;
        from .= to;
        to .= old;
    }
    let left = (SLOT_W-goal_w)/2;
    let top = (SLOT_H-goal_h)/2;
    let x = (slot%SLOT_COLS)*SLOT_W;
    let y = (slot/SLOT_COLS)*SLOT_H;
    for row in SLOT_H {
        let dest = ((y+row)*a.info.width+x)*4;
        for col in SLOT_W {
            let p = dest+col*4;
            if row >= top && row < top+goal_h && col >= left && col < left+goal_w {
                let at = ((row-top)*goal_w+col-left)*4;
                for i in 4 { a.pixels[p+i] = to[at+i]; }
            } else {
                a.pixels[p] = 0; a.pixels[p+1] = 0; a.pixels[p+2] = 0; a.pixels[p+3] = 255;
            }
        }
    }
    a.revision += 1;
    a.written[slot] = a.revision;
}

fn atlas_capture(a: ToolAtlas&, position: i64, image: const Framebuffer&) {
    var used: bool[16] = [false;16];
    var kept: i64 = 0;
    for pic in a.pictures {
        if pic.position == position { continue; }
        used[pic.slot] = true;
        a.pictures[kept] = pic;
        kept += 1;
    }
    var slot: i64 = 0;
    if kept == TIMELINE_SLOTS {
        slot = a.pictures[0].slot;
        kept -= 1;
        for i in kept { a.pictures[i] = a.pictures[i+1]; }
    } else {
        while used[slot] { slot += 1; }
    }
    a.pictures.resize(kept,ToolPicture {0,0});
    atlas_put(a,slot,image.rgba,image.width,image.height);
    a.pictures.push(ToolPicture {position,slot});
}
