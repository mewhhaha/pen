// Undo the surface encoding from pen-render's decode.wgsl. The PNG
// stores SDR sRGB, clipping highlights above the display's SDR white.
override mode: u32;
override white_nits: f32;
@group(0) @binding(0) var frame: texture_2d<f32>;
@group(0) @binding(1) var pixels: texture_storage_2d<rgba8unorm, write>;

fn srgb(linear: vec3f) -> vec3f {
  let v = max(linear, vec3f(0.0));
  return select(1.055 * pow(v, vec3f(1.0 / 2.4)) - 0.055, 12.92 * v, v <= vec3f(0.0031308));
}

fn pq_to_srgb(pq: vec3f) -> vec3f {
  let y = pow(pq, vec3f(1.0 / 78.84375));
  let light = max(y - 0.8359375, vec3f(0.0)) / (18.8515625 - 18.6875 * y);
  let nits = 10000.0 * pow(light, vec3f(1.0 / 0.1593017578125));
  let rgb = mat3x3f(
    vec3f(1.6605, -0.1246, -0.0182),
    vec3f(-0.5876, 1.1329, -0.1006),
    vec3f(-0.0728, -0.0083, 1.1187),
  ) * nits;
  return srgb(rgb / white_nits);
}

@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) id: vec3u) {
  if any(id.xy >= textureDimensions(frame)) { return; }
  let at = vec2i(id.xy);
  var rgb = textureLoad(frame, at, 0).rgb;
  if mode == 1u {
    rgb = srgb(rgb * (80.0 / white_nits));
  } else if mode == 2u {
    rgb = pq_to_srgb(rgb);
  }
  textureStore(pixels, at, vec4f(rgb, 1.0));
}
