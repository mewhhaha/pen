
// Pen's Goose renderer traces the lights that ask for shadows before the
// material pass. Each of the brightest lights at a pixel gets its own ray, so
// their colors never mix and up to four overlapping lights add no noise. One
// more ray, aimed by brightness, stands for whatever light is left.
const shadow_rays: u32 = 4u;

@compute @workgroup_size(8, 8, 1)
fn trace_shadows(@builtin(global_invocation_id) id: vec3u) {
  if (any(id.xy >= extent())) { return; }
  let pixel = vec2i(id.xy);
  let g = load_geometry(pixel);
  if (!g.valid) {
    textureStore(out_di, pixel, vec4f(1.0));
    return;
  }
  let mat = load_material(pixel);
  var rng = rng_for(pixel_index(pixel), 1u);
  var lights = array<u32, 4>(0u, 0u, 0u, 0u);
  var light = array<vec3f, 4>(vec3f(0.0), vec3f(0.0), vec3f(0.0), vec3f(0.0));
  var strength = array<f32, 4>(0.0, 0.0, 0.0, 0.0);
  var left = vec3f(0.0);
  var left_strength = 0.0;
  var left_light = 0u;
  for (var i = 0u; i < u.size_lights_frame.z; i++) {
    var index = i;
    var rgb = eval_local_light_brdf(g, mat, i);
    var power = rgb.x + rgb.y + rgb.z;
    if (power <= 0.0) { continue; }
    // Keep the four strongest in order. What falls off the end is left over.
    for (var k = 0u; k < shadow_rays; k++) {
      if (power > strength[k]) {
        let old_index = lights[k];
        let old_rgb = light[k];
        let old_power = strength[k];
        lights[k] = index;
        light[k] = rgb;
        strength[k] = power;
        index = old_index;
        rgb = old_rgb;
        power = old_power;
      }
    }
    if (power > 0.0) {
      left += rgb;
      left_strength += power;
      if (random(&rng) * left_strength < power) { left_light = index; }
    }
  }
  var total = left;
  var arrived = vec3f(0.0);
  for (var k = 0u; k < shadow_rays; k++) {
    if (strength[k] <= 0.0) { break; }
    total += light[k];
    if (visible(g.pos, g.nrm, local_lights[lights[k]].position_range.xyz)) { arrived += light[k]; }
  }
  if (left_strength > 0.0 && visible(g.pos, g.nrm, local_lights[left_light].position_range.xyz)) { arrived += left; }
  // Channels no light reaches follow the brightest one, for the filter's sake.
  let peak = max(max(total.x, total.y), total.z);
  let sum = arrived.x + arrived.y + arrived.z;
  let grey = select(0.0, sum / (total.x + total.y + total.z), peak > 0.0);
  let part = select(vec3f(grey), arrived / max(total, vec3f(1e-20)), total > vec3f(peak * 1e-4));
  textureStore(out_di, pixel, vec4f(clamp(part, vec3f(0.0), vec3f(1.0)), 1.0));
}
