struct GbufSyncUniform {
  inv_vp: mat4x4f,
  cam_and_clear: vec4f,
  dims: vec4u,
};

@group(0) @binding(0) var<uniform> u: GbufSyncUniform;
@group(0) @binding(1) var depth_tex: texture_2d<f32>;
@group(0) @binding(2) var gbuf_depth_tex: texture_depth_2d;
@group(0) @binding(3) var gbuf_nr: texture_2d<f32>;
@group(0) @binding(4) var gbuf_am: texture_2d<f32>;
@group(0) @binding(5) var out_nr: texture_storage_2d<rgba16float, write>;
@group(0) @binding(6) var out_am: texture_storage_2d<rgba16float, write>;
@group(0) @binding(7) var out_depth: texture_storage_2d<r32float, write>;

struct SyncWorldPt {
  pos: vec3f,
  valid: bool,
};

fn sync_load_world(px: vec2i, dims: vec2i) -> SyncWorldPt {
  if (px.x < 0 || px.y < 0 || px.x >= dims.x || px.y >= dims.y) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  let d = textureLoad(depth_tex, px, 0).r;
  if (abs(d - u.cam_and_clear.w) <= 0.00001) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  let ndc = vec2f(
    (f32(px.x) + 0.5) / f32(dims.x) * 2.0 - 1.0,
    1.0 - (f32(px.y) + 0.5) / f32(dims.y) * 2.0,
  );
  let clip = u.inv_vp * vec4f(ndc, d, 1.0);
  if (abs(clip.w) <= 1e-6) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  return SyncWorldPt(clip.xyz / clip.w, true);
}

// Only pixels covered by the thin G-buffer can receive the composite. Keep
// every ray sample in their bilinear footprint, including at thin silhouettes.
// At exactly half resolution texel h contributes to pixels 2h-1 through 2h+2.
// With odd dimensions the centre shifts by up to one pixel toward the origin.
fn covered(px: vec2i, dims: vec2i) -> bool {
  let first = vec2i(-1) - (dims % vec2i(2));
  for (var y = first.y; y <= 2; y++) {
    for (var x = first.x; x <= 2; x++) {
      let at = clamp(px * 2 + vec2i(x, y), vec2i(0), dims - vec2i(1));
      if (textureLoad(gbuf_depth_tex, at, 0) != u.cam_and_clear.w) {
        return true;
      }
    }
  }
  return false;
}

// A depth from the nearest G-buffer pixel belongs to its own camera ray.
// Move it along the local depth plane to the actual RT sample centre. Device
// depth is affine on a triangle. Reject neighbours across silhouette edges.
fn depth_step(p: vec2i, axis: vec2i, dims: vec2i, depth: f32) -> f32 {
  let lo = depth - textureLoad(gbuf_depth_tex, max(p - axis, vec2i(0)), 0);
  let hi = textureLoad(gbuf_depth_tex, min(p + axis, dims - vec2i(1)), 0) - depth;
  let step = select(lo, hi, abs(hi) < abs(lo));
  return select(0.0, step, abs(step) < 0.015 * abs(depth - u.cam_and_clear.w));
}

fn store_thin(px: vec2i, g_px: vec2i, out_dims: vec2i, g_dims: vec2i, d_g: f32, nr: vec4f) {
  let am = textureLoad(gbuf_am, g_px, 0);
  let is_unlit = am.w < -0.5;
  let offset = (vec2f(px) + 0.5) * vec2f(g_dims) / vec2f(out_dims) - (vec2f(g_px) + 0.5);
  let slope = vec2f(depth_step(g_px, vec2i(1, 0), g_dims, d_g), depth_step(g_px, vec2i(0, 1), g_dims, d_g));
  let depth = d_g + dot(offset, slope);
  textureStore(out_depth, px, vec4f(depth, 0.0, 0.0, 1.0));
  textureStore(out_nr, px, select(nr, vec4f(nr.xyz, 0.99), is_unlit));
  textureStore(out_am, px, vec4f(am.rgb, max(am.w, 0.0)));
}

// Before the scene is drawn the thin G-buffer is all there is.
@compute @workgroup_size(8, 8, 1)
fn sync_thin(@builtin(global_invocation_id) id: vec3u) {
  let out_dims = vec2i(u.dims.xy);
  let px = vec2i(id.xy);
  if (any(px >= out_dims)) {
    return;
  }
  let g_dims = vec2i(textureDimensions(gbuf_nr, 0));
  let g_px = clamp(vec2i((vec2f(px) + 0.5) * vec2f(g_dims) / vec2f(out_dims)), vec2i(0), g_dims - vec2i(1));
  let d_g = textureLoad(gbuf_depth_tex, g_px, 0);
  let nr = textureLoad(gbuf_nr, g_px, 0);
  if (abs(d_g - u.cam_and_clear.w) <= 0.00001 || dot(nr.xyz, nr.xyz) < 0.01) {
    textureStore(out_depth, px, vec4f(u.cam_and_clear.w, 0.0, 0.0, 1.0));
    textureStore(out_nr, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_am, px, vec4f(0.0));
    return;
  }
  store_thin(px, g_px, out_dims, g_dims, d_g, nr);
}

