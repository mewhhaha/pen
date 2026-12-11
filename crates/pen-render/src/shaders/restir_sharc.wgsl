struct RestirUniform {
  inverse_view_projection: mat4x4f,
  prev_view_projection: mat4x4f,
  camera_and_clear: vec4f,
  previous_camera: vec4f,
  jitter_delta: vec4f,
  sun_and_max_distance: vec4f,
  sun_color_and_bias: vec4f,
  sky_zenith_and_bounce: vec4f,
  sky_horizon: vec4f,
  scene_counts_and_mask: vec4u,
  size_lights_frame: vec4u,
  flags: vec4u,
};

struct GiReservoir {
  sample_pos_m: vec4f,
  sample_nrm_w: vec4f,
  radiance_wsum: vec4f,
  vis_pad: vec4f,
};

@group(0) @binding(0) var<uniform> u: RestirUniform;
@group(0) @binding(1) var depth_tex: texture_2d<f32>;
@group(0) @binding(2) var normal_roughness: texture_2d<f32>;
@group(0) @binding(3) var<storage, read_write> gi_reservoirs: array<GiReservoir>;
@group(0) @binding(4) var<uniform> sharc_u: SharcUniform;
@group(0) @binding(5) var<storage, read_write> sharc_keys: array<atomic<u32>>;
@group(0) @binding(6) var<storage, read_write> sharc_accum: array<atomic<u32>>;
@group(0) @binding(7) var<storage, read> sharc_resolved: array<vec4f>;
@group(0) @binding(8) var out_gi_tex: texture_2d<f32>;

const EPS: f32 = 1e-6;

fn rs_finite_nonnegative(x: f32, ceiling: f32) -> f32 {
  return select(clamp(x, 0.0, ceiling), 0.0, (bitcast<u32>(x) & 0x7f800000u) == 0x7f800000u);
}

fn rs_safe_rgb(rgb: vec3f) -> vec3f {
  return vec3f(rs_finite_nonnegative(rgb.x, 16384.0), rs_finite_nonnegative(rgb.y, 16384.0),
               rs_finite_nonnegative(rgb.z, 16384.0));
}

fn rs_luma(rgb: vec3f) -> f32 {
  return dot(rgb, vec3f(0.2126, 0.7152, 0.0722));
}

fn rs_input_pixel(pixel: vec2i, dims: vec2i) -> vec2i {
  let dispatch_dims = vec2i(u.size_lights_frame.xy);
  let scaled = vec2i((vec2f(pixel) + 0.5) * vec2f(dims) / vec2f(dispatch_dims));
  return select(clamp(scaled, vec2i(0), dims - 1), pixel, all(dims == dispatch_dims));
}

struct RsGeom {
  pos: vec3f,
  nrm: vec3f,
  valid: bool,
};

fn rs_load_geometry(pixel: vec2i) -> RsGeom {
  let dims = vec2i(textureDimensions(normal_roughness, 0));
  let g_px = rs_input_pixel(pixel, dims);
  let depth = textureLoad(depth_tex, g_px, 0).x;
  let nr = textureLoad(normal_roughness, g_px, 0);
  if (!(dot(nr.xyz, nr.xyz) >= 0.01) || !(abs(depth - u.camera_and_clear.w) > 1e-6)) {
    return RsGeom(vec3f(0.0), vec3f(0.0), false);
  }
  let uv = (vec2f(g_px) + 0.5) / vec2f(dims);
  let clip = vec4f(uv * vec2f(2.0, -2.0) + vec2f(-1.0, 1.0), depth, 1.0);
  let world = u.inverse_view_projection * clip;
  if (!(abs(world.w) > 1e-8)) {
    return RsGeom(vec3f(0.0), vec3f(0.0), false);
  }
  return RsGeom(world.xyz / world.w, normalize(nr.xyz), true);
}

@compute @workgroup_size(8, 8, 1)
fn restir_gi_sharc_bounce(@builtin(global_invocation_id) id: vec3u) {
  let ext = u.size_lights_frame.xy;
  if (any(id.xy >= ext) || u.sky_zenith_and_bounce.w <= 0.0) {
    return;
  }
  let pixel = vec2i(id.xy);
  let index = id.y * ext.x + id.x;
  var r = gi_reservoirs[index];
  if (r.vis_pad.x <= 0.5 || r.vis_pad.y >= u.sun_and_max_distance.w) {
    return;
  }
  let cached = sharc_query(r.sample_pos_m.xyz, r.sample_nrm_w.xyz);
  if (cached.a <= 0.5) {
    return;
  }
  let packed = unpack4x8unorm(bitcast<u32>(r.vis_pad.z));
  let add = packed.rgb * cached.rgb * ((1.0 - packed.a) * u.sky_zenith_and_bounce.w);
  let new_rad = rs_safe_rgb(r.radiance_wsum.rgb + add);
  let g = rs_load_geometry(pixel);
  if (!g.valid) {
    return;
  }
  let origin = g.pos + g.nrm * max(u.sun_color_and_bias.w, 1e-4);
  let delta = r.sample_pos_m.xyz - origin;
  let dir = delta / max(length(delta), EPS);
  var cos_term = max(dot(g.nrm, dir), 0.0);
  if (dot(r.sample_nrm_w.xyz, -dir) <= 0.0) {
    cos_term = 0.0;
  }
  r.radiance_wsum = vec4f(new_rad, rs_luma(new_rad) * cos_term * r.sample_nrm_w.w);
  gi_reservoirs[index] = r;
}

@compute @workgroup_size(8, 8, 1)
fn restir_gi_sharc_deposit(@builtin(global_invocation_id) id: vec3u) {
  let ext = u.size_lights_frame.xy;
  if (any(id.xy >= ext)) {
    return;
  }
  let pixel = vec2i(id.xy);
  let gi_val = textureLoad(out_gi_tex, pixel, 0);
  if (gi_val.a <= 0.5) {
    return;
  }
  let g = rs_load_geometry(pixel);
  if (!g.valid) {
    return;
  }
  sharc_accumulate(g.pos, g.nrm, gi_val.rgb);
}
