// Pure-Goose headless 2D & 3D software renderer for Pen render packets.
// Renders sky/clear background, 3D Z-buffered meshes (draws + retained instances +
// insets) with directional/ambient/point lighting & fog, and anti-aliased SDF 2D sprites.
import std;
import math;
import math_ext;
import protocol;
import packets;
import assets;
import texture;

root struct Framebuffer {
    width: i64 = 0,
    height: i64 = 0,
    rgba: u8[>..] = [],
    depth: f32[>..] = [],
}

fn fb_init(fb: Framebuffer&, w: i64, h: i64) {
    fb.width = w;
    fb.height = h;
    fb.rgba.resize(w * h * 4, 0);
    fb.depth.resize(w * h, 1.0);
}

// Retained instance slot table (tracks incremental instance updates/removals).
struct RetainedInst {
    id_lo: u32,
    id_hi: u32,
    mesh: i64,
    mat: i64,
    model: Mat4,
    has_tint: bool,
    tint_r: f64,
    tint_g: f64,
    tint_b: f64,
    alive: bool,
}

root struct RetainedScene {
    slots: RetainedInst[>..] = [],
}

fn retained_apply(scene: RetainedScene&, packet: const f32[:], lay: const PacketLayout&) {
    if !lay.retained_enabled || lay.retained_reset {
        scene.slots.clear();
    }
    if !lay.retained_enabled { return; }
    // Apply removals
    for i in lay.instance_removals_count {
        let base = lay.instance_removals_start + i * INSTANCE_REMOVAL_FLOATS;
        let lo = (packet[base + LANE_INSTANCE_REMOVAL_ID_LOW] as! i64) as! u32;
        let hi = (packet[base + LANE_INSTANCE_REMOVAL_ID_HIGH] as! i64) as! u32;
        for &s in scene.slots {
            if s.alive && s.id_lo == lo && s.id_hi == hi {
                s.alive = false;
            }
        }
    }
    // Apply upserts
    for i in lay.instances_count {
        let base = lay.instances_start + i * INSTANCE_FLOATS;
        let lo = (packet[base + LANE_INSTANCE_ID_LOW] as! i64) as! u32;
        let hi = (packet[base + LANE_INSTANCE_ID_HIGH] as! i64) as! u32;
        let mesh = packet[base + LANE_INSTANCE_MESH] as! i64;
        let mat = packet[base + LANE_INSTANCE_MATERIAL] as! i64;
        let model = mat4_from_f32(packet, base + LANE_INSTANCE_TRANSFORM);
        let pcnt = packet[base + LANE_INSTANCE_PARAMETERS] as! i64;
        let has_t = pcnt == 4;
        let tr: f64 = if has_t { packet[base + LANE_INSTANCE_PARAMETERS + 1] } else { 1.0 };
        let tg: f64 = if has_t { packet[base + LANE_INSTANCE_PARAMETERS + 2] } else { 1.0 };
        let tb: f64 = if has_t { packet[base + LANE_INSTANCE_PARAMETERS + 3] } else { 1.0 };
        var updated = false;
        for &s in scene.slots {
            if s.alive && s.id_lo == lo && s.id_hi == hi {
                s.mesh = mesh; s.mat = mat; s.model = model;
                s.has_tint = has_t; s.tint_r = tr; s.tint_g = tg; s.tint_b = tb;
                updated = true;
                break;
            }
        }
        if !updated {
            scene.slots.push(RetainedInst {
                id_lo: lo, id_hi: hi, mesh: mesh, mat: mat, model: model,
                has_tint: has_t, tint_r: tr, tint_g: tg, tint_b: tb, alive: true,
            });
        }
    }
}

fn edge_fn(ax: f64, ay: f64, bx: f64, by: f64, px: f64, py: f64) -> f64 {
    return (px - ax) * (by - ay) - (py - ay) * (bx - ax);
}

