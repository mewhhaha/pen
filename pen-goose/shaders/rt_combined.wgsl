struct RtCompUniform {
  depth_clear: f32,
  refl_weight: f32,
  gi_weight: f32,
  shadow_floor: f32,
  gi_demodulated: f32,
  di_weight: f32,
  has_gbuf: f32,
  _pad: f32,
};
@group(0) @binding(0) var depth_tex: texture_2d<f32>;
@group(0) @binding(1) var refl_tex: texture_2d<f32>;
@group(0) @binding(2) var gi_tex: texture_2d<f32>;
@group(0) @binding(3) var sao_tex: texture_2d<f32>;
@group(0) @binding(4) var<uniform> cfg: RtCompUniform;
@group(0) @binding(5) var gbuf_albedo_metallic: texture_2d<f32>;
@group(0) @binding(6) var di_tex: texture_2d<f32>;
@group(0) @binding(7) var gbuf_depth_tex: texture_depth_2d;

@vertex fn vs(@builtin(vertex_index) idx: u32) -> @builtin(position) vec4f {
  let x = f32((idx << 1u) & 2u) * 2.0 - 1.0;
  let y = 1.0 - f32(idx & 2u) * 2.0;
  return vec4f(x, y, 0.0, 1.0);
}

@fragment fn fs_combined(@builtin(position) pos: vec4f) -> @location(0) vec4f {
  let dims = vec2i(textureDimensions(depth_tex, 0));
  let p = clamp(vec2i(pos.xy), vec2i(0), dims - vec2i(1));
  let d = textureLoad(depth_tex, p, 0).r;
  if (abs(d - cfg.depth_clear) <= 0.00001) {
    discard;
  }
  let rev_z = cfg.depth_clear < 0.5;
  let m_d = select(1.0 - d, d, rev_z);
  var displaced_w = 1.0;
  var g_dims = dims;
  var g_px = p;
  if (cfg.has_gbuf > 0.5) {
    g_dims = vec2i(textureDimensions(gbuf_albedo_metallic, 0));
    g_px = clamp(vec2i((vec2f(p) + vec2f(0.5)) * vec2f(g_dims) / vec2f(dims)), vec2i(0), g_dims - vec2i(1));
    let g_d = textureLoad(gbuf_depth_tex, g_px, 0);
    let m_g = select(1.0 - g_d, g_d, rev_z);
    let rel_g = abs(m_d - m_g) / max(max(m_d, m_g), 1e-5);
    // A fully displaced pixel gets zero weight below. Reject it before the
    // foreground and continuity searches, including missing G-buffer coverage.
    if (rel_g >= 0.012) {
      return vec4f(0.0);
    }
    if (textureLoad(gbuf_albedo_metallic, g_px, 0).w < -0.5) {
      // Unlit materials (custom self-shaded fixtures, emissive lamps, neon) keep their authored
      // forward shading untouched instead of receiving RT shadow/AO darkening or GI/specular bounce.
      return vec4f(0.0, 0.0, 0.0, 0.0);
    }
    // Detect foreground surfaces excluded from thin_gbuffer (e.g. swaying foliage blades)
    // even at far camera distances where blade height is < 0.2% of camera depth. On any
    // mesh rasterized into thin_gbuffer, 4x MSAA nearest depth stays bounded by either the
    // continuous 3x3 thin_gbuffer neighborhood or a nearer silhouette neighbor within 3x3.
    var fg_w = 1.0;
    if (abs(g_d - cfg.depth_clear) > 0.00001 && m_d > m_g) {
      var m_g_max_cont = m_g;
      var min_sil_rel = 1.0;
      for (var gy = -1; gy <= 1; gy++) {
        for (var gx = -1; gx <= 1; gx++) {
          let ngp = clamp(g_px + vec2i(gx, gy), vec2i(0), g_dims - vec2i(1));
          let ngd = textureLoad(gbuf_depth_tex, ngp, 0);
          if (abs(ngd - cfg.depth_clear) > 0.00001) {
            let m_ng = select(1.0 - ngd, ngd, rev_z);
            let step_rel = abs(m_ng - m_g) / max(max(m_ng, m_g), 1e-5);
            if (step_rel < 0.004) {
              m_g_max_cont = max(m_g_max_cont, m_ng);
            } else if (m_ng > m_g) {
              let sil_rel = abs(m_d - m_ng) / max(max(m_d, m_ng), 1e-5);
              min_sil_rel = min(min_sil_rel, sil_rel);
            }
          }
        }
      }
      let m_cont_bound = m_g + 0.65 * max(m_g_max_cont - m_g, 0.0);
      let cont_excess = max(m_d - m_cont_bound, 0.0) / max(m_d, 1e-5);
      let fg_excess = min(cont_excess, min_sil_rel);
      fg_w = 1.0 - smoothstep(0.00035, 0.0014, fg_excess);
    }
    if (fg_w <= 0.001) {
      return vec4f(0.0);
    }
    // Walk up to 3 connected same-object pixels (requiring at least 2 displaced pixels) so
    // vertex-animated surfaces (e.g. characters crossing their rest-pose plane) fade cleanly
    // across zero-crossing bands without jumping silhouettes or marking static ground beside grass.
    var top1_rel_g = 0.0;
    var top2_rel_g = 0.0;
    let offs = array<vec2i, 4>(vec2i(-1, 0), vec2i(1, 0), vec2i(0, -1), vec2i(0, 1));
    for (var i = 0; i < 4; i++) {
      var prev_m = m_d;
      for (var step = 1; step <= 3; step++) {
        let np = clamp(p + offs[i] * step, vec2i(0), dims - vec2i(1));
        let nd = textureLoad(depth_tex, np, 0).r;
        let m_nd = select(1.0 - nd, nd, rev_z);
        let step_jump = abs(m_nd - prev_m) / max(max(m_nd, prev_m), 1e-5);
        let lim = select(0.0025, 0.006, step == 1);
        if (step_jump >= lim) {
          break;
        }
        prev_m = m_nd;
        let ng_px = clamp(vec2i((vec2f(np) + vec2f(0.5)) * vec2f(g_dims) / vec2f(dims)), vec2i(0), g_dims - vec2i(1));
        let ng_d = textureLoad(gbuf_depth_tex, ng_px, 0);
        let m_ng = select(1.0 - ng_d, ng_d, rev_z);
        let n_rel_g = abs(m_nd - m_ng) / max(max(m_nd, m_ng), 1e-5);
        if (step == 1 || n_rel_g > 0.012) {
          if (n_rel_g >= top1_rel_g) {
            top2_rel_g = top1_rel_g;
            top1_rel_g = n_rel_g;
          } else if (n_rel_g > top2_rel_g) {
            top2_rel_g = n_rel_g;
          }
        }
      }
    }
    let eff_rel_g = max(rel_g, top2_rel_g);
    displaced_w = min(fg_w, 1.0 - smoothstep(0.002, 0.012, eff_rel_g));
    if (displaced_w <= 0.001) {
      return vec4f(0.0, 0.0, 0.0, 0.0);
    }
  }
  let rt_dims = vec2i(textureDimensions(sao_tex, 0));
  var sao = vec4f(1.0, 1.0, 0.0, 1.0);
  var refl = vec3f(0.0);
  var gi = vec3f(0.0);
  var di = vec3f(0.0);
  if (rt_dims.x == dims.x && rt_dims.y == dims.y) {
    sao = textureLoad(sao_tex, p, 0);
    if (cfg.refl_weight > 0.0) {
      refl = max(textureLoad(refl_tex, p, 0).rgb, vec3f(0.0));
    }
    if (cfg.gi_weight > 0.0) {
      gi = max(textureLoad(gi_tex, p, 0).rgb, vec3f(0.0));
    }
    if (cfg.di_weight > 0.0) {
      di = max(textureLoad(di_tex, p, 0).rgb, vec3f(0.0));
    }
  } else {
    let f_coord = (vec2f(p) + vec2f(0.5)) * vec2f(rt_dims) / vec2f(dims) - vec2f(0.5);
    let base_h = vec2i(floor(f_coord));
    let frac = clamp(f_coord - vec2f(base_h), vec2f(0.0), vec2f(1.0));
    var s_sum = vec4f(0.0);
    var ao_weight = 0.0;
    var r_sum = vec3f(0.0);
    var g_sum = vec3f(0.0);
    var d_sum = vec3f(0.0);
    var w_sum = 0.0;
    for (var oy = 0; oy < 2; oy++) {
      for (var ox = 0; ox < 2; ox++) {
        let hp = clamp(base_h + vec2i(ox, oy), vec2i(0), rt_dims - vec2i(1));
        let fp = clamp(vec2i((vec2f(hp) + vec2f(0.5)) * vec2f(dims) / vec2f(rt_dims)), vec2i(0), dims - vec2i(1));
        var dh = textureLoad(depth_tex, fp, 0).r;
        if (cfg.has_gbuf > 0.5) {
          let g_fp = clamp(vec2i((vec2f(hp) + vec2f(0.5)) * vec2f(g_dims) / vec2f(rt_dims)), vec2i(0), g_dims - vec2i(1));
          let g_dh = textureLoad(gbuf_depth_tex, g_fp, 0);
          if (abs(g_dh - cfg.depth_clear) > 0.00001) {
            let m_dh_s = select(1.0 - dh, dh, rev_z);
            let m_dh_g = select(1.0 - g_dh, g_dh, rev_z);
            let rel_dh = abs(m_dh_s - m_dh_g) / max(max(m_dh_s, m_dh_g), 1e-5);
            if (rel_dh <= 0.015 || m_dh_s > m_dh_g) {
              dh = g_dh;
            }
          }
        }
        let bw = select(1.0 - frac.x, frac.x, ox == 1) * select(1.0 - frac.y, frac.y, oy == 1);
        let m_dh = select(1.0 - dh, dh, rev_z);
        let rel_dz = abs(m_d - m_dh) / max(max(m_d, m_dh), 1e-5);
        let dw = 1.0 / (1.0 + rel_dz * rel_dz * 4000.0);
        let w = bw * dw + 1e-5;
        // A thin foreground object can fall between all four half-resolution
        // samples. Normalizing tiny weights would give the background full
        // influence. Reconstruct contact shading only from nearby depths.
        let sample_sao = textureLoad(sao_tex, hp, 0);
        let contact = bw * (1.0 - smoothstep(0.006, 0.024, rel_dz));
        ao_weight += contact;
        s_sum += sample_sao * vec4f(w, contact, w, w);
        if (cfg.refl_weight > 0.0) {
          r_sum += max(textureLoad(refl_tex, hp, 0).rgb, vec3f(0.0)) * w;
        }
        if (cfg.gi_weight > 0.0) {
          g_sum += max(textureLoad(gi_tex, hp, 0).rgb, vec3f(0.0)) * w;
        }
        if (cfg.di_weight > 0.0) {
          d_sum += max(textureLoad(di_tex, hp, 0).rgb, vec3f(0.0)) * w;
        }
        w_sum += w;
      }
    }
    let inv_w = 1.0 / max(w_sum, 1e-5);
    sao = s_sum * inv_w;
    sao.g = mix(1.0, s_sum.g / max(ao_weight, 1e-5), smoothstep(0.0, 0.22, ao_weight));
    refl = r_sum * inv_w;
    gi = g_sum * inv_w;
    di = d_sum * inv_w;
  }
  let shadow = mix(1.0, mix(cfg.shadow_floor, 1.0, clamp(sao.r, 0.0, 1.0)), displaced_w);
  let ao = mix(1.0, mix(0.58, 1.0, clamp(sao.g, 0.0, 1.0)), displaced_w);
  let atten = shadow * ao;
  let occlude = clamp(clamp(sao.b, 0.0, 0.75) * cfg.refl_weight, 0.0, 0.75) * displaced_w;
  if (cfg.gi_weight > 0.0 && cfg.gi_demodulated > 0.5) {
    if (cfg.has_gbuf > 0.5) {
      let g_am = textureLoad(gbuf_albedo_metallic, g_px, 0);
      gi *= max(g_am.rgb, vec3f(0.0)) * (1.0 - clamp(g_am.w, 0.0, 1.0));
    } else {
      gi *= vec3f(0.8);
    }
  }
  let bounce = (refl * cfg.refl_weight + gi * cfg.gi_weight + di * cfg.di_weight) * displaced_w;
  // Single-pass blend (`One + OneMinusSrcAlpha`) combines shadow/AO attenuation and bounce:
  // dst' = bounce + dst * (atten * (1 - occlude)) = bounce + dst * (1 - alpha).
  return vec4f(bounce, 1.0 - atten * (1.0 - occlude));
}
