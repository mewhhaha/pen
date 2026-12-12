@group(0) @binding(0) var<uniform> atmosphere: Atmosphere;
@group(0) @binding(1) var scene_color: texture_2d<f32>;
@group(0) @binding(2) var scene_depth: ${depth_texture};
@group(0) @binding(3) var occlusion_map: texture_2d<f32>;
@group(0) @binding(4) var occlusion_sampler: sampler;
@group(0) @binding(5) var<uniform> volume: Volume;
@group(0) @binding(6) var volume_integrated: texture_3d<f32>;
@group(0) @binding(7) var physical_sky_lut: texture_2d<f32>;
@group(0) @binding(8) var physical_clouds: texture_2d<f32>;
@group(0) @binding(9) var physical_transmittance_lut: texture_2d<f32>;
${fullscreen}
${common}
${volume}

fn physical_ray_sphere_dist(r: f32, mu: f32, radius: f32) -> f32 {
  let d = r * r * (mu * mu - 1.0) + radius * radius;
  if (d < 0.0) {
    return -1.0;
  }
  let sq = sqrt(d);
  let t0 = -r * mu - sq;
  let t1 = -r * mu + sq;
  if (t0 >= 0.0) {
    return t0;
  }
  return select(-1.0, t1, t1 >= 0.0);
}

fn physical_sample_transmittance(r: f32, mu: f32, rb: f32, rt: f32) -> vec3f {
  let h_max = sqrt(max(rt * rt - rb * rb, 1e-4));
  let rho = sqrt(max(r * r - rb * rb, 0.0));
  let disc = r * r * (mu * mu - 1.0) + rt * rt;
  let d = max(0.0, -r * mu + sqrt(max(disc, 0.0)));
  let d_min = rt - r;
  let d_max = rho + h_max;
  let u = clamp((d - d_min) / max(d_max - d_min, 1e-5), 0.0, 1.0);
  let v = clamp(rho / h_max, 0.0, 1.0);
  let dims = max(vec2f(textureDimensions(physical_transmittance_lut, 0)), vec2f(2.0));
  let safe_uv = clamp(vec2f(u, v) * ((dims - 1.0) / dims) + 0.5 / dims, vec2f(0.0), vec2f(1.0));
  return textureSampleLevel(physical_transmittance_lut, occlusion_sampler, safe_uv, 0.0).rgb;
}

// Samples the Hillaire 2020 physical sky-view LUT with transmittance-attenuated 0.267 deg
// planet-occluded solar disk (matching `atmosphere_lut.wgsl::eval_solar_disk`) and optionally
// composites the raymarched volumetric cloud buffer (`cloud.rgb + sky * cloud.a`).
fn physical_sky_background(direction: vec3f, screen_uv: vec2f, with_clouds: bool) -> vec3f {
  let rb = 6360.0;
  let rt = 6460.0;
  let cam_alt = max(atmosphere.horizon.w, 0.002);
  let r = rb + cam_alt;
  let pi = 3.14159265359;
  let d = normalize(direction);
  let sun_raw = atmosphere.sun.xyz;
  let sun_len = length(sun_raw);
  let sun_dir = select(vec3f(0.0, 1.0, 0.0), sun_raw / sun_len, sun_len > 1e-8);

  let horizon_angle = -acos(clamp(rb / r, 0.0, 1.0));
  let lat = asin(clamp(d.y, -1.0, 1.0));
  var v = 0.5;
  if (lat < horizon_angle) {
    let span = max(horizon_angle + 0.5 * pi, 1e-4);
    v = 0.5 * (1.0 - sqrt(clamp((horizon_angle - lat) / span, 0.0, 1.0)));
  } else {
    let span = max(0.5 * pi - horizon_angle, 1e-4);
    v = 0.5 * (1.0 + sqrt(clamp((lat - horizon_angle) / span, 0.0, 1.0)));
  }
  let sun_xz = vec2f(sun_dir.x, sun_dir.z);
  let sun_xz_len = length(sun_xz);
  let fwd = select(vec2f(0.0, -1.0), sun_xz / sun_xz_len, sun_xz_len > 1e-5);
  let right = vec2f(-fwd.y, fwd.x);
  let az = atan2(dot(d.xz, right), dot(d.xz, fwd));
  let uv = vec2f(fract(az / (2.0 * pi) + 0.5), clamp(v, 0.0, 1.0));

  let dims = max(vec2f(textureDimensions(physical_sky_lut, 0)), vec2f(2.0));
  let safe_uv = clamp(uv * ((dims - 1.0) / dims) + 0.5 / dims, vec2f(0.0), vec2f(1.0));
  var col = textureSampleLevel(physical_sky_lut, occlusion_sampler, safe_uv, 0.0).rgb;

  // Output-resolution 0.267 deg solar disk (cos = 0.999989), planet-occluded and transmittance-attenuated.
  if (dot(d, sun_dir) >= 0.999989 && physical_ray_sphere_dist(r, d.y, rb) <= 0.0) {
    col += physical_sample_transmittance(r, d.y, rb, rt) * atmosphere.sun_color.rgb * 12.0;
  }

  if (with_clouds) {
    let c = textureSampleLevel(physical_clouds, occlusion_sampler, clamp(screen_uv, vec2f(0.0), vec2f(1.0)), 0.0);
    col = c.rgb + col * clamp(c.a, 0.0, 1.0);
  }
  return col;
}