fn raster_triangle(
    fb: Framebuffer&,
    vp_x0: i64, vp_y0: i64, vp_x1: i64, vp_y1: i64,
    x0: f64, y0: f64, z0: f64, r0: f64, g0: f64, b0: f64,
    x1: f64, y1: f64, z1: f64, r1: f64, g1: f64, b1: f64,
    x2: f64, y2: f64, z2: f64, r2: f64, g2: f64, b2: f64,
) {
    let area = edge_fn(x0, y0, x1, y1, x2, y2);
    if abs_f64(area) < 1.0e-5 { return; }
    let inv_area = 1.0 / area;

    var min_x = floor(min_f64(x0, min_f64(x1, x2))) as! i64;
    var max_x = ceil(max_f64(x0, max_f64(x1, x2))) as! i64;
    var min_y = floor(min_f64(y0, min_f64(y1, y2))) as! i64;
    var max_y = ceil(max_f64(y0, max_f64(y1, y2))) as! i64;
    if min_x < vp_x0 { min_x = vp_x0; }
    if min_y < vp_y0 { min_y = vp_y0; }
    if max_x >= vp_x1 { max_x = vp_x1 - 1; }
    if max_y >= vp_y1 { max_y = vp_y1 - 1; }
    if min_x > max_x || min_y > max_y { return; }

    let w = fb.width;
    for py in min_y..(max_y + 1) {
        let cy = (py as f64) + 0.5;
        let row_off = py * w;
        for px in min_x..(max_x + 1) {
            let cx = (px as f64) + 0.5;
            let w0 = edge_fn(x1, y1, x2, y2, cx, cy) * inv_area;
            let w1 = edge_fn(x2, y2, x0, y0, cx, cy) * inv_area;
            let w2 = edge_fn(x0, y0, x1, y1, cx, cy) * inv_area;
            if w0 >= 0.0 && w1 >= 0.0 && w2 >= 0.0 {
                let z = (w0 * z0 + w1 * z1 + w2 * z2) as! f32;
                if z >= 0.0 && z <= 1.0 {
                    let idx = row_off + px;
                    if z < fb.depth[idx] {
                        fb.depth[idx] = z;
                        let cr = w0 * r0 + w1 * r1 + w2 * r2;
                        let cg = w0 * g0 + w1 * g1 + w2 * g2;
                        let cb = w0 * b0 + w1 * b1 + w2 * b2;
                        let o = idx * 4;
                        fb.rgba[o] = linear_to_srgb_u8(cr);
                        fb.rgba[o + 1] = linear_to_srgb_u8(cg);
                        fb.rgba[o + 2] = linear_to_srgb_u8(cb);
                        fb.rgba[o + 3] = 255;
                    }
                }
            }
        }
    }
}

