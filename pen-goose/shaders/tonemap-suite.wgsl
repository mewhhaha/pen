fn tonemap_shoulder(color: vec3f, peak: f32) -> vec3f {
  let shoulder = peak * 0.9;
  let d = max(peak - shoulder, 0.0001);
  let rolled = peak - d * d / (max(color, vec3f(shoulder)) + d - shoulder);
  return select(color, rolled, color > vec3f(shoulder));
}

fn agx_default_contrast(x: vec3f) -> vec3f {
  let x2 = x * x;
  let x4 = x2 * x2;
  return 15.5 * x4 * x2
    - 40.14 * x4 * x
    + 31.96 * x4
    - 6.868 * x2 * x
    + 0.4298 * x2
    + 0.1191 * x
    - 0.00232;
}

fn tonemap_agx_linear(val_in: vec3f) -> vec3f {
  let val = max(val_in, vec3f(0.0));
  // AgX inset matrix (column-major).
  let inset = mat3x3f(
    vec3f(0.842479062253094, 0.0423282422610123, 0.0423756549057051),
    vec3f(0.0784335999999992, 0.878468636469772, 0.0784336),
    vec3f(0.0792237451477643, 0.0791661274605434, 0.879142973793104)
  );
  // AgX outset matrix (column-major).
  let outset = mat3x3f(
    vec3f(1.19687900512017, -0.0528968517574562, -0.0529716355144438),
    vec3f(-0.0980208811401368, 1.15190312990417, -0.0980434501171241),
    vec3f(-0.0990297440797205, -0.0989611768448433, 1.15107367264116)
  );
  let min_ev = -12.47393;
  let max_ev = 4.026069;
  var c = inset * val;
  c = max(c, vec3f(1e-10));
  c = log2(c);
  c = clamp((c - vec3f(min_ev)) / (max_ev - min_ev), vec3f(0.0), vec3f(1.0));
  c = agx_default_contrast(c);
  // AgX Punchy mild contrast/saturation look in log-encoded space.
  let luma = dot(c, vec3f(0.2126, 0.7152, 0.0722));
  c = pow(max(c, vec3f(0.0)), vec3f(1.15));
  c = vec3f(luma) + (c - vec3f(luma)) * 1.15;
  c = outset * c;
  return clamp(c, vec3f(0.0), vec3f(1.0));
}

fn tonemap_aces_linear(val_in: vec3f) -> vec3f {
  let v = max(val_in, vec3f(0.0));
  let aces_in = mat3x3f(
    vec3f(0.59719, 0.07600, 0.02840),
    vec3f(0.35458, 0.90834, 0.13383),
    vec3f(0.04823, 0.01566, 0.83777)
  );
  let aces_out = mat3x3f(
    vec3f( 1.60475, -0.10208, -0.00327),
    vec3f(-0.53108,  1.10813, -0.07276),
    vec3f(-0.07367, -0.00605,  1.07602)
  );
  let x = aces_in * v;
  let a = x * (x + vec3f(0.0245786)) - vec3f(0.000090537);
  let b = x * (0.983729 * x + vec3f(0.4329510)) + vec3f(0.238081);
  return clamp(aces_out * (a / b), vec3f(0.0), vec3f(1.0));
}

fn tonemap_pbr_neutral_linear(color_in: vec3f) -> vec3f {
  var color = max(color_in, vec3f(0.0));
  let start_compression = 0.8 - 0.04;
  let desaturation = 0.15;
  let x = min(color.r, min(color.g, color.b));
  let offset = select(0.04, x - 6.25 * x * x, x < 0.08);
  color -= vec3f(offset);
  let peak = max(color.r, max(color.g, color.b));
  if (peak < start_compression) {
    return color;
  }
  let d = 1.0 - start_compression;
  let new_peak = 1.0 - d * d / (peak + d - start_compression);
  color *= new_peak / peak;
  let g = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0);
  return mix(color, vec3f(new_peak), g);
}

fn toned_with_mode(srgb_encoded: vec3f, mode: u32, peak_encoded: f32) -> vec3f {
  if (mode == 0u) {
    return tonemap_shoulder(srgb_encoded, peak_encoded);
  }
  let linear = srgb_decode(max(srgb_encoded, vec3f(0.0)));
  // On HDR displays (peak_encoded > 1.0), scale input down by linear peak before
  // SDR filmic compression and rescale back up so highlights smoothly reach display peak.
  let linear_peak = select(1.0, max(srgb_decode(vec3f(peak_encoded)).r, 1.0), peak_encoded > 1.001);
  let scaled = linear / linear_peak;
  var mapped: vec3f;
  if (mode == 1u) {
    // AgX outputs sRGB-ready contrast-encoded values in [0, 1].
    let agx_srgb = tonemap_agx_linear(scaled);
    mapped = srgb_decode(agx_srgb);
  } else if (mode == 2u) {
    mapped = tonemap_aces_linear(scaled);
  } else {
    mapped = tonemap_pbr_neutral_linear(scaled);
  }
  return srgb_encode(mapped * linear_peak);
}