// Depth-aware bilateral upsample of the half-resolution occlusion map.
// Each half-res AO texel was evaluated at `src_texel = min(vec2i((ao + 0.5) * scale), full_last)`,
// so pairing `textureLoad(occlusion_map, coord, 0).r` with `scene_depth` at `src_texel`
// smooths slice noise on continuous surfaces without bleeding dark halos across
// object silhouettes.
fn occlusion(pixel: vec2f, point: vec3f, direction: vec3f, camera: vec3f) -> f32 {
  if (atmosphere.fog.w <= 0.0) {
    return 1.0;
  }
  let ao_dims = vec2i(textureDimensions(occlusion_map, 0));
  if (ao_dims.x <= 1 && ao_dims.y <= 1) {
    return textureLoad(occlusion_map, vec2i(0), 0).r;
  }
  let full_size = max(atmosphere.size.xy, vec2f(1.0));
  let full_last = vec2i(full_size) - vec2i(1);
  let ao_size = vec2f(ao_dims);
  let ao_last = ao_dims - vec2i(1);
  let scale = full_size / ao_size;
  let ao_pos = pixel / scale;
  let center = vec2i(floor(ao_pos));
  let cam_dist = length(point - camera);
  let sigma_z = max(0.05, cam_dist * 0.004);
  let inv_two_sigma2 = 0.5 / (sigma_z * sigma_z);

  var sum = 0.0;
  var weight_sum = 0.0;
  for (var dy = -1; dy <= 1; dy++) {
    for (var dx = -1; dx <= 1; dx++) {
      let coord = clamp(center + vec2i(dx, dy), vec2i(0), ao_last);
      let src_texel = min(vec2i((vec2f(coord) + vec2f(0.5)) * scale), full_last);
      let depth = textureLoad(scene_depth, src_texel, 0);
      if (${empty_cond}) {
        continue;
      }
      let sample_ao = textureLoad(occlusion_map, coord, 0).r;
      let sample_point = unproject(vec2f(src_texel) + vec2f(0.5), depth);
      let dz = abs(dot(sample_point - point, direction));
      // Weight the texel actually sampled. A half-res tap sits at the
      // centre of a full pixel, not at the corner between four pixels.
      let d_ao = (vec2f(src_texel) + 0.5 - pixel) / scale;
      let w_spatial = exp(-dot(d_ao, d_ao) * 0.72);
      let w_depth = exp(-(dz * dz) * inv_two_sigma2);
      let w = w_spatial * w_depth;
      sum += sample_ao * w;
      weight_sum += w;
    }
  }
  // At silhouettes there may be no sample on the visible surface.
  // Fade low support instead of amplifying one unrelated dark texel.
  return mix(1.0, sum / max(weight_sum, 1e-5), smoothstep(0.0, 1.25, weight_sum));
}