fn draw_mesh_3d(
    fb: Framebuffer&,
    assets: const AssetStore&,
    mesh_idx: i64,
    mat_idx: i64,
    model: const Mat4&,
    vp: const Mat4&,
    ambient: Vec3,
    light_dir: Vec3,
    light_col: Vec3,
    vp_x: f64, vp_y: f64, vp_w: f64, vp_h: f64,
    vp_x0: i64, vp_y0: i64, vp_x1: i64, vp_y1: i64,
) {
    if mesh_idx < 0 || mesh_idx >= assets.meshes.len { return; }
    let mesh = assets.meshes[mesh_idx];
    if !mesh.loaded || mesh.idx_count < 3 { return; }
    var mat = MaterialRec { r: 0.75, g: 0.75, b: 0.75, a: 1.0, lit: true, loaded: false };
    if mat_idx >= 0 && mat_idx < assets.materials.len {
        mat = assets.materials[mat_idx];
    }
    let mvp = mat4_mul(vp, model);
    let ldir = v3_norm(v3(-light_dir.x, -light_dir.y, -light_dir.z));

    let tris = mesh.idx_count / 3;
    for t in tris {
        let i0 = assets.indices[mesh.idx_start + t * 3] as i64;
        let i1 = assets.indices[mesh.idx_start + t * 3 + 1] as i64;
        let i2 = assets.indices[mesh.idx_start + t * 3 + 2] as i64;
        if i0 >= mesh.vert_count || i1 >= mesh.vert_count || i2 >= mesh.vert_count { continue; }

        let p0 = v3(assets.positions[mesh.pos_start + i0 * 3], assets.positions[mesh.pos_start + i0 * 3 + 1], assets.positions[mesh.pos_start + i0 * 3 + 2]);
        let p1 = v3(assets.positions[mesh.pos_start + i1 * 3], assets.positions[mesh.pos_start + i1 * 3 + 1], assets.positions[mesh.pos_start + i1 * 3 + 2]);
        let p2 = v3(assets.positions[mesh.pos_start + i2 * 3], assets.positions[mesh.pos_start + i2 * 3 + 1], assets.positions[mesh.pos_start + i2 * 3 + 2]);

        let c0 = mat4_mul_v4(mvp, p0.x, p0.y, p0.z, 1.0);
        let c1 = mat4_mul_v4(mvp, p1.x, p1.y, p1.z, 1.0);
        let c2 = mat4_mul_v4(mvp, p2.x, p2.y, p2.z, 1.0);
        // Simple near-plane cull
        if c0.w <= 0.01 || c1.w <= 0.01 || c2.w <= 0.01 { continue; }

        let sx0 = vp_x + ((c0.x / c0.w) * 0.5 + 0.5) * vp_w;
        let sy0 = vp_y + (0.5 - (c0.y / c0.w) * 0.5) * vp_h;
        let sz0 = c0.z / c0.w;

        let sx1 = vp_x + ((c1.x / c1.w) * 0.5 + 0.5) * vp_w;
        let sy1 = vp_y + (0.5 - (c1.y / c1.w) * 0.5) * vp_h;
        let sz1 = c1.z / c1.w;

        let sx2 = vp_x + ((c2.x / c2.w) * 0.5 + 0.5) * vp_w;
        let sy2 = vp_y + (0.5 - (c2.y / c2.w) * 0.5) * vp_h;
        let sz2 = c2.z / c2.w;

        // Compute world normals & vertex lighting
        var n0 = v3(0.0, 1.0, 0.0);
        var n1 = v3(0.0, 1.0, 0.0);
        var n2 = v3(0.0, 1.0, 0.0);
        if mesh.has_normals {
            n0 = v3_norm(mat4_mul_dir(model, v3(assets.normals[mesh.norm_start + i0 * 3], assets.normals[mesh.norm_start + i0 * 3 + 1], assets.normals[mesh.norm_start + i0 * 3 + 2])));
            n1 = v3_norm(mat4_mul_dir(model, v3(assets.normals[mesh.norm_start + i1 * 3], assets.normals[mesh.norm_start + i1 * 3 + 1], assets.normals[mesh.norm_start + i1 * 3 + 2])));
            n2 = v3_norm(mat4_mul_dir(model, v3(assets.normals[mesh.norm_start + i2 * 3], assets.normals[mesh.norm_start + i2 * 3 + 1], assets.normals[mesh.norm_start + i2 * 3 + 2])));
        } else {
            let wp0 = mat4_mul_point(model, p0);
            let wp1 = mat4_mul_point(model, p1);
            let wp2 = mat4_mul_point(model, p2);
            let fn_ = v3_norm(v3_cross(v3_sub(wp1, wp0), v3_sub(wp2, wp0)));
            n0 = fn_; n1 = fn_; n2 = fn_;
        }

        var r0 = mat.r; var g0 = mat.g; var b0 = mat.b;
        var r1 = mat.r; var g1 = mat.g; var b1 = mat.b;
        var r2 = mat.r; var g2 = mat.g; var b2 = mat.b;
        if mat.lit {
            let d0 = max_f64(0.0, v3_dot(n0, ldir));
            let d1 = max_f64(0.0, v3_dot(n1, ldir));
            let d2 = max_f64(0.0, v3_dot(n2, ldir));
            r0 = mat.r * (ambient.x + light_col.x * d0);
            g0 = mat.g * (ambient.y + light_col.y * d0);
            b0 = mat.b * (ambient.z + light_col.z * d0);
            r1 = mat.r * (ambient.x + light_col.x * d1);
            g1 = mat.g * (ambient.y + light_col.y * d1);
            b1 = mat.b * (ambient.z + light_col.z * d1);
            r2 = mat.r * (ambient.x + light_col.x * d2);
            g2 = mat.g * (ambient.y + light_col.y * d2);
            b2 = mat.b * (ambient.z + light_col.z * d2);
        }

        raster_triangle(
            fb, vp_x0, vp_y0, vp_x1, vp_y1,
            sx0, sy0, sz0, r0, g0, b0,
            sx1, sy1, sz1, r1, g1, b1,
            sx2, sy2, sz2, r2, g2, b2,
        );
    }
}

fn srgb_decode_table() -> f64[256] {
    var decode: f64[256] = [0.0; 256];
    for i in 256 {
        let c = (i as f64) / 255.0;
        decode[i] = if c <= 0.04045 { c / 12.92 } else { pow_pure((c + 0.055) / 1.055, 2.4) };
    }
    return decode;
}

