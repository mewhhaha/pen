// Half-resolution Horizon-based Ground-Truth Ambient Occlusion (GTAO): integrates analytical
// cosine-weighted hemisphere visibility across screen-space horizon slices using fast linear-Z
// view-space reconstruction.
struct Occlusion {
  projection: mat4x4f,
  inverse_projection: mat4x4f,
  // radius, power, bias, reversed_z (>0.5)
  settings: vec4f,
  // full_width, full_height, scale_x (full_w / ao_w), scale_y (full_h / ao_h)
  size: vec4f,
};
@group(0) @binding(0) var<uniform> occlusion: Occlusion;
@group(0) @binding(1) var scene_depth: ${depth_texture};
${fullscreen}

const PI: f32 = 3.14159265359;
const HALF_PI: f32 = 1.57079632679;

struct LinearUnproj {
  // x_view = (pixel.x * px_scale.x + px_bias.x) * inv_w
  // y_view = (pixel.y * px_scale.y + px_bias.y) * inv_w
  // z_view = (depth * z_params.x + z_params.y) * inv_w
  // w_clip = depth * z_params.z + z_params.w
  px_scale: vec2f,
  px_bias: vec2f,
  z_params: vec4f,
};

fn make_unproj(inv_size: vec2f) -> LinearUnproj {
  let ip = occlusion.inverse_projection;
  let ip0x = ip[0].x;
  let ip1y = ip[1].y;
  let ip3 = ip[3];
  return LinearUnproj(
    vec2f(2.0 * inv_size.x * ip0x, -2.0 * inv_size.y * ip1y),
    vec2f(ip3.x - ip0x, ip3.y + ip1y),
    vec4f(ip[2].z, ip3.z, ip[2].w, ip3.w),
  );
}

fn is_sky(depth: f32, reversed_z: bool) -> bool {
  return select(depth >= 1.0, depth <= 0.0, reversed_z);
}

fn view_at(pixel: vec2f, depth: f32, u: LinearUnproj) -> vec3f {
  let inv_w = 1.0 / (depth * u.z_params.z + u.z_params.w);
  let xy = pixel * u.px_scale + u.px_bias;
  let z = depth * u.z_params.x + u.z_params.y;
  return vec3f(xy.x, xy.y, z) * inv_w;
}

// Depth belongs to the centre of the texel that was read. Reconstructing it
// at the unsnapped ray position makes a sloped plane occlude itself in the
// pattern of the sampling jitter.
fn sample_view(pixel: vec2i, last: vec2i, u: LinearUnproj) -> vec3f {
  let texel = clamp(pixel, vec2i(0), last);
  return view_at(vec2f(texel) + vec2f(0.5), textureLoad(scene_depth, texel, 0), u);
}

fn gtao_arc_cs(theta: f32, gamma: f32, cos_g: f32, sin_g: f32) -> f32 {
  return 0.25 * (-cos(2.0 * theta - gamma) + cos_g + 2.0 * theta * sin_g);
}

// Jimenez 2016 GTAO 4x4 spatial distribution: uniform angle and step phase
// coverage across every 4x4 half-res block so the bilateral upsample cancels
// slice noise without white-noise clumping.
fn sample_jitter(pixel: vec2u) -> vec2f {
  let dir_idx = (((pixel.x + pixel.y) & 3u) << 2u) + (pixel.x & 3u);
  let off_idx = (pixel.y - pixel.x) & 3u;
  return vec2f((f32(dir_idx) + 0.5) / 16.0, (f32(off_idx) + 0.5) / 4.0);
}

