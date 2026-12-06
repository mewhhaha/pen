struct SvgfPrepUniform {
  inv_vp: mat4x4f,
  prev_vp: mat4x4f,
  cam_and_clear: vec4f, // xyz = camera world pos, w = depth_clear (1.0 ForwardZ, 0.0 ReversedZ)
  jitter_delta: vec4f,  // xy = current minus previous jitter in screen UV
  dims: vec4u,          // x = out_width, y = out_height, z = has_prev_vp (0 or 1), w = flags (bit0: velocity, bit1: thin_gbuf)
};

@group(0) @binding(0) var<uniform> u: SvgfPrepUniform;
@group(0) @binding(1) var depth_tex: texture_2d<f32>;
@group(0) @binding(2) var out_depth: texture_storage_2d<rgba16float, write>;
@group(0) @binding(3) var out_normal: texture_storage_2d<rgba16float, write>;
@group(0) @binding(4) var out_motion: texture_storage_2d<rgba16float, write>;
@group(0) @binding(5) var velocity_tex: texture_2d<f32>;
@group(0) @binding(6) var rt_sao_tex: texture_2d<f32>;
@group(0) @binding(7) var rt_refl_tex: texture_2d<f32>;
@group(0) @binding(8) var gbuf_normal_roughness: texture_2d<f32>;

struct WorldPt {
  pos: vec3f,
  valid: bool,
};

fn load_world(px: vec2i, dims: vec2i) -> WorldPt {
  if (px.x < 0 || px.y < 0 || px.x >= dims.x || px.y >= dims.y) {
    return WorldPt(vec3f(0.0), false);
  }
  let d = textureLoad(depth_tex, px, 0).r;
  if (abs(d - u.cam_and_clear.w) <= 0.00001) {
    return WorldPt(vec3f(0.0), false);
  }
  let ndc = vec2f(
    (f32(px.x) + 0.5) / f32(dims.x) * 2.0 - 1.0,
    1.0 - (f32(px.y) + 0.5) / f32(dims.y) * 2.0,
  );
  let clip = u.inv_vp * vec4f(ndc, d, 1.0);
  if (abs(clip.w) <= 1e-6) {
    return WorldPt(vec3f(0.0), false);
  }
  return WorldPt(clip.xyz / clip.w, true);
}

@compute @workgroup_size(8, 8, 1)
fn prep(@builtin(global_invocation_id) id: vec3u) {
  let out_dims = vec2i(i32(u.dims.x), i32(u.dims.y));
  let depth_dims = vec2i(textureDimensions(depth_tex, 0));
  let px = vec2i(id.xy);
  if (px.x >= out_dims.x || px.y >= out_dims.y) {
    return;
  }
  let d_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(depth_dims) / vec2f(out_dims)), vec2i(0), depth_dims - vec2i(1)),
    px,
    out_dims.x == depth_dims.x && out_dims.y == depth_dims.y,
  );
  let c = load_world(d_px, depth_dims);
  if (!c.valid) {
    textureStore(out_depth, px, vec4f(10000.0, 0.0, 0.0, 1.0));
    textureStore(out_normal, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_motion, px, vec4f(0.0, 0.0, 0.0, 0.0));
    return;
  }
  let to_cam = u.cam_and_clear.xyz - c.pos;
  let dist = length(to_cam);
  let view_dir = select(vec3f(0.0, 1.0, 0.0), to_cam / dist, dist > 1e-6);
  var n = vec3f(0.0, 1.0, 0.0);
  var mat_rough = clamp(textureLoad(rt_sao_tex, px, 0).a, 0.04, 1.0);
  var has_gbuf_n = false;
  if ((u.dims.w & 2u) != 0u) {
    let g_dims = vec2i(textureDimensions(gbuf_normal_roughness, 0));
    let g_px = clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(g_dims) / vec2f(out_dims)), vec2i(0), g_dims - vec2i(1));
    let g_nr = textureLoad(gbuf_normal_roughness, g_px, 0);
    if (dot(g_nr.xyz, g_nr.xyz) >= 0.01) {
      n = normalize(g_nr.xyz);
      mat_rough = clamp(g_nr.w, 0.04, 1.0);
      has_gbuf_n = true;
    }
  }
  if (!has_gbuf_n) {
    let sr = load_world(d_px + vec2i(1, 0), depth_dims);
    let sl = load_world(d_px - vec2i(1, 0), depth_dims);
    let sd = load_world(d_px + vec2i(0, 1), depth_dims);
    let su = load_world(d_px - vec2i(0, 1), depth_dims);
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
  }
  if (dot(n, view_dir) < 0.0) {
    n = -n;
  }
  var mv = vec2f(0.0);
  var used_obj_vel = false;
  if ((u.dims.w & 1u) != 0u) {
    let v_dims = vec2i(textureDimensions(velocity_tex, 0));
    let v_px = clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(v_dims) / vec2f(out_dims)), vec2i(0), v_dims - vec2i(1));
    let obj_v = textureLoad(velocity_tex, v_px, 0).xy;
    if (abs(obj_v.x) < 100.0 && abs(obj_v.y) < 100.0) {
      mv = obj_v + u.jitter_delta.xy;
      used_obj_vel = true;
    }
  }
  var static_mv = mv;
  var has_static_mv = false;
  let curr_uv = (vec2f(d_px) + vec2f(0.5)) / vec2f(f32(depth_dims.x), f32(depth_dims.y));
  if (u.dims.z != 0u) {
    let pclip = u.prev_vp * vec4f(c.pos, 1.0);
    if (abs(pclip.w) > 1e-6) {
      let pndc = pclip.xy / pclip.w;
      let prev_uv = vec2f(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
      static_mv = curr_uv - prev_uv;
      has_static_mv = true;
      if (!used_obj_vel) {
        mv = static_mv;
      }
    }
  }
  let hit_dist = max(textureLoad(rt_refl_tex, px, 0).a, 0.0);
  // Specular virtual hit-point parallax reprojection: virtual reflected image sits at (cam_dist + hit_dist)
  // along the incoming view ray; add parallax delta onto surface motion so moving-object velocity still works.
  var spec_mv = mv;
  if (has_static_mv && hit_dist > 1e-3 && hit_dist < 50.0) {
    let virt_pos = u.cam_and_clear.xyz - view_dir * (dist + hit_dist);
    let vclip = u.prev_vp * vec4f(virt_pos, 1.0);
    if (abs(vclip.w) > 1e-6) {
      let vndc = vclip.xy / vclip.w;
      let prev_vuv = vec2f(vndc.x * 0.5 + 0.5, 0.5 - vndc.y * 0.5);
      let virt_mv = curr_uv - prev_vuv;
      let mirror_w = clamp((1.0 - mat_rough) * (1.0 - mat_rough), 0.0, 1.0);
      spec_mv = mix(mv, mv + (virt_mv - static_mv), mirror_w);
    }
  }
  textureStore(out_depth, px, vec4f(min(dist, 65000.0), 0.0, 0.0, 1.0));
  textureStore(out_normal, px, vec4f(n, mat_rough));
  textureStore(out_motion, px, vec4f(mv, spec_mv));
}