// Sprite colors are already display-referred. The scene pass encodes its
// lighting to sRGB before the sprite pipeline blends into the UNORM target.
fn display_u8(v: f64) -> u8 {
    let x: f32 = (clamp_f64(v,0.0,1.0) as! f32)*255.0;
    let n = floor(x) as! i64;
    let fraction = x - (n as f32);
    if fraction > 0.5 || (fraction == 0.5 && (n & 1) != 0) { return (n+1) as! u8; }
    return n as! u8;
}

fn sample_axis(uv: f64, size: i64) -> i64, i64, f64 {
    let v = clamp_f64(uv*(size as f64) - 0.5, 0.0, (size-1) as f64);
    let at = floor(v) as! i64;
    let next = if at+1 == size { at } else { at+1 };
    return at, next, v - (at as f64);
}

fn sample_sprite(
    pixels: const u8[:], tex: const TextureInfo&, u: f64, v: f64, channel: i64, decode: const f64[:],
) -> f64 {
    if channel >= tex.channels { return if channel == 3 { 1.0 } else { 0.0 }; }
    let x0,x1,tx = sample_axis(u,tex.width);
    let y0,y1,ty = sample_axis(v,tex.height);
    let offset = tex.offsets[0] + channel;
    let a = pixels[offset + (y0*tex.width+x0)*tex.channels] as i64;
    let b = pixels[offset + (y0*tex.width+x1)*tex.channels] as i64;
    let c = pixels[offset + (y1*tex.width+x0)*tex.channels] as i64;
    let d = pixels[offset + (y1*tex.width+x1)*tex.channels] as i64;
    if tex.srgb && channel != 3 {
        return (decode[a]*(1.0-tx) + decode[b]*tx)*(1.0-ty) + (decode[c]*(1.0-tx) + decode[d]*tx)*ty;
    }
    return (((a as f64)*(1.0-tx) + (b as f64)*tx)*(1.0-ty) + ((c as f64)*(1.0-tx) + (d as f64)*tx)*ty)/255.0;
}

