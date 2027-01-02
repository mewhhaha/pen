// AMD FidelityFX RCAS (Per-Channel SDR Linear & HDR-Safe Robust Contrast Adaptive Sharpening).
struct RcasUniform {
  params: vec4f, // x = sharpness [0..1], y = hdr_knee (>0 -> Reinhard c/(c+knee); <=0 -> linear SDR [0, 1])
};

@group(0) @binding(0) var<uniform> rcas_u: RcasUniform;
@group(0) @binding(1) var rcas_in: texture_2d<f32>;
@group(0) @binding(2) var rcas_out: texture_storage_2d<rgba16float, write>;

fn rcas_luma(c: vec3f) -> f32 {
  return 0.25 * c.r + 0.5 * c.g + 0.25 * c.b;
}

fn rcas_compress(c: vec3f, knee: f32) -> vec3f {
  let p = max(c, vec3f(0.0));
  return p / (p + vec3f(knee));
}

fn rcas_decompress(c: vec3f, knee: f32) -> vec3f {
  let clamped = clamp(c, vec3f(0.0), vec3f(0.9999));
  return (clamped * knee) / max(vec3f(1.0) - clamped, vec3f(1e-4));
}

var<workgroup> wg_rcas: array<vec3f, 100>;

@compute @workgroup_size(8, 8, 1)
fn rcas_sharpen(
  @builtin(global_invocation_id) id: vec3u,
  @builtin(local_invocation_id) lid: vec3u,
  @builtin(workgroup_id) wid: vec3u,
) {
  let dims = textureDimensions(rcas_in, 0);
  let sharp = clamp(rcas_u.params.x, 0.0, 1.0);
  // When hdr_knee > 0, map HDR [0, +inf) into [0, 1) per-channel so HDR peaks > 1.0 sharpen with anti-ringing.
  // When hdr_knee <= 0, operate directly in SDR [0, 1] without nonlinear Reinhard midtone distortion.
  let use_hdr = rcas_u.params.y > 0.0;
  let knee = max(rcas_u.params.y, 0.25);
  let last = vec2i(dims) - vec2i(1);
  let tile_origin = vec2i(wid.xy * 8u) - vec2i(1);
  let lidx = lid.y * 8u + lid.x;
  if (sharp > 1e-4) {
    for (var slot = lidx; slot < 100u; slot += 64u) {
      let lx = i32(slot % 10u);
      let ly = i32(slot / 10u);
      let gp = clamp(tile_origin + vec2i(lx, ly), vec2i(0), last);
      let raw = max(textureLoad(rcas_in, gp, 0).rgb, vec3f(0.0));
      wg_rcas[slot] = select(clamp(raw, vec3f(0.0), vec3f(1.0)), rcas_compress(raw, knee), use_hdr);
    }
  }
  workgroupBarrier();

  if (id.x >= dims.x || id.y >= dims.y) {
    return;
  }
  let p = vec2i(id.xy);
  if (sharp <= 1e-4) {
    let e_raw = max(textureLoad(rcas_in, p, 0).rgb, vec3f(0.0));
    textureStore(rcas_out, p, vec4f(e_raw, 1.0));
    return;
  }
  let c_idx = (lid.y + 1u) * 10u + (lid.x + 1u);
  let e = wg_rcas[c_idx];
  let b = wg_rcas[c_idx - 10u];
  let d = wg_rcas[c_idx - 1u];
  let f = wg_rcas[c_idx + 1u];
  let h = wg_rcas[c_idx + 10u];

  // Per-channel min/max anti-ringing limits (exact AMD FSR1 RCAS per-channel formulation).
  let mn4 = min(min(b, d), min(f, h));
  let mx4 = max(max(b, d), max(f, h));
  let mn_all = min(mn4, e);
  let mx_all = max(mx4, e);

  let hit_min = mn_all / max(4.0 * mx_all, vec3f(1e-5));
  let hit_max = (vec3f(1.0) - mx_all) / min(4.0 * mn_all - vec3f(4.0), vec3f(-1e-5));
  let lobe_rgb = max(-hit_min, hit_max);
  // Tightest anti-ringing lobe across all 3 channels prevents chroma halos on saturated edges.
  let lobe = max(max(lobe_rgb.r, max(lobe_rgb.g, lobe_rgb.b)), -0.1875);

  let e_l = rcas_luma(e);
  let b_l = rcas_luma(b);
  let d_l = rcas_luma(d);
  let f_l = rcas_luma(f);
  let h_l = rcas_luma(h);
  let nz = 0.25 * (b_l + d_l + f_l + h_l) - e_l;
  let l_range = max(max(max(b_l, d_l), max(f_l, h_l)), e_l) - min(min(min(b_l, d_l), min(f_l, h_l)), e_l);
  let noise_damp = 1.0 - 0.5 * clamp(abs(nz) / max(l_range, 1e-4), 0.0, 1.0);

  let w = clamp(lobe, -0.1875, 0.0) * sharp * noise_damp;
  let inv_norm = 1.0 / (1.0 + 4.0 * w);
  let sharp_val = (e + (b + d + f + h) * w) * inv_norm;
  let out_rgb = select(
    clamp(sharp_val, vec3f(0.0), vec3f(1.0)),
    rcas_decompress(clamp(sharp_val, vec3f(0.0), vec3f(0.9999)), knee),
    use_hdr,
  );
  textureStore(rcas_out, p, vec4f(max(out_rgb, vec3f(0.0)), 1.0));
}
