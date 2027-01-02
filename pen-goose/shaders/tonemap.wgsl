// Single-pass exposure, bloom composition, color grading (including 3D LUTs),
// and display tonemapping. Runs once per scene pixel before multi-tap `present`
// passes (FXAA / EASU / radial blur / chromatic aberration) so `grade_and_tone`
// is evaluated 1x per pixel instead of 17-29x.
struct Present {
  output: vec4f,
  source: vec4f,
  split: vec4f,
  bloom: vec4f,
};
@group(0) @binding(0) var<uniform> present: Present;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var source_sampler: sampler;
@group(0) @binding(3) var glow: texture_2d<f32>;
@group(0) @binding(4) var<uniform> grade: Grade;
@group(0) @binding(5) var<storage, read> exposure: array<f32, 4>;
@group(1) @binding(0) var lut_a: texture_2d<f32>;
@group(1) @binding(1) var lut_b: texture_2d<f32>;
${fullscreen}
${transfer}
${grade}
${tonedWgsl}

@fragment fn fragment(@builtin(position) position: vec4f) -> @location(0) vec4f {
  let pixel = vec2i(position.xy);
  let dims = vec2f(textureDimensions(source, 0));
  let uv = position.xy / max(dims, vec2f(1.0));
  let scene = textureLoad(source, pixel, 0).rgb;
  var light = exposed(scene, exposure[0]);
  if (present.bloom.x > 0.0) {
    let glow_light = textureSampleLevel(glow, source_sampler, uv, 0.0).rgb * present.bloom.x;
    light = srgb_encode(srgb_decode(light) * present.bloom.y + glow_light);
  }
  if (grade.luts.w > 0.5) {
    light = srgb_encode(grade_apply(grade, lut_a, lut_b, srgb_decode(light), uv));
  }
  let tonemap_mode = u32(max(grade.vignette.z, 0.0) + 0.5);
  let hdr_peak = max(grade.vignette.w, 1.0);
  if (tonemap_mode == 0u) {
    return vec4f(toned(light), 1.0);
  }
  return vec4f(toned_with_mode(light, tonemap_mode, hdr_peak), 1.0);
}