fn draw_sprite_2d(fb: Framebuffer&, packet: const f32[:], base: i64, assets: const AssetStore&, decode: const f64[:]) {
    let sx: f64 = packet[base + LANE_SPRITE_X];
    let sy: f64 = packet[base + LANE_SPRITE_Y];
    let sw: f64 = packet[base + LANE_SPRITE_WIDTH];
    let sh: f64 = packet[base + LANE_SPRITE_HEIGHT];
    if sw <= 0.0 || sh <= 0.0 { return; }
    let cr: f64 = packet[base + LANE_SPRITE_COLOR];
    let cg: f64 = packet[base + LANE_SPRITE_COLOR + 1];
    let cb: f64 = packet[base + LANE_SPRITE_COLOR + 2];
    let ca: f64 = packet[base + LANE_SPRITE_COLOR + 3];
    let mat_idx = packet[base + LANE_SPRITE_MATERIAL] as! i64;
    if ca <= 0.0 || mat_idx < 0 || mat_idx >= assets.materials.len { return; }
    let m = assets.materials[mat_idx];
    var tex = TextureInfo {};
    if m.texture_id >= 0 { tex = assets.textures[m.texture_id]; }
    let u0: f64 = packet[base + LANE_SPRITE_U0];
    let v0: f64 = packet[base + LANE_SPRITE_V0];
    let du = (packet[base + LANE_SPRITE_U1] - u0)/sw;
    let dv = (packet[base + LANE_SPRITE_V1] - v0)/sh;
    let half_w = sw*0.5;
    let half_h = sh*0.5;
    let radius = clamp_f64(packet[base + LANE_SPRITE_PARAMETERS],0.0,1.0) * min_f64(half_w,half_h);
    let x0 = ceil(clamp_f64(sx-0.5,0.0,fb.width as f64)) as! i64;
    let y0 = ceil(clamp_f64(sy-0.5,0.0,fb.height as f64)) as! i64;
    let x1 = ceil(clamp_f64(sx+sw-0.5,0.0,fb.width as f64)) as! i64;
    let y1 = ceil(clamp_f64(sy+sh-0.5,0.0,fb.height as f64)) as! i64;

    for py in y0..y1 {
        let local_y = (py as f64)+0.5-sy;
        let v = v0 + local_y*dv;
        let row = py*fb.width;
        for px in x0..x1 {
            let local_x = (px as f64)+0.5-sx;
            var r = cr; var g = cg; var b = cb; var a = ca;
            if tex.levels > 0 {
                let u = u0 + local_x*du;
                let red = sample_sprite(assets.pixels,tex,u,v,0,decode);
                if m.distance_field {
                    // WGSL fwidth uses derivatives inside each aligned 2x2 quad.
                    let ux = if (px & 1) == 0 { u+du } else { u-du };
                    let vy = if (py & 1) == 0 { v+dv } else { v-dv };
                    let dx = sample_sprite(assets.pixels,tex,ux,v,0,decode) - red;
                    let dy = sample_sprite(assets.pixels,tex,u,vy,0,decode) - red;
                    let edge = max_f64((abs_f64(dx)+abs_f64(dy))*0.7,0.001);
                    let t = clamp_f64((red-0.5)/(2.0*edge)+0.5,0.0,1.0);
                    a *= t*t*(3.0-2.0*t);
                } else {
                    r *= red;
                    g *= sample_sprite(assets.pixels,tex,u,v,1,decode);
                    b *= sample_sprite(assets.pixels,tex,u,v,2,decode);
                    a *= sample_sprite(assets.pixels,tex,u,v,3,decode);
                }
            } else if m.rounded {
                let ix = abs_f64(local_x-half_w) - (half_w-radius);
                let iy = abs_f64(local_y-half_h) - (half_h-radius);
                let mx = max_f64(ix,0.0);
                let my = max_f64(iy,0.0);
                let dist = sqrt(mx*mx+my*my) + min_f64(max_f64(ix,iy),0.0) - radius;
                a *= clamp_f64(0.5-dist,0.0,1.0);
            }
            if a <= 0.0 { continue; }
            if m.premultiply { r *= a; g *= a; b *= a; }
            let o = (row+px)*4;
            if a < 1.0 {
                let inv = (1.0-a)/255.0;
                r = clamp_f64(r,0.0,1.0)*a + (fb.rgba[o] as f64)*inv;
                g = clamp_f64(g,0.0,1.0)*a + (fb.rgba[o+1] as f64)*inv;
                b = clamp_f64(b,0.0,1.0)*a + (fb.rgba[o+2] as f64)*inv;
            }
            fb.rgba[o] = display_u8(r);
            fb.rgba[o+1] = display_u8(g);
            fb.rgba[o+2] = display_u8(b);
            fb.rgba[o+3] = 255;
        }
    }
}