fn unproject(pixel: vec2f, depth: f32) -> vec3f {
  let ndc = vec2f(pixel.x / atmosphere.size.x * 2.0 - 1.0, 1.0 - pixel.y / atmosphere.size.y * 2.0);
  let world = atmosphere.inverse_view_projection * vec4f(ndc, depth, 1.0);
  return world.xyz / world.w;
}


// The colour the mist takes beyond the froxel volume, or everywhere without it:
// the light it scatters toward the eye per unit of optical depth, unshadowed,
// the sun in the phase the mist's anisotropy gives it and the ambient light
// the sky gives all round or, by `volume.scatter.z`, the sky's own colour in
// the direction looked.
fn mist_light(direction: vec3f, cloud_sh: f32) -> vec3f {
  let around = mix(volume.ambient.rgb, mist_sky(direction), volume.scatter.z) * volume.scatter.y;
  let sun = atmosphere.sun_color.rgb * (volume.scatter.x * phase_scaled(volume.medium.w, dot(atmosphere.sun.xyz, direction)) * cloud_sh);
  return volume.medium.rgb * (around + sun);
}

@fragment fn fragment(@builtin(position) position: vec4f) -> @location(0) vec4f {
  let pixel = vec2i(position.xy);
  let scene = textureLoad(scene_color, pixel, 0);
  var empty = 0.0;
  var nearest = ${depth_clear};
  for (var sample = 0; sample < ${samples}; sample++) {
    let depth = textureLoad(scene_depth, pixel, sample);
    if (${empty_cond}) {
      empty += ${share};
    } else {
      nearest = ${nearer_op}(nearest, depth);
    }
  }
  // The clear colour fills what the samples left empty, in what the resolve
  // averaged: take it back out, to keep the surfaces' own share.
  let color = scene.rgb - empty * atmosphere.clear.rgb;
  let camera = atmosphere.camera.xyz;
  let direction = normalize(unproject(position.xy, 0.5) - camera);
  var background = atmosphere.clear.rgb;
  if (empty > 0.001) {
    let sky_mode = atmosphere.camera.w;
    if (sky_mode > 1.5) {
      background = physical_sky_background(direction, position.xy / atmosphere.size.xy, sky_mode > 2.5);
    } else if (sky_mode > 0.5) {
      background = sky(direction, true);
    }
    if (empty > 0.999) {
      return vec4f(color + empty * background, 1.0);
    }
  }
  let point = unproject(position.xy, nearest);
  let surface = color / (1.0 - empty) *
    mix(1.0, occlusion(position.xy, point, direction, camera), atmosphere.fog.w);
  let cloud_sh = cloud_shadow(point);
  // The mist between the eye and the surface: what the froxel volume holds up
  // to its reach, then the same medium analytically, in the colour of what the
  // volume ends on.
  var scattered = vec3f(0.0);
  var optical = 0.0;
  var start = camera;
  var tint = mist_light(direction, cloud_sh);
  if (volume.ambient.w > 0.5) {
    let depth = -(volume.view * vec4f(point, 1.0)).z;
    let reach = min(depth, volume.grid.w);
    let at = vec3f(position.xy / atmosphere.size.xy, (volume_boundary(reach) + 0.5) / (volume.grid.z + 1.0));
    let held = textureSampleLevel(volume_integrated, occlusion_sampler, at, 0.0);
    scattered = held.rgb;
    optical = held.a;
    if (depth > volume.grid.w) {
      start = camera + (point - camera) * (volume.grid.w / depth);
    } else {
      start = point;
    }
    let seen = 1.0 - exp(-optical);
    tint = mix(tint, scattered / max(seen, 0.0001), smoothstep(0.0, 0.05, seen));
  }
  let beyond = mist_beyond_arena(start, point) * atmosphere.fog.y;
  let transmitted = exp(-optical);
  let trans_beyond = exp(-beyond);
  let light = scattered + transmitted * tint * (1.0 - trans_beyond);
  let misted = surface * cloud_sh * (transmitted * trans_beyond) + light;
  return vec4f(misted * (1.0 - empty) + empty * background, 1.0);
}