@fragment fn fragment(@builtin(position) position: vec4f) -> @location(0) vec4f {
  let last = vec2i(occlusion.size.xy) - 1;
  let inv_size = 1.0 / occlusion.size.xy;
  let scale = select(vec2f(1.0), occlusion.size.zw, occlusion.size.z > 0.0 && occlusion.size.w > 0.0);
  let texel = min(vec2i(position.xy * scale), last);
  let full_pos = vec2f(texel) + vec2f(0.5);
  let reversed_z = occlusion.settings.w > 0.5;
  let depth = textureLoad(scene_depth, texel, 0);
  if (is_sky(depth, reversed_z)) {
    return vec4f(1.0);
  }
  let unproj = make_unproj(inv_size);
  let middle = view_at(full_pos, depth, unproj);
  let view_dir = normalize(-middle);

  // Edge-preserving view-space normal from the closer neighbour on each axis.
  let right = sample_view(texel + vec2i(1, 0), last, unproj) - middle;
  let left = middle - sample_view(texel + vec2i(-1, 0), last, unproj);
  let down = sample_view(texel + vec2i(0, 1), last, unproj) - middle;
  let up = middle - sample_view(texel + vec2i(0, -1), last, unproj);
  let across = select(left, right, texel.x == 0 || (texel.x < last.x && abs(right.z) < abs(left.z)));
  let along = select(up, down, texel.y == 0 || (texel.y < last.y && abs(down.z) < abs(up.z)));
  let crossed = cross(across, along);
  if (dot(crossed, crossed) < 1e-16) {
    return vec4f(1.0);
  }
  var normal = normalize(crossed);
  if (dot(normal, view_dir) < 0.0) {
    normal = -normal;
  }

  let radius = occlusion.settings.x;
  let bias = occlusion.settings.z;
  let max_r2 = radius * radius;
  let proj_scale = abs(occlusion.projection[1][1]) * 0.5 * occlusion.size.y;
  let screen_radius = clamp(radius * proj_scale / max(-middle.z, 0.05), 2.0, 48.0);

  // Near the resolution limit, jittering a short march moves taps from
  // one side of a small object to the other. Use a fixed pattern there.
  let support = smoothstep(4.0, 15.0, screen_radius);
  let jitter = mix(vec2f(0.5), sample_jitter(vec2u(position.xy)), support);

  let slices = 4;
  let steps = 5;
  var visibility = 0.0;
  var darkest = 1.0;
  for (var s = 0; s < slices; s++) {
    let phi = (f32(s) + jitter.x) * (PI / f32(slices));
    let dir_px = vec2f(cos(phi), sin(phi));
    // Screen +Y maps to view -Y.
    let slice_view = vec3f(dir_px.x, -dir_px.y, 0.0);
    let plane_raw = cross(slice_view, view_dir);
    let plane_len = length(plane_raw);
    if (plane_len < 1e-4) {
      visibility += 1.0;
      continue;
    }
    let plane_n = plane_raw / plane_len;
    let tangent = cross(view_dir, plane_n);
    let n_proj = normal - plane_n * dot(normal, plane_n);
    let n_proj_len = length(n_proj);
    if (n_proj_len < 1e-4) {
      visibility += 1.0;
      continue;
    }
    let cos_gamma = clamp(dot(n_proj, view_dir) / n_proj_len, -1.0, 1.0);
    let gamma_sign = select(-1.0, 1.0, dot(n_proj, tangent) >= 0.0);
    let gamma = acos(cos_gamma) * gamma_sign;
    let sin_gamma = sqrt(max(1.0 - cos_gamma * cos_gamma, 0.0)) * gamma_sign;

    var max_cos_pos = -1.0;
    var max_cos_neg = -1.0;
    for (var step = 0; step < steps; step++) {
      let frac = (f32(step) + 0.35 + 0.65 * jitter.y) / f32(steps);
      let offset_px = dir_px * max(screen_radius * frac * frac, f32(step + 1));

      // A texel hit must rise above the surface's tangent plane to occlude
      // it. This also covers the small angular deviation from snapping a
      // step to the depth buffer's pixel grid.
      // +side horizon search
      let p_pos = clamp(vec2i(full_pos + offset_px), vec2i(0), last);
      let d_pos = textureLoad(scene_depth, p_pos, 0);
      if (!is_sky(d_pos, reversed_z)) {
        let delta = view_at(vec2f(p_pos) + vec2f(0.5), d_pos, unproj) - middle;
        let dist2 = dot(delta, delta);
        if (dist2 < max_r2 && dot(delta, normal) > bias) {
          let inv_dist = inverseSqrt(dist2);
          let dist = dist2 * inv_dist;
          let falloff = 1.0 - smoothstep(radius * 0.35, radius, dist);
          let h = dot(delta, view_dir) * inv_dist;
          max_cos_pos = max(max_cos_pos, mix(-1.0, h, falloff));
        }
      }

      // -side horizon search
      let p_neg = clamp(vec2i(full_pos - offset_px), vec2i(0), last);
      let d_neg = textureLoad(scene_depth, p_neg, 0);
      if (!is_sky(d_neg, reversed_z)) {
        let delta = view_at(vec2f(p_neg) + vec2f(0.5), d_neg, unproj) - middle;
        let dist2 = dot(delta, delta);
        if (dist2 < max_r2 && dot(delta, normal) > bias) {
          let inv_dist = inverseSqrt(dist2);
          let dist = dist2 * inv_dist;
          let falloff = 1.0 - smoothstep(radius * 0.35, radius, dist);
          let h = dot(delta, view_dir) * inv_dist;
          max_cos_neg = max(max_cos_neg, mix(-1.0, h, falloff));
        }
      }
    }

    let h_lo = gamma - HALF_PI;
    let h_hi = gamma + HALF_PI;
    let theta2 = clamp(acos(clamp(max_cos_pos, -1.0, 1.0)), h_lo, h_hi);
    let theta1 = clamp(-acos(clamp(max_cos_neg, -1.0, 1.0)), h_lo, h_hi);
    let full_slice = max(cos_gamma + gamma * sin_gamma, 1e-4);
    let slice_vis = clamp((gtao_arc_cs(theta1, gamma, cos_gamma, sin_gamma) + gtao_arc_cs(theta2, gamma, cos_gamma, sin_gamma)) / full_slice, 0.0, 1.0);
    darkest = min(darkest, slice_vis);
    visibility += slice_vis;
  }

  // A lone horizon hit on a subpixel occluder can switch sides on
  // consecutive frames. Limit its contrast relative to the other slices.
  let others = (visibility - darkest) / f32(slices - 1);
  let bounded = max(darkest, others - 0.22);
  let ao = clamp((visibility + bounded - darkest) / f32(slices), 0.0, 1.0);
  // Fade under-resolved contacts towards ambient light without
  // weakening nearby creases or spending more rays on a tiny silhouette.
  return vec4f(mix(1.0, pow(ao, occlusion.settings.y), mix(0.45, 1.0, support)));
}