// Preloads only the meshes and sprite assets referenced by this frame into `assets` on demand.
fn prepare_frame_assets(
    assets_dir: const u8[:],
    cat: const Catalog&,
    assets: AssetStore&,
    packet: const f32[:],
    lay: const PacketLayout&,
    retained: const RetainedScene&,
) {
    for i in lay.sprites_count {
        prepare_sprite(assets_dir,assets,packet[lay.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64);
    }
    for i in lay.draws_count {
        let mesh_idx = packet[lay.draws_start + i * DRAW_FLOATS + LANE_DRAW_MESH] as! i64;
        ensure_mesh_loaded(assets_dir, cat, assets, mesh_idx);
    }
    for s in retained.slots {
        if s.alive {
            ensure_mesh_loaded(assets_dir, cat, assets, s.mesh);
        }
    }
    for i in lay.inset_draws_count {
        let mesh_idx = packet[lay.inset_draws_start + i * DRAW_FLOATS + LANE_DRAW_MESH] as! i64;
        ensure_mesh_loaded(assets_dir, cat, assets, mesh_idx);
    }
}

// Renders one validated Pen render packet into `fb`.
fn render_packet(
    fb: Framebuffer&,
    packet: const f32[:],
    lay: const PacketLayout&,
    assets: const AssetStore&,
    retained: const RetainedScene&,
    draw_sprites: bool,
) {
    let w = fb.width;
    let h = fb.height;

    // Clear color / sky gradient
    let cr: f64 = packet[HDR_CLEAR];
    let cg: f64 = packet[HDR_CLEAR + 1];
    let cb: f64 = packet[HDR_CLEAR + 2];
    let sz_r: f64 = packet[HDR_SKY_ZENITH];
    let sz_g: f64 = packet[HDR_SKY_ZENITH + 1];
    let sz_b: f64 = packet[HDR_SKY_ZENITH + 2];
    let sh_r: f64 = packet[HDR_SKY_HORIZON];
    let sh_g: f64 = packet[HDR_SKY_HORIZON + 1];
    let sh_b: f64 = packet[HDR_SKY_HORIZON + 2];
    let has_sky = (sz_r + sz_g + sz_b + sh_r + sh_g + sh_b) > 0.001;

    let clear_r = display_u8(cr);
    let clear_g = display_u8(cg);
    let clear_b = display_u8(cb);

    for py in h {
        let t = (py as f64) / (h as f64);
        var rr = clear_r; var gg = clear_g; var bb = clear_b;
        if has_sky {
            rr = linear_to_srgb_u8(sz_r * (1.0 - t) + sh_r * t);
            gg = linear_to_srgb_u8(sz_g * (1.0 - t) + sh_g * t);
            bb = linear_to_srgb_u8(sz_b * (1.0 - t) + sh_b * t);
        }
        let row = py * w;
        for px in w {
            let idx = row + px;
            fb.depth[idx] = 1.0;
            let o = idx * 4;
            fb.rgba[o] = rr;
            fb.rgba[o + 1] = gg;
            fb.rgba[o + 2] = bb;
            fb.rgba[o + 3] = 255;
        }
    }

    // 3D scene pass (immediate draws + retained instances)
    if lay.draws_count > 0 || retained.slots.len > 0 {
        let view = mat4_from_f32(packet, HDR_VIEW);
        let proj = mat4_from_f32(packet, HDR_PROJECTION);
        let vp = mat4_mul(proj, view);
        var ambient = v3(packet[HDR_AMBIENT], packet[HDR_AMBIENT + 1], packet[HDR_AMBIENT + 2]);
        if ambient.x + ambient.y + ambient.z <= 0.001 {
            ambient = v3(0.25, 0.25, 0.28);
        }
        var ldir = v3(packet[HDR_LIGHT_DIRECTION], packet[HDR_LIGHT_DIRECTION + 1], packet[HDR_LIGHT_DIRECTION + 2]);
        if v3_len(ldir) <= 0.001 { ldir = v3(-0.4, -0.8, -0.3); }
        var lcol = v3(packet[HDR_LIGHT_COLOR], packet[HDR_LIGHT_COLOR + 1], packet[HDR_LIGHT_COLOR + 2]);
        if lcol.x + lcol.y + lcol.z <= 0.001 { lcol = v3(0.9, 0.9, 0.85); }

        for i in lay.draws_count {
            let base = lay.draws_start + i * DRAW_FLOATS;
            let mesh_idx = packet[base + LANE_DRAW_MESH] as! i64;
            let mat_idx = packet[base + LANE_DRAW_MATERIAL] as! i64;
            let model = mat4_from_f32(packet, base + LANE_DRAW_TRANSFORM);
            draw_mesh_3d(fb, assets, mesh_idx, mat_idx, model, vp, ambient, ldir, lcol, 0.0, 0.0, w as f64, h as f64, 0, 0, w, h);
        }
        for s in retained.slots {
            if s.alive {
                draw_mesh_3d(fb, assets, s.mesh, s.mat, s.model, vp, ambient, ldir, lcol, 0.0, 0.0, w as f64, h as f64, 0, 0, w, h);
            }
        }
    }

    // 2D sprites pass
    if draw_sprites && lay.sprites_count > 0 {
        let decode = srgb_decode_table();
        for i in lay.sprites_count {
            let base = lay.sprites_start + i * SPRITE_FLOATS;
            draw_sprite_2d(fb, packet, base, assets, decode);
        }
    }

    // 3D insets pass
    if lay.insets_count > 0 {
        var draw_cursor = lay.inset_draws_start;
        for i in lay.insets_count {
            let ib = lay.insets_start + i * INSET_FLOATS;
            let ix: f64 = packet[ib + LANE_INSET_X];
            let iy: f64 = packet[ib + LANE_INSET_Y];
            let iw: f64 = packet[ib + LANE_INSET_WIDTH];
            let ih: f64 = packet[ib + LANE_INSET_HEIGHT];
            let iview = mat4_from_f32(packet, ib + LANE_INSET_VIEW);
            let iproj = mat4_from_f32(packet, ib + LANE_INSET_PROJECTION);
            let ivp = mat4_mul(iproj, iview);
            let iamb = v3(packet[ib + LANE_INSET_AMBIENT], packet[ib + LANE_INSET_AMBIENT + 1], packet[ib + LANE_INSET_AMBIENT + 2]);
            let ild = v3(packet[ib + LANE_INSET_LIGHT_DIRECTION], packet[ib + LANE_INSET_LIGHT_DIRECTION + 1], packet[ib + LANE_INSET_LIGHT_DIRECTION + 2]);
            let ilc = v3(packet[ib + LANE_INSET_LIGHT_COLOR], packet[ib + LANE_INSET_LIGHT_COLOR + 1], packet[ib + LANE_INSET_LIGHT_COLOR + 2]);
            let dcnt = packet[ib + LANE_INSET_DRAWS] as! i64;
            var vx0 = floor(ix) as! i64; if vx0 < 0 { vx0 = 0; }
            var vy0 = floor(iy) as! i64; if vy0 < 0 { vy0 = 0; }
            var vx1 = ceil(ix + iw) as! i64; if vx1 > w { vx1 = w; }
            var vy1 = ceil(iy + ih) as! i64; if vy1 > h { vy1 = h; }
            for _ in dcnt {
                if draw_cursor + DRAW_FLOATS <= lay.inset_draws_start + lay.inset_draws_count * DRAW_FLOATS {
                    let mesh_idx = packet[draw_cursor + LANE_DRAW_MESH] as! i64;
                    let mat_idx = packet[draw_cursor + LANE_DRAW_MATERIAL] as! i64;
                    let model = mat4_from_f32(packet, draw_cursor + LANE_DRAW_TRANSFORM);
                    draw_mesh_3d(fb, assets, mesh_idx, mat_idx, model, ivp, iamb, ild, ilc, ix, iy, iw, ih, vx0, vy0, vx1, vy1);
                    draw_cursor += DRAW_FLOATS;
                }
            }
        }
    }
}

// Match pen-render/src/filter.rs. Work in linear light and leave the
// overlay alpha untouched. The simulation matrices are Machado et al. 2009.
fn filter_picture(fb: Framebuffer&, kind: i64, strength: f32, simulate: bool) {
    if kind <= 0 || kind >= COLOR_FILTER_COUNT || strength <= 0.0 { return; }
    let matrices: f64[36] = [
         0.152286, 1.052583,-0.204868, 0.114503, 0.786281, 0.099216,-0.003882,-0.048116, 1.051998,
         0.367322, 0.860646,-0.227968, 0.280085, 0.672501, 0.047413,-0.011820, 0.042940, 0.968881,
         1.255528,-0.076749,-0.178779,-0.078411, 0.930809, 0.147602, 0.004733, 0.691367, 0.303900,
         0.2126,   0.7152,   0.0722,   0.2126,   0.7152,   0.0722,   0.2126,   0.7152,   0.0722,
    ];
    let base = (kind - 1) * 9;
    let decode = srgb_decode_table();
    for i in fb.width * fb.height {
        let off = i * 4;
        let r = decode[fb.rgba[off] as i64];
        let g = decode[fb.rgba[off+1] as i64];
        let b = decode[fb.rgba[off+2] as i64];
        var dr = matrices[base]*r + matrices[base+1]*g + matrices[base+2]*b - r;
        var dg = matrices[base+3]*r + matrices[base+4]*g + matrices[base+5]*b - g;
        var db = matrices[base+6]*r + matrices[base+7]*g + matrices[base+8]*b - b;
        if !simulate && kind != COLOR_FILTER_ACHROMATOPSIA {
            // Shift the lost difference into the two remaining channels.
            if kind == COLOR_FILTER_TRITANOPIA {
                dr = -dr - 0.7*db; dg = -dg - 0.7*db; db = 0.0;
            } else {
                dg = -dg - 0.7*dr; db = -db - 0.7*dr; dr = 0.0;
            }
        }
        fb.rgba[off] = linear_to_srgb_u8(r + dr * strength);
        fb.rgba[off+1] = linear_to_srgb_u8(g + dg * strength);
        fb.rgba[off+2] = linear_to_srgb_u8(b + db * strength);
    }
}