@compute @workgroup_size(8, 8, 1)
fn sync_gbuf(@builtin(global_invocation_id) id: vec3u) {
  let out_dims = vec2i(i32(u.dims.x), i32(u.dims.y));
  let px = vec2i(id.xy);
  if (px.x >= out_dims.x || px.y >= out_dims.y) {
    return;
  }
  let depth_dims = vec2i(textureDimensions(depth_tex, 0));
  let d_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(depth_dims) / vec2f(out_dims)), vec2i(0), depth_dims - vec2i(1)),
    px,
    out_dims.x == depth_dims.x && out_dims.y == depth_dims.y,
  );
  let d_s = textureLoad(depth_tex, d_px, 0).r;
  if (abs(d_s - u.cam_and_clear.w) <= 0.00001) {
    textureStore(out_depth, px, vec4f(d_s, 0.0, 0.0, 1.0));
    textureStore(out_nr, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_am, px, vec4f(0.0, 0.0, 0.0, 0.0));
    return;
  }
  let g_dims = vec2i(textureDimensions(gbuf_nr, 0));
  let g_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(g_dims) / vec2f(out_dims)), vec2i(0), g_dims - vec2i(1)),
    px,
    out_dims.x == g_dims.x && out_dims.y == g_dims.y,
  );
  let d_g = textureLoad(gbuf_depth_tex, g_px, 0);
  if (d_g == u.cam_and_clear.w && all((g_dims + vec2i(1)) / vec2i(2) == out_dims) && !covered(px, g_dims)) {
    // All consumers, including the denoiser, treat clear depth as a miss.
    textureStore(out_depth, px, vec4f(u.cam_and_clear.w, 0.0, 0.0, 1.0));
    textureStore(out_nr, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_am, px, vec4f(0.0));
    return;
  }
  let rev_z = u.cam_and_clear.w < 0.5;
  let m_s = select(1.0 - d_s, d_s, rev_z);
  let m_g = select(1.0 - d_g, d_g, rev_z);
  let rel_dz = abs(m_s - m_g) / max(max(m_s, m_g), 1e-5);
  let nr = textureLoad(gbuf_nr, g_px, 0);
  let g_valid = abs(d_g - u.cam_and_clear.w) > 0.00001 && dot(nr.xyz, nr.xyz) >= 0.01;
  // Use thin_gbuffer's stable pixel-center depth whenever it matches scene depth or sits
  // directly behind a thin_gbuffer-excluded / forward-displaced foreground surface (e.g.
  // swaying grass blades or animated limbs), preventing foreground jitter from polluting
  // half-res RT/ReSTIR/SVGF buffers and neighboring static ground pixels.
  if (g_valid && (rel_dz <= 0.015 || m_s > m_g)) {
    store_thin(px, g_px, out_dims, g_dims, d_g, nr);
    return;
  }
  textureStore(out_depth, px, vec4f(d_s, 0.0, 0.0, 1.0));
  // Custom vertex shaders (animated characters, displaced geometry) can move vertices away from
  // the un-displaced thin G-buffer; reconstruct geometric normals from scene depth and keep a
  // matte fallback so neither background nor phantom rest-pose materials bleed across depth edges.
  let c = sync_load_world(d_px, depth_dims);
  var n = vec3f(0.0, 1.0, 0.0);
  if (c.valid) {
    let sr = sync_load_world(d_px + vec2i(1, 0), depth_dims);
    let sl = sync_load_world(d_px - vec2i(1, 0), depth_dims);
    let sd = sync_load_world(d_px + vec2i(0, 1), depth_dims);
    let su = sync_load_world(d_px - vec2i(0, 1), depth_dims);
    var dx = vec3f(1.0, 0.0, 0.0);
    var has_dx = true;
    if (sr.valid && sl.valid) {
      let dr = sr.pos - c.pos;
      let dl = c.pos - sl.pos;
      dx = select(dl, dr, dot(dr, dr) < dot(dl, dl));
    } else if (sr.valid) {
      dx = sr.pos - c.pos;
    } else if (sl.valid) {
      dx = c.pos - sl.pos;
    } else {
      has_dx = false;
    }
    var dy = vec3f(0.0, 0.0, 1.0);
    var has_dy = true;
    if (sd.valid && su.valid) {
      let dd = sd.pos - c.pos;
      let du = c.pos - su.pos;
      dy = select(du, dd, dot(dd, dd) < dot(du, du));
    } else if (sd.valid) {
      dy = sd.pos - c.pos;
    } else if (su.valid) {
      dy = c.pos - su.pos;
    } else {
      has_dy = false;
    }
    if (has_dx && has_dy) {
      let raw_n = cross(dx, dy);
      let area2 = dot(raw_n, raw_n);
      let ref2 = dot(dx, dx) * dot(dy, dy);
      if (area2 > 1e-12 * ref2 && ref2 > 0.0) {
        n = raw_n * inverseSqrt(area2);
      }
    }
    let to_cam = u.cam_and_clear.xyz - c.pos;
    if (dot(n, to_cam) < 0.0) {
      n = -n;
    }
  }
  textureStore(out_nr, px, vec4f(n, 0.99));
  textureStore(out_am, px, vec4f(0.8, 0.8, 0.8, 0.0));
}
