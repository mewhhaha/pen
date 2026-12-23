// Ultra's visibility of the lights that ask for shadows, ray traced and
// filtered before the material pass. rgb: the part of their light that
// arrives; w: the traced surface's distance from the eye. One pixel when the
// pass has no traced shadows. Materials multiply it into their own lighting,
// so albedo and normal maps keep their detail and no light can be amplified.
@group(2) @binding(8) var traced_shadows: texture_2d<f32>;

// The fragment's traced visibility, and in w whether the trace saw it.
var<private> traced_visibility: vec4f;

// How far the fragment at `position`, `depth` ahead of the eye, is from it.
fn eye_distance(position: vec4f, depth: f32) -> f32 {
  let ndc = position.xy * cluster_grid.scale.xy / vec2f(cluster_grid.counts.xy) * 2.0 - 1.0;
  // The slope of the view across the picture, and where its axis lies.
  let slope = vec2f(unpack2x16float(bitcast<u32>(cluster_grid.options.z)).x, unpack2x16float(bitcast<u32>(cluster_grid.options.w)).x);
  let shift = vec2f(unpack2x16float(bitcast<u32>(cluster_grid.options.z)).y, unpack2x16float(bitcast<u32>(cluster_grid.options.w)).y);
  let across = (vec2f(ndc.x, -ndc.y) + shift) * slope;
  if (cluster_grid.options.x > 0.5) {
    return length(vec3f(across, depth));
  }
  return depth * length(vec3f(across, 1.0));
}

// The four traced pixels around the fragment, weighted to its own surface.
// Displaced and excluded geometry finds none and keeps its shadow maps.
fn locate_visibility(position: vec4f, depth: f32) {
  traced_visibility = vec4f(0.0);
  let dims = vec2i(textureDimensions(traced_shadows));
  if (dims.x <= 1) {
    return;
  }
  let here = eye_distance(position, depth);
  let at = position.xy * cluster_grid.scale.xy / vec2f(cluster_grid.counts.xy) * vec2f(dims) - 0.5;
  let base = vec2i(floor(at));
  let part = at - floor(at);
  var sum = vec3f(0.0);
  var total = 0.0;
  for (var i = 0; i < 4; i++) {
    let step = vec2i(i & 1, i >> 1u);
    let seen = textureLoad(traced_shadows, clamp(base + step, vec2i(0), dims - 1), 0);
    let gap = abs(seen.w - here) / max(here, 0.0001);
    if (gap > 0.03) {
      continue;
    }
    let mixed = mix(1.0 - part, part, vec2f(step));
    let weight = (mixed.x * mixed.y + 0.0001) / (1.0 + gap * gap * 40000.0);
    sum += seen.rgb * weight;
    total += weight;
  }
  if (total > 0.0) {
    traced_visibility = vec4f(clamp(sum / total, vec3f(0.0), vec3f(1.0)), 1.0);
  }
}

fn light_visibility(light: ClusterLight, world: vec3f, normal: vec3f, way: vec3f, distance: f32) -> vec3f {
  // The trace starts on the lit side of the surface. Light through its back
  // still takes the shadow map.
  if (light.shadow.w > 0.5 && traced_visibility.w > 0.5 && dot(normal, way) > 0.0) {
    return traced_visibility.rgb;
  }
  return vec3f(local_shadow(light, world, normal, way, distance));
}
