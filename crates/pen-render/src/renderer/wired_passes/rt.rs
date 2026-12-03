use super::super::State;
use super::WiredPasses;
use super::ddgi::{
    has_active_point_spot_lights, pack_rt_local_lights, pack_rt_point_spot_lights, resolve_rt_sky_colors,
};
use crate::built_in::BuiltIns;
use crate::camera_precision::DepthMode;
use crate::matrix::{invert, multiply};
use crate::post::SCENE_FORMAT;
use crate::ray_tracing::{RtLocalLight, TlasRayTraceParams, TlasRayTracer};
use crate::restir::{RESTIR_MAX_LIGHTS, RestirInputs, RestirParams, RestirRenderer};
use crate::restir_specular::{RestirSpecularInputs, RestirSpecularParams, RestirSpecularRenderer};
use crate::sharc::{SharcCache, SharcConfig, SharcParams};
use crate::svgf::{SvgfDenoiser, SvgfInputs, SvgfMultiChannel, SvgfMultiDenoiser, SvgfMultiInputs, SvgfParams};
use anyhow::Result;
use pen_protocol::{Matrix, RenderFrame};

const RT_COMBINED_WGSL: &str = r#"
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
  var gbuf_match = false;
  var displaced_w = 1.0;
  var g_dims = dims;
  var g_px = p;
  if (cfg.has_gbuf > 0.5) {
    g_dims = vec2i(textureDimensions(gbuf_albedo_metallic, 0));
    g_px = clamp(vec2i((vec2f(p) + vec2f(0.5)) * vec2f(g_dims) / vec2f(dims)), vec2i(0), g_dims - vec2i(1));
    let g_d = textureLoad(gbuf_depth_tex, g_px, 0);
    let m_g = select(1.0 - g_d, g_d, rev_z);
    let rel_g = abs(m_d - m_g) / max(max(m_d, m_g), 1e-5);
    gbuf_match = rel_g <= 0.015;
    if (gbuf_match && textureLoad(gbuf_albedo_metallic, g_px, 0).w < -0.5) {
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
        s_sum += textureLoad(sao_tex, hp, 0) * w;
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
    refl = r_sum * inv_w;
    gi = g_sum * inv_w;
    di = d_sum * inv_w;
  }
  let shadow = mix(1.0, mix(cfg.shadow_floor, 1.0, clamp(sao.r, 0.0, 1.0)), displaced_w);
  let ao = mix(1.0, mix(0.58, 1.0, clamp(sao.g, 0.0, 1.0)), displaced_w);
  let atten = shadow * ao;
  let occlude = clamp(clamp(sao.b, 0.0, 0.75) * cfg.refl_weight, 0.0, 0.75) * displaced_w;
  if (cfg.gi_weight > 0.0 && cfg.gi_demodulated > 0.5) {
    if (gbuf_match) {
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
"#;

const GBUF_SYNC_WGSL: &str = r#"
struct GbufSyncUniform {
  inv_vp: mat4x4f,
  cam_and_clear: vec4f,
  dims: vec4u,
};

@group(0) @binding(0) var<uniform> u: GbufSyncUniform;
@group(0) @binding(1) var depth_tex: texture_2d<f32>;
@group(0) @binding(2) var gbuf_depth_tex: texture_depth_2d;
@group(0) @binding(3) var gbuf_nr: texture_2d<f32>;
@group(0) @binding(4) var gbuf_am: texture_2d<f32>;
@group(0) @binding(5) var out_nr: texture_storage_2d<rgba16float, write>;
@group(0) @binding(6) var out_am: texture_storage_2d<rgba16float, write>;
@group(0) @binding(7) var out_depth: texture_storage_2d<r32float, write>;

struct SyncWorldPt {
  pos: vec3f,
  valid: bool,
};

fn sync_load_world(px: vec2i, dims: vec2i) -> SyncWorldPt {
  if (px.x < 0 || px.y < 0 || px.x >= dims.x || px.y >= dims.y) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  let d = textureLoad(depth_tex, px, 0).r;
  if (abs(d - u.cam_and_clear.w) <= 0.00001) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  let ndc = vec2f(
    (f32(px.x) + 0.5) / f32(dims.x) * 2.0 - 1.0,
    1.0 - (f32(px.y) + 0.5) / f32(dims.y) * 2.0,
  );
  let clip = u.inv_vp * vec4f(ndc, d, 1.0);
  if (abs(clip.w) <= 1e-6) {
    return SyncWorldPt(vec3f(0.0), false);
  }
  return SyncWorldPt(clip.xyz / clip.w, true);
}

@compute @workgroup_size(8, 8, 1)
fn sync_gbuf(@builtin(global_invocation_id) id: vec3u) {
  let out_dims = vec2i(i32(u.dims.x), i32(u.dims.y));
  let px = vec2i(id.xy);
  if (px.x >= out_dims.x || px.y >= out_dims.y) {
    return;
  }
  let depth_dims = vec2i(textureDimensions(depth_tex, 0));
  let d_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(depth_dims) / vec2f(out_dims)), vec2i(0), depth_dims - vec2i(1)),
    px,
    out_dims.x == depth_dims.x && out_dims.y == depth_dims.y,
  );
  let d_s = textureLoad(depth_tex, d_px, 0).r;
  if (abs(d_s - u.cam_and_clear.w) <= 0.00001) {
    textureStore(out_depth, px, vec4f(d_s, 0.0, 0.0, 1.0));
    textureStore(out_nr, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_am, px, vec4f(0.0, 0.0, 0.0, 0.0));
    return;
  }
  let g_dims = vec2i(textureDimensions(gbuf_nr, 0));
  let g_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(g_dims) / vec2f(out_dims)), vec2i(0), g_dims - vec2i(1)),
    px,
    out_dims.x == g_dims.x && out_dims.y == g_dims.y,
  );
  let d_g = textureLoad(gbuf_depth_tex, g_px, 0);
  let rev_z = u.cam_and_clear.w < 0.5;
  let m_s = select(1.0 - d_s, d_s, rev_z);
  let m_g = select(1.0 - d_g, d_g, rev_z);
  let rel_dz = abs(m_s - m_g) / max(max(m_s, m_g), 1e-5);
  let nr = textureLoad(gbuf_nr, g_px, 0);
  let g_valid = abs(d_g - u.cam_and_clear.w) > 0.00001 && dot(nr.xyz, nr.xyz) >= 0.01;
  // Use thin_gbuffer's stable pixel-center depth whenever it matches scene depth or sits
  // directly behind a thin_gbuffer-excluded / forward-displaced foreground surface (e.g.
  // swaying grass blades or animated limbs), preventing foreground jitter from polluting
  // half-res RT/ReSTIR/SVGF buffers and neighboring static ground pixels.
  if (g_valid && (rel_dz <= 0.015 || m_s > m_g)) {
    let am = textureLoad(gbuf_am, g_px, 0);
    let is_unlit = am.w < -0.5;
    textureStore(out_depth, px, vec4f(d_g, 0.0, 0.0, 1.0));
    textureStore(out_nr, px, select(nr, vec4f(nr.xyz, 0.99), is_unlit));
    textureStore(out_am, px, vec4f(am.rgb, max(am.w, 0.0)));
    return;
  }
  textureStore(out_depth, px, vec4f(d_s, 0.0, 0.0, 1.0));
  // Custom vertex shaders (animated characters, displaced geometry) can move vertices away from
  // the un-displaced thin G-buffer; reconstruct geometric normals from scene depth and keep a
  // matte fallback so neither background nor phantom rest-pose materials bleed across depth edges.
  let c = sync_load_world(d_px, depth_dims);
  var n = vec3f(0.0, 1.0, 0.0);
  if (c.valid) {
    let sr = sync_load_world(d_px + vec2i(1, 0), depth_dims);
    let sl = sync_load_world(d_px - vec2i(1, 0), depth_dims);
    let sd = sync_load_world(d_px + vec2i(0, 1), depth_dims);
    let su = sync_load_world(d_px - vec2i(0, 1), depth_dims);
    var dx = vec3f(1.0, 0.0, 0.0);
    var has_dx = true;
    if (sr.valid && sl.valid) {
      let dr = sr.pos - c.pos;
      let dl = c.pos - sl.pos;
      dx = select(dl, dr, dot(dr, dr) < dot(dl, dl));
    } else if (sr.valid) {
      dx = sr.pos - c.pos;
    } else if (sl.valid) {
      dx = c.pos - sl.pos;
    } else {
      has_dx = false;
    }
    var dy = vec3f(0.0, 0.0, 1.0);
    var has_dy = true;
    if (sd.valid && su.valid) {
      let dd = sd.pos - c.pos;
      let du = c.pos - su.pos;
      dy = select(du, dd, dot(dd, dd) < dot(du, du));
    } else if (sd.valid) {
      dy = sd.pos - c.pos;
    } else if (su.valid) {
      dy = c.pos - su.pos;
    } else {
      has_dy = false;
    }
    if (has_dx && has_dy) {
      let raw_n = cross(dx, dy);
      let area2 = dot(raw_n, raw_n);
      let ref2 = dot(dx, dx) * dot(dy, dy);
      if (area2 > 1e-12 * ref2 && ref2 > 0.0) {
        n = raw_n * inverseSqrt(area2);
      }
    }
    let to_cam = u.cam_and_clear.xyz - c.pos;
    if (dot(n, to_cam) < 0.0) {
      n = -n;
    }
  }
  textureStore(out_nr, px, vec4f(n, 0.99));
  textureStore(out_am, px, vec4f(0.8, 0.8, 0.8, 0.0));
}
"#;

const SVGF_PREP_WGSL: &str = r#"
struct SvgfPrepUniform {
  inv_vp: mat4x4f,
  prev_vp: mat4x4f,
  cam_and_clear: vec4f, // xyz = camera world pos, w = depth_clear (1.0 ForwardZ, 0.0 ReversedZ)
  jitter_delta: vec4f,  // xy = current minus previous jitter in screen UV
  dims: vec4u,          // x = out_width, y = out_height, z = has_prev_vp (0 or 1), w = flags (bit0: velocity, bit1: thin_gbuf)
};

@group(0) @binding(0) var<uniform> u: SvgfPrepUniform;
@group(0) @binding(1) var depth_tex: texture_2d<f32>;
@group(0) @binding(2) var out_depth: texture_storage_2d<rgba16float, write>;
@group(0) @binding(3) var out_normal: texture_storage_2d<rgba16float, write>;
@group(0) @binding(4) var out_motion: texture_storage_2d<rgba16float, write>;
@group(0) @binding(5) var velocity_tex: texture_2d<f32>;
@group(0) @binding(6) var rt_sao_tex: texture_2d<f32>;
@group(0) @binding(7) var rt_refl_tex: texture_2d<f32>;
@group(0) @binding(8) var gbuf_normal_roughness: texture_2d<f32>;

struct WorldPt {
  pos: vec3f,
  valid: bool,
};

fn load_world(px: vec2i, dims: vec2i) -> WorldPt {
  if (px.x < 0 || px.y < 0 || px.x >= dims.x || px.y >= dims.y) {
    return WorldPt(vec3f(0.0), false);
  }
  let d = textureLoad(depth_tex, px, 0).r;
  if (abs(d - u.cam_and_clear.w) <= 0.00001) {
    return WorldPt(vec3f(0.0), false);
  }
  let ndc = vec2f(
    (f32(px.x) + 0.5) / f32(dims.x) * 2.0 - 1.0,
    1.0 - (f32(px.y) + 0.5) / f32(dims.y) * 2.0,
  );
  let clip = u.inv_vp * vec4f(ndc, d, 1.0);
  if (abs(clip.w) <= 1e-6) {
    return WorldPt(vec3f(0.0), false);
  }
  return WorldPt(clip.xyz / clip.w, true);
}

@compute @workgroup_size(8, 8, 1)
fn prep(@builtin(global_invocation_id) id: vec3u) {
  let out_dims = vec2i(i32(u.dims.x), i32(u.dims.y));
  let depth_dims = vec2i(textureDimensions(depth_tex, 0));
  let px = vec2i(id.xy);
  if (px.x >= out_dims.x || px.y >= out_dims.y) {
    return;
  }
  let d_px = select(
    clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(depth_dims) / vec2f(out_dims)), vec2i(0), depth_dims - vec2i(1)),
    px,
    out_dims.x == depth_dims.x && out_dims.y == depth_dims.y,
  );
  let c = load_world(d_px, depth_dims);
  if (!c.valid) {
    textureStore(out_depth, px, vec4f(10000.0, 0.0, 0.0, 1.0));
    textureStore(out_normal, px, vec4f(0.0, 1.0, 0.0, 1.0));
    textureStore(out_motion, px, vec4f(0.0, 0.0, 0.0, 0.0));
    return;
  }
  let to_cam = u.cam_and_clear.xyz - c.pos;
  let dist = length(to_cam);
  let view_dir = select(vec3f(0.0, 1.0, 0.0), to_cam / dist, dist > 1e-6);
  var n = vec3f(0.0, 1.0, 0.0);
  var mat_rough = clamp(textureLoad(rt_sao_tex, px, 0).a, 0.04, 1.0);
  var has_gbuf_n = false;
  if ((u.dims.w & 2u) != 0u) {
    let g_dims = vec2i(textureDimensions(gbuf_normal_roughness, 0));
    let g_px = clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(g_dims) / vec2f(out_dims)), vec2i(0), g_dims - vec2i(1));
    let g_nr = textureLoad(gbuf_normal_roughness, g_px, 0);
    if (dot(g_nr.xyz, g_nr.xyz) >= 0.01) {
      n = normalize(g_nr.xyz);
      mat_rough = clamp(g_nr.w, 0.04, 1.0);
      has_gbuf_n = true;
    }
  }
  if (!has_gbuf_n) {
    let sr = load_world(d_px + vec2i(1, 0), depth_dims);
    let sl = load_world(d_px - vec2i(1, 0), depth_dims);
    let sd = load_world(d_px + vec2i(0, 1), depth_dims);
    let su = load_world(d_px - vec2i(0, 1), depth_dims);
    var dx = vec3f(1.0, 0.0, 0.0);
    var has_dx = true;
    if (sr.valid && sl.valid) {
      let dr = sr.pos - c.pos;
      let dl = c.pos - sl.pos;
      dx = select(dl, dr, dot(dr, dr) < dot(dl, dl));
    } else if (sr.valid) {
      dx = sr.pos - c.pos;
    } else if (sl.valid) {
      dx = c.pos - sl.pos;
    } else {
      has_dx = false;
    }
    var dy = vec3f(0.0, 0.0, 1.0);
    var has_dy = true;
    if (sd.valid && su.valid) {
      let dd = sd.pos - c.pos;
      let du = c.pos - su.pos;
      dy = select(du, dd, dot(dd, dd) < dot(du, du));
    } else if (sd.valid) {
      dy = sd.pos - c.pos;
    } else if (su.valid) {
      dy = c.pos - su.pos;
    } else {
      has_dy = false;
    }
    if (has_dx && has_dy) {
      let raw_n = cross(dx, dy);
      let area2 = dot(raw_n, raw_n);
      let ref2 = dot(dx, dx) * dot(dy, dy);
      if (area2 > 1e-12 * ref2 && ref2 > 0.0) {
        n = raw_n * inverseSqrt(area2);
      }
    }
  }
  if (dot(n, view_dir) < 0.0) {
    n = -n;
  }
  var mv = vec2f(0.0);
  var used_obj_vel = false;
  if ((u.dims.w & 1u) != 0u) {
    let v_dims = vec2i(textureDimensions(velocity_tex, 0));
    let v_px = clamp(vec2i((vec2f(px) + vec2f(0.5)) * vec2f(v_dims) / vec2f(out_dims)), vec2i(0), v_dims - vec2i(1));
    let obj_v = textureLoad(velocity_tex, v_px, 0).xy;
    if (abs(obj_v.x) < 100.0 && abs(obj_v.y) < 100.0) {
      mv = obj_v + u.jitter_delta.xy;
      used_obj_vel = true;
    }
  }
  var static_mv = mv;
  var has_static_mv = false;
  let curr_uv = (vec2f(d_px) + vec2f(0.5)) / vec2f(f32(depth_dims.x), f32(depth_dims.y));
  if (u.dims.z != 0u) {
    let pclip = u.prev_vp * vec4f(c.pos, 1.0);
    if (abs(pclip.w) > 1e-6) {
      let pndc = pclip.xy / pclip.w;
      let prev_uv = vec2f(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
      static_mv = curr_uv - prev_uv;
      has_static_mv = true;
      if (!used_obj_vel) {
        mv = static_mv;
      }
    }
  }
  let hit_dist = max(textureLoad(rt_refl_tex, px, 0).a, 0.0);
  // Specular virtual hit-point parallax reprojection: virtual reflected image sits at (cam_dist + hit_dist)
  // along the incoming view ray; add parallax delta onto surface motion so moving-object velocity still works.
  var spec_mv = mv;
  if (has_static_mv && hit_dist > 1e-3 && hit_dist < 50.0) {
    let virt_pos = u.cam_and_clear.xyz - view_dir * (dist + hit_dist);
    let vclip = u.prev_vp * vec4f(virt_pos, 1.0);
    if (abs(vclip.w) > 1e-6) {
      let vndc = vclip.xy / vclip.w;
      let prev_vuv = vec2f(vndc.x * 0.5 + 0.5, 0.5 - vndc.y * 0.5);
      let virt_mv = curr_uv - prev_vuv;
      let mirror_w = clamp((1.0 - mat_rough) * (1.0 - mat_rough), 0.0, 1.0);
      spec_mv = mix(mv, mv + (virt_mv - static_mv), mirror_w);
    }
  }
  textureStore(out_depth, px, vec4f(min(dist, 65000.0), 0.0, 0.0, 1.0));
  textureStore(out_normal, px, vec4f(n, mat_rough));
  textureStore(out_motion, px, vec4f(mv, spec_mv));
}
"#;

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct RtCompUniform {
    depth_clear: f32,
    refl_weight: f32,
    gi_weight: f32,
    shadow_floor: f32,
    gi_demodulated: f32,
    di_weight: f32,
    has_gbuf: f32,
    _pad: f32,
}

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct GbufSyncUniform {
    inv_vp: [f32; 16],
    cam_and_clear: [f32; 4],
    dims: [u32; 4],
}

#[repr(C)]
#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
struct SvgfPrepUniform {
    inv_vp: [f32; 16],
    prev_vp: [f32; 16],
    cam_and_clear: [f32; 4],
    jitter_delta: [f32; 4],
    dims: [u32; 4],
}

pub(super) struct RtCompositePipelines {
    combined_bgl: wgpu::BindGroupLayout,
    combined_pipeline: wgpu::RenderPipeline,
    uniform: wgpu::Buffer,
    combined_bg: Option<([wgpu::TextureView; 7], wgpu::BindGroup)>,
}

struct SvgfTex {
    _tex: wgpu::Texture,
    view: wgpu::TextureView,
}

impl SvgfTex {
    fn new(device: &wgpu::Device, label: &str, size: (u32, u32)) -> Self {
        Self::with_format(device, label, size, wgpu::TextureFormat::Rgba16Float)
    }

    fn with_format(device: &wgpu::Device, label: &str, size: (u32, u32), format: wgpu::TextureFormat) -> Self {
        let tex = device.create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size: wgpu::Extent3d { width: size.0, height: size.1, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::STORAGE_BINDING,
            view_formats: &[],
        });
        let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
        Self { _tex: tex, view }
    }
}

struct SvgfRtBuffers {
    size: (u32, u32),
    depth: [SvgfTex; 2],
    normal: [SvgfTex; 2],
    motion: SvgfTex,
    sync_nr: SvgfTex,
    sync_am: SvgfTex,
    sync_depth: SvgfTex,
    parity: usize,
    prep_bgs: [Option<([wgpu::TextureView; 5], wgpu::BindGroup)>; 2],
    sync_bg: Option<([wgpu::TextureView; 4], wgpu::BindGroup)>,
}

struct RtFrame {
    index: u64,
    tier: u32,
    ddgi: bool,
    view_projection: Matrix,
    jitter_uv: [f32; 2],
    lighting: [[f32; 3]; 4],
}

pub(super) struct SvgfRtState {
    sync_pipe: wgpu::ComputePipeline,
    sync_bgl: wgpu::BindGroupLayout,
    sync_u: wgpu::Buffer,
    prep_pipe: wgpu::ComputePipeline,
    prep_bgl: wgpu::BindGroupLayout,
    prep_u: wgpu::Buffer,
    diffuse: SvgfMultiDenoiser,
    refl: SvgfDenoiser,
    buffers: Option<SvgfRtBuffers>,
    previous: Option<RtFrame>,
}

impl SvgfRtState {
    fn new(device: &wgpu::Device) -> Self {
        let ro_tex = |binding: u32| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::COMPUTE,
            ty: wgpu::BindingType::Texture {
                sample_type: wgpu::TextureSampleType::Float { filterable: false },
                view_dimension: wgpu::TextureViewDimension::D2,
                multisampled: false,
            },
            count: None,
        };
        let depth_tex = |binding: u32| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::COMPUTE,
            ty: wgpu::BindingType::Texture {
                sample_type: wgpu::TextureSampleType::Depth,
                view_dimension: wgpu::TextureViewDimension::D2,
                multisampled: false,
            },
            count: None,
        };
        let wo_tex = |binding: u32| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::COMPUTE,
            ty: wgpu::BindingType::StorageTexture {
                access: wgpu::StorageTextureAccess::WriteOnly,
                format: wgpu::TextureFormat::Rgba16Float,
                view_dimension: wgpu::TextureViewDimension::D2,
            },
            count: None,
        };
        let wo_r32f = |binding: u32| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::COMPUTE,
            ty: wgpu::BindingType::StorageTexture {
                access: wgpu::StorageTextureAccess::WriteOnly,
                format: wgpu::TextureFormat::R32Float,
                view_dimension: wgpu::TextureViewDimension::D2,
            },
            count: None,
        };
        let sync_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("rt_gbuf_sync_bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::COMPUTE,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: wgpu::BufferSize::new(size_of::<GbufSyncUniform>() as u64),
                    },
                    count: None,
                },
                ro_tex(1),
                depth_tex(2),
                ro_tex(3),
                ro_tex(4),
                wo_tex(5),
                wo_tex(6),
                wo_r32f(7),
            ],
        });
        let sync_module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("rt_gbuf_sync_wgsl"),
            source: wgpu::ShaderSource::Wgsl(GBUF_SYNC_WGSL.into()),
        });
        let sync_pl = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("rt_gbuf_sync_pl"),
            bind_group_layouts: &[Some(&sync_bgl)],
            immediate_size: 0,
        });
        let sync_pipe = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
            label: Some("rt_gbuf_sync_pipe"),
            layout: Some(&sync_pl),
            module: &sync_module,
            entry_point: Some("sync_gbuf"),
            compilation_options: Default::default(),
            cache: crate::pipeline_cache::active().as_ref(),
        });
        let sync_u = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("rt_gbuf_sync_u"),
            size: size_of::<GbufSyncUniform>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let prep_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("svgf_rt_prep_bgl"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::COMPUTE,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: wgpu::BufferSize::new(size_of::<SvgfPrepUniform>() as u64),
                    },
                    count: None,
                },
                ro_tex(1),
                wo_tex(2),
                wo_tex(3),
                wo_tex(4),
                ro_tex(5),
                ro_tex(6),
                ro_tex(7),
                ro_tex(8),
            ],
        });
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("svgf_rt_prep_wgsl"),
            source: wgpu::ShaderSource::Wgsl(SVGF_PREP_WGSL.into()),
        });
        let pl = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("svgf_rt_prep_pl"),
            bind_group_layouts: &[Some(&prep_bgl)],
            immediate_size: 0,
        });
        let prep_pipe = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
            label: Some("svgf_rt_prep_pipe"),
            layout: Some(&pl),
            module: &module,
            entry_point: Some("prep"),
            compilation_options: Default::default(),
            cache: crate::pipeline_cache::active().as_ref(),
        });
        let prep_u = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("svgf_rt_prep_u"),
            size: size_of::<SvgfPrepUniform>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        Self {
            sync_pipe,
            sync_bgl,
            sync_u,
            prep_pipe,
            prep_bgl,
            prep_u,
            diffuse: SvgfMultiDenoiser::new(device),
            refl: SvgfDenoiser::new(device),
            buffers: None,
            previous: None,
        }
    }

    pub(super) fn reset_history(&mut self) {
        self.diffuse.reset_history();
        self.refl.reset_history();
        self.previous = None;
    }
}

impl WiredPasses {
    fn ensure_rt_composite(&mut self, device: &wgpu::Device) -> &mut RtCompositePipelines {
        self.rt_composite.get_or_insert_with(|| {
            let tex_entry = |binding: u32| wgpu::BindGroupLayoutEntry {
                binding,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: false },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            };
            let u_entry = |binding: u32| wgpu::BindGroupLayoutEntry {
                binding,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(size_of::<RtCompUniform>() as u64),
                },
                count: None,
            };
            let depth_entry = |binding: u32| wgpu::BindGroupLayoutEntry {
                binding,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Depth,
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            };
            let combined_bgl = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some("rt_combined_comp_bgl"),
                entries: &[
                    tex_entry(0),
                    tex_entry(1),
                    tex_entry(2),
                    tex_entry(3),
                    u_entry(4),
                    tex_entry(5),
                    tex_entry(6),
                    depth_entry(7),
                ],
            });
            let combined_pl = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("rt_combined_comp_pl"),
                bind_group_layouts: &[Some(&combined_bgl)],
                immediate_size: 0,
            });
            let combined_mod = device.create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("rt_combined_comp"),
                source: wgpu::ShaderSource::Wgsl(RT_COMBINED_WGSL.into()),
            });
            let combined_pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some("rt_combined_comp"),
                layout: Some(&combined_pl),
                vertex: wgpu::VertexState {
                    module: &combined_mod,
                    entry_point: Some("vs"),
                    compilation_options: Default::default(),
                    buffers: &[],
                },
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                fragment: Some(wgpu::FragmentState {
                    module: &combined_mod,
                    entry_point: Some("fs_combined"),
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::ColorTargetState {
                        format: SCENE_FORMAT,
                        blend: Some(wgpu::BlendState {
                            color: wgpu::BlendComponent {
                                src_factor: wgpu::BlendFactor::One,
                                dst_factor: wgpu::BlendFactor::OneMinusSrcAlpha,
                                operation: wgpu::BlendOperation::Add,
                            },
                            alpha: wgpu::BlendComponent {
                                src_factor: wgpu::BlendFactor::Zero,
                                dst_factor: wgpu::BlendFactor::One,
                                operation: wgpu::BlendOperation::Add,
                            },
                        }),
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                }),
                multiview_mask: None,
                cache: crate::pipeline_cache::active().as_ref(),
            });
            let uniform = device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("rt_comp_u"),
                size: size_of::<RtCompUniform>() as u64,
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            RtCompositePipelines { combined_bgl, combined_pipeline, uniform, combined_bg: None }
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn composite_ray_tracing(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        encoder: &mut wgpu::CommandEncoder,
        scene_view: &wgpu::TextureView,
        depth_r32f: &wgpu::TextureView,
        sao_view: &wgpu::TextureView,
        refl_view: Option<&wgpu::TextureView>,
        gi_view: Option<&wgpu::TextureView>,
        di_view: Option<&wgpu::TextureView>,
        gbuf_albedo_metallic: Option<&wgpu::TextureView>,
        gbuf_depth: Option<&wgpu::TextureView>,
        gi_demodulated: bool,
        tier: u32,
        depth_clear: f32,
        ddgi_active: bool,
        has_csm: bool,
    ) {
        let dummy_gbuf = self.dummy_rgba16f_view(device);
        let dummy_depth32 = self.dummy_depth32_view(device);
        let gbuf_am_bind = gbuf_albedo_metallic.unwrap_or(&dummy_gbuf);
        let gbuf_depth_bind = gbuf_depth.unwrap_or(&dummy_depth32);
        let has_bounce = tier >= 2 && refl_view.is_some();
        let rv = if has_bounce { refl_view.unwrap() } else { &dummy_gbuf };
        let gv = if has_bounce { gi_view.unwrap_or(rv) } else { &dummy_gbuf };
        let di_bind = if has_bounce { di_view.unwrap_or(&dummy_gbuf) } else { &dummy_gbuf };
        let comp = self.ensure_rt_composite(device);
        let cfg = RtCompUniform {
            depth_clear,
            refl_weight: if has_bounce { 1.0 } else { 0.0 },
            gi_weight: if has_bounce && !ddgi_active { 0.85 } else { 0.0 },
            shadow_floor: if has_csm { 0.84 } else { 0.25 },
            gi_demodulated: if has_bounce && gi_demodulated && gbuf_albedo_metallic.is_some() { 1.0 } else { 0.0 },
            // Pen's forward PBR (`surface_lobes.wgsl`) scales direct lights by PI relative to physical 1/PI BRDFs.
            di_weight: if has_bounce && di_view.is_some() { std::f32::consts::PI } else { 0.0 },
            has_gbuf: if gbuf_depth.is_some() && gbuf_albedo_metallic.is_some() { 1.0 } else { 0.0 },
            _pad: 0.0,
        };
        queue.write_buffer(&comp.uniform, 0, bytemuck::bytes_of(&cfg));
        let key_views = [depth_r32f, rv, gv, sao_view, gbuf_am_bind, di_bind, gbuf_depth_bind];
        let hit = matches!(
            &comp.combined_bg,
            Some((cached, _)) if cached.iter().zip(key_views.iter()).all(|(a, b)| a == *b)
        );
        if !hit {
            let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("rt_combined_comp_bg"),
                layout: &comp.combined_bgl,
                entries: &[
                    wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(depth_r32f) },
                    wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(rv) },
                    wgpu::BindGroupEntry { binding: 2, resource: wgpu::BindingResource::TextureView(gv) },
                    wgpu::BindGroupEntry { binding: 3, resource: wgpu::BindingResource::TextureView(sao_view) },
                    wgpu::BindGroupEntry { binding: 4, resource: comp.uniform.as_entire_binding() },
                    wgpu::BindGroupEntry { binding: 5, resource: wgpu::BindingResource::TextureView(gbuf_am_bind) },
                    wgpu::BindGroupEntry { binding: 6, resource: wgpu::BindingResource::TextureView(di_bind) },
                    wgpu::BindGroupEntry { binding: 7, resource: wgpu::BindingResource::TextureView(gbuf_depth_bind) },
                ],
            });
            comp.combined_bg = Some((key_views.map(Clone::clone), bg));
        }
        let (_, combined_bg) = comp.combined_bg.as_ref().unwrap();
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("rt_combined_composite"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: scene_view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations { load: wgpu::LoadOp::Load, store: wgpu::StoreOp::Store },
            })],
            ..Default::default()
        });
        pass.set_pipeline(&comp.combined_pipeline);
        pass.set_bind_group(0, combined_bg, &[]);
        pass.draw(0..3, 0..1);
    }
}

fn rt_grid_size(size: (u32, u32), binding_bytes: u64) -> (u32, u32) {
    let max_pixels = (binding_bytes / crate::restir_specular::RESERVOIR_STRIDE).max(1);
    let mut divisor = if size.0 > 128 || size.1 > 128 { 2 } else { 1 };
    loop {
        let grid = (size.0.div_ceil(divisor), size.1.div_ceil(divisor));
        if u64::from(grid.0) * u64::from(grid.1) <= max_pixels {
            return grid;
        }
        divisor += 1;
    }
}

impl State {
    /// Runs half-resolution `TlasRayTracer` (`quality.ray_tracing >= 1`) fed directly by the
    /// rasterized Thin G-Buffer (zero primary TLAS material-lookup rays, exact skinned/instanced/sheared
    /// normals & per-instance material overrides), optional Tier-3 `RestirRenderer` ReSTIR GI
    /// (spatiotemporal Jacobian Pairwise MIS + thin-wall visibility validation + demodulated SVGF
    /// denoising re-modulated at full resolution), live DDGI multi-bounce at secondary hits, and
    /// depth-aware bilateral upsample onto the resolved 1x opaque HDR scene buffer.
    #[allow(clippy::too_many_arguments)]
    pub(in crate::renderer) fn encode_rt_wired(
        wired: &mut WiredPasses,
        built_ins: &mut BuiltIns,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        encoder: &mut wgpu::CommandEncoder,
        frame: &RenderFrame,
        frames_count: u64,
        active_proj: &Matrix,
        jitter_uv: [f32; 2],
        scene_view: &wgpu::TextureView,
        depth_only: &wgpu::TextureView,
        velocity_view: Option<&wgpu::TextureView>,
        thin_gbuffer: Option<(&wgpu::TextureView, &wgpu::TextureView, &wgpu::TextureView)>,
        ddgi_packed_buf: Option<&wgpu::Buffer>,
        scene_size: (u32, u32),
        samples: u32,
        depth_mode: DepthMode,
    ) -> Result<()> {
        if frame.quality.ray_tracing == 0
            || !TlasRayTracer::supported(device)
            || wired.tlas_gpu.is_none()
            || !crate::deferred_shaders::ready_all(&[
                "tlas_traversal.wgsl",
                "tlas_raytrace.wgsl",
                "svgf.wgsl",
                "restir.wgsl",
                "restir_specular.wgsl",
                "sharc.wgsl",
            ])
        {
            return Ok(());
        }
        let ddgi_active = ddgi_packed_buf.is_some();
        let depth_clear = depth_mode.clear_value();
        let depth_r32f = wired.resolve_msaa_depth(device, built_ins, encoder, depth_only, scene_size, samples);
        let limits = device.limits();
        let rt_size = rt_grid_size(scene_size, limits.max_storage_buffer_binding_size.min(limits.max_buffer_size));
        let active_vp = multiply(active_proj, &frame.view);
        let inv_vp = invert(&active_vp);
        let eye = invert(&frame.view);
        let camera_pos = [eye[12], eye[13], eye[14]];
        let sun_raw = [-frame.light_direction.x, -frame.light_direction.y, -frame.light_direction.z];
        let sun_len = (sun_raw[0] * sun_raw[0] + sun_raw[1] * sun_raw[1] + sun_raw[2] * sun_raw[2]).sqrt();
        let sun_direction = if sun_len > 1e-6 {
            [sun_raw[0] / sun_len, sun_raw[1] / sun_len, sun_raw[2] / sun_len]
        } else {
            [0.0, 1.0, 0.0]
        };
        let sun_color = [frame.light_color.x.max(0.0), frame.light_color.y.max(0.0), frame.light_color.z.max(0.0)];
        let (sky_zenith, sky_horizon) = resolve_rt_sky_colors(frame);
        let local_lights = pack_rt_local_lights(frame);

        let tier = frame.quality.ray_tracing;
        // A disabled or resized RT pass cannot reuse buffers from an earlier lighting mode.
        let previous = wired.rt_history.svgf_rt.as_ref().and_then(|state| {
            state.previous.as_ref().filter(|previous| {
                !frame.exposure.cut
                    && previous.index + 1 == frames_count
                    && previous.tier == tier
                    && previous.ddgi == ddgi_active
                    && state.buffers.as_ref().is_some_and(|buffers| buffers.size == rt_size)
            })
        });
        let has_prev = previous.is_some();
        // The multisampled grid holds still at rest for both FSR and native TAA.
        // Let diffuse light integrate more samples there while disocclusions and
        // sudden lighting changes still invalidate history per pixel.
        let stable_grid = samples > 1 && previous.is_some_and(|old| old.view_projection == active_vp);
        let diffuse_alpha = if stable_grid { 0.025 } else { 0.05 };
        // An abrupt change to the sun or sky invalidates accumulated diffuse light even
        // where depth and normals still match. Small daylight changes retain history.
        let lighting = [sun_direction, sun_color, sky_zenith, sky_horizon];
        let lighting_cut = previous.is_some_and(|old| {
            old.lighting
                .iter()
                .flatten()
                .zip(lighting.iter().flatten())
                .any(|(a, b)| (a - b).abs() > 0.25 * a.abs().max(b.abs()).max(0.1))
        });
        let prev_vp = previous.map_or(active_vp, |previous| previous.view_projection);
        // The shared motion texture has unjittered velocities. RT histories live on the jittered
        // render grid, unlike the resolved FSR history.
        let jitter_delta = previous
            .map_or([0.0; 2], |previous| [jitter_uv[0] - previous.jitter_uv[0], jitter_uv[1] - previous.jitter_uv[1]]);
        let use_restir_di = tier >= 3 && thin_gbuffer.is_some() && has_active_point_spot_lights(frame);
        let use_restir_gi = tier >= 3 && !ddgi_active && thin_gbuffer.is_some();
        let use_restir_specular = tier >= 3 && thin_gbuffer.is_some();
        let use_sharc = use_restir_gi;
        if use_sharc {
            if wired.sharc.is_none() {
                wired.sharc = Some(SharcCache::new(device, SharcConfig::default())?);
                wired.sharc_needs_clear = true;
            }
            if let Some(sharc) = wired.sharc.as_ref()
                && (wired.sharc_frame != Some(frames_count) || wired.sharc_needs_clear)
            {
                let sharc_reset = wired.sharc_needs_clear;
                let sharc_params = SharcParams {
                    camera_pos,
                    frame_index: u32::try_from(frames_count & 0xffff_ffff).unwrap_or(0),
                    reset: sharc_reset,
                    enabled: true,
                };
                sharc.update_uniform(queue, &sharc_params);
                if sharc_reset {
                    sharc.clear(encoder);
                    wired.sharc_needs_clear = false;
                } else {
                    sharc.resolve_uploaded(encoder, true);
                }
                wired.sharc_frame = Some(frames_count);
            }
        }
        let sharc_ref = if use_sharc { wired.sharc.as_ref() } else { None };

        let params = TlasRayTraceParams {
            view_projection: active_vp,
            camera_pos,
            depth_clear,
            sun_direction,
            sun_angular_radius: 0.015,
            sun_color,
            sky_zenith,
            sky_horizon,
            surface_roughness: if tier >= 2 { 0.12 } else { 0.45 },
            ao_radius: 2.0,
            max_ray_distance: 64.0,
            shadow_samples: 1,
            ao_samples: 4,
            reflection_samples: if tier >= 2 && !use_restir_specular { 2 } else { 0 },
            gi_samples: if tier >= 2 && !ddgi_active && !use_restir_gi { 1 } else { 0 },
            gi_bounce_scale: 1.0,
            frame_seed: (frames_count % 4096) as f32 * 0.618_034,
            normal_bias: 0.015,
            visibility_mask: u32::MAX,
        };
        let svgf = wired.rt_history.svgf_rt.get_or_insert_with(|| Box::new(SvgfRtState::new(device)));
        let resized = !matches!(&svgf.buffers, Some(b) if b.size == rt_size);
        if resized {
            svgf.buffers = Some(SvgfRtBuffers {
                size: rt_size,
                depth: [
                    SvgfTex::new(device, "svgf_rt_depth_0", rt_size),
                    SvgfTex::new(device, "svgf_rt_depth_1", rt_size),
                ],
                normal: [
                    SvgfTex::new(device, "svgf_rt_normal_0", rt_size),
                    SvgfTex::new(device, "svgf_rt_normal_1", rt_size),
                ],
                motion: SvgfTex::new(device, "svgf_rt_motion", rt_size),
                sync_nr: SvgfTex::new(device, "rt_sync_nr", rt_size),
                sync_am: SvgfTex::new(device, "rt_sync_am", rt_size),
                sync_depth: SvgfTex::with_format(device, "rt_sync_depth", rt_size, wgpu::TextureFormat::R32Float),
                parity: 0,
                prep_bgs: [None, None],
                sync_bg: None,
            });
            svgf.reset_history();
        }
        let synced_gbuf = if let Some((gbuf_nr, gbuf_am, gbuf_depth)) = thin_gbuffer {
            let sync_u = GbufSyncUniform {
                inv_vp,
                cam_and_clear: [camera_pos[0], camera_pos[1], camera_pos[2], depth_clear],
                dims: [rt_size.0, rt_size.1, 0, 0],
            };
            queue.write_buffer(&svgf.sync_u, 0, bytemuck::bytes_of(&sync_u));
            let bufs = svgf.buffers.as_mut().unwrap();
            let sync_views = [&depth_r32f, gbuf_depth, gbuf_nr, gbuf_am];
            let sync_hit = matches!(
                &bufs.sync_bg,
                Some((cached, _)) if cached.iter().zip(sync_views.iter()).all(|(a, b)| a == *b)
            );
            if !sync_hit {
                let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
                    label: Some("rt_gbuf_sync_bg"),
                    layout: &svgf.sync_bgl,
                    entries: &[
                        wgpu::BindGroupEntry { binding: 0, resource: svgf.sync_u.as_entire_binding() },
                        wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(&depth_r32f) },
                        wgpu::BindGroupEntry { binding: 2, resource: wgpu::BindingResource::TextureView(gbuf_depth) },
                        wgpu::BindGroupEntry { binding: 3, resource: wgpu::BindingResource::TextureView(gbuf_nr) },
                        wgpu::BindGroupEntry { binding: 4, resource: wgpu::BindingResource::TextureView(gbuf_am) },
                        wgpu::BindGroupEntry {
                            binding: 5,
                            resource: wgpu::BindingResource::TextureView(&bufs.sync_nr.view),
                        },
                        wgpu::BindGroupEntry {
                            binding: 6,
                            resource: wgpu::BindingResource::TextureView(&bufs.sync_am.view),
                        },
                        wgpu::BindGroupEntry {
                            binding: 7,
                            resource: wgpu::BindingResource::TextureView(&bufs.sync_depth.view),
                        },
                    ],
                });
                bufs.sync_bg = Some((sync_views.map(Clone::clone), bg));
            }
            let (_, sync_bg) = bufs.sync_bg.as_ref().unwrap();
            {
                let ts = crate::renderer::timing::scope(crate::renderer::timing::Span::Scene);
                let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                    label: Some("rt_gbuf_sync"),
                    timestamp_writes: ts.compute(),
                });
                pass.set_pipeline(&svgf.sync_pipe);
                pass.set_bind_group(0, sync_bg, &[]);
                pass.dispatch_workgroups(rt_size.0.div_ceil(8), rt_size.1.div_ceil(8), 1);
            }
            Some((bufs.sync_nr.view.clone(), bufs.sync_am.view.clone(), bufs.sync_depth.view.clone()))
        } else {
            None
        };

        let tlas = wired.tlas_gpu.as_ref().unwrap();
        let rt = wired.ray_tracer.get_or_insert_with(|| TlasRayTracer::new(device));
        let rt_depth = synced_gbuf.as_ref().map_or(&depth_r32f, |(_, _, sd)| sd);
        rt.trace_with_scene_gbuffer_sharc(
            device,
            encoder,
            tlas,
            rt_depth,
            rt_size,
            &params,
            &local_lights,
            ddgi_packed_buf,
            true,
            synced_gbuf.as_ref().map(|(nr, am, _)| (nr, am)),
            sharc_ref,
        )?;
        let raw_sao = rt.shadow_ao_view().cloned();
        let mut raw_refl = rt.reflection_view().cloned();
        let mut raw_refl_motion: Option<wgpu::TextureView> = None;
        let mut raw_gi = rt.gi_view().cloned();
        let mut raw_di: Option<wgpu::TextureView> = None;
        let mut gi_demodulated = false;

        if (use_restir_di || use_restir_gi || use_restir_specular)
            && let Some((sync_nr, sync_am, sync_depth)) = synced_gbuf.as_ref()
        {
            let frame_idx = u32::try_from(frames_count & 0xffff_ffff).unwrap_or(0);
            if use_restir_di || use_restir_gi {
                // Zero primary sky on additive composite so forward sky ambient is never double-counted
                // (RTAO already attenuates sky occlusion); ReSTIR GI adds local surface/emissive bounce.
                let restir_params = RestirParams {
                    view_projection: active_vp,
                    prev_view_projection: prev_vp,
                    jitter_delta,
                    camera_pos,
                    depth_clear,
                    sun_direction,
                    sun_color,
                    sky_zenith: [0.0; 3],
                    sky_horizon: [0.0; 3],
                    max_ray_distance: 64.0,
                    normal_bias: 0.015,
                    visibility_mask: u32::MAX,
                    frame_index: frame_idx,
                    enable_di: use_restir_di,
                    enable_gi: use_restir_gi,
                    reset_history: !has_prev,
                    gi_bounce_scale: 1.0,
                };
                // When ReSTIR DI is active, supply ONLY point/spot lights so LTC area lights (still shaded
                // analytically on opaque pixels via `Clusters::area_only_group()`) are never double-counted.
                let point_spot_lights;
                let restir_lights: &[RtLocalLight] = if use_restir_di {
                    point_spot_lights = pack_rt_point_spot_lights(frame);
                    &point_spot_lights
                } else {
                    &local_lights[..local_lights.len().min(RESTIR_MAX_LIGHTS)]
                };
                let restir_inputs = RestirInputs {
                    depth: sync_depth,
                    normal_roughness: sync_nr,
                    albedo_metallic: sync_am,
                    motion: velocity_view,
                    ddgi_packed: ddgi_packed_buf,
                    sharc: sharc_ref,
                };
                let restir = wired.rt_history.restir.get_or_insert_with(|| RestirRenderer::new(device));
                restir.dispatch(device, encoder, tlas, restir_inputs, rt_size, &restir_params, restir_lights)?;
                if use_restir_di {
                    raw_di = restir.di_view().cloned();
                }
                if use_restir_gi && let Some(gv) = restir.gi_view().cloned() {
                    raw_gi = Some(gv);
                    gi_demodulated = true;
                }
            }
            if use_restir_specular {
                // Zero sky on additive composite so forward sky IBL is never double-counted while
                // local glossy reflections, sun/local-light specular hits, and SHaRC/DDGI bounce shine.
                let spec_params = RestirSpecularParams {
                    view_projection: active_vp,
                    prev_view_projection: prev_vp,
                    jitter_delta,
                    camera_pos,
                    depth_clear,
                    sun_direction,
                    sun_color,
                    sky_zenith: [0.0; 3],
                    sky_horizon: [0.0; 3],
                    max_ray_distance: 64.0,
                    normal_bias: 0.015,
                    visibility_mask: u32::MAX,
                    frame_index: frame_idx,
                    max_roughness: 0.72,
                    reset_history: !has_prev,
                    gi_bounce_scale: 1.0,
                };
                let spec_inputs = RestirSpecularInputs {
                    depth: sync_depth,
                    normal_roughness: sync_nr,
                    albedo_metallic: sync_am,
                    motion: velocity_view,
                    ddgi_buf: ddgi_packed_buf,
                    sharc: sharc_ref,
                };
                let restir_spec =
                    wired.rt_history.restir_specular.get_or_insert_with(|| RestirSpecularRenderer::new(device));
                let spec_lights = &local_lights[..local_lights.len().min(RESTIR_MAX_LIGHTS)];
                let out =
                    restir_spec.dispatch(device, encoder, tlas, spec_inputs, rt_size, &spec_params, spec_lights)?;
                raw_refl = Some(out.specular_view.clone());
                raw_refl_motion = Some(out.motion_view.clone());
            }
        }

        if let Some(sao_raw_view) = raw_sao {
            let dummy_vel = wired.dummy_velocity_view(device);
            let dummy_gbuf = wired.dummy_rgba16f_view(device);
            let vel_bind = velocity_view.unwrap_or(&dummy_vel);
            let gbuf_nr_bind = synced_gbuf.as_ref().map_or(&dummy_gbuf, |(nr, _, _)| nr);
            let svgf = wired.rt_history.svgf_rt.as_mut().unwrap();
            let prep_flags = u32::from(velocity_view.is_some()) | (u32::from(thin_gbuffer.is_some()) << 1);
            let prep_u = SvgfPrepUniform {
                inv_vp,
                prev_vp,
                cam_and_clear: [camera_pos[0], camera_pos[1], camera_pos[2], depth_clear],
                jitter_delta: [jitter_delta[0], jitter_delta[1], 0.0, 0.0],
                dims: [rt_size.0, rt_size.1, u32::from(has_prev), prep_flags],
            };
            queue.write_buffer(&svgf.prep_u, 0, bytemuck::bytes_of(&prep_u));
            let bufs = svgf.buffers.as_mut().unwrap();
            let curr = bufs.parity;
            let prev = 1 - curr;
            let refl_bind = raw_refl.as_ref().unwrap_or(&sao_raw_view);
            let prep_views = [rt_depth, vel_bind, &sao_raw_view, refl_bind, gbuf_nr_bind];
            let prep_hit = matches!(
                &bufs.prep_bgs[curr],
                Some((cached, _)) if cached.iter().zip(prep_views.iter()).all(|(a, b)| a == *b)
            );
            if !prep_hit {
                let bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
                    label: Some("svgf_rt_prep_bg"),
                    layout: &svgf.prep_bgl,
                    entries: &[
                        wgpu::BindGroupEntry { binding: 0, resource: svgf.prep_u.as_entire_binding() },
                        wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(rt_depth) },
                        wgpu::BindGroupEntry {
                            binding: 2,
                            resource: wgpu::BindingResource::TextureView(&bufs.depth[curr].view),
                        },
                        wgpu::BindGroupEntry {
                            binding: 3,
                            resource: wgpu::BindingResource::TextureView(&bufs.normal[curr].view),
                        },
                        wgpu::BindGroupEntry {
                            binding: 4,
                            resource: wgpu::BindingResource::TextureView(&bufs.motion.view),
                        },
                        wgpu::BindGroupEntry { binding: 5, resource: wgpu::BindingResource::TextureView(vel_bind) },
                        wgpu::BindGroupEntry {
                            binding: 6,
                            resource: wgpu::BindingResource::TextureView(&sao_raw_view),
                        },
                        wgpu::BindGroupEntry { binding: 7, resource: wgpu::BindingResource::TextureView(refl_bind) },
                        wgpu::BindGroupEntry { binding: 8, resource: wgpu::BindingResource::TextureView(gbuf_nr_bind) },
                    ],
                });
                bufs.prep_bgs[curr] = Some((prep_views.map(Clone::clone), bg));
            }
            let (_, prep_bg) = bufs.prep_bgs[curr].as_ref().unwrap();
            {
                let ts = crate::renderer::timing::scope(crate::renderer::timing::Span::Scene);
                let mut pass = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                    label: Some("svgf_rt_prep"),
                    timestamp_writes: ts.compute(),
                });
                pass.set_pipeline(&svgf.prep_pipe);
                pass.set_bind_group(0, prep_bg, &[]);
                pass.dispatch_workgroups(rt_size.0.div_ceil(8), rt_size.1.div_ceil(8), 1);
            }
            let defaults = SvgfParams::default();
            let gi_ch = if tier >= 2 && !ddgi_active {
                raw_gi.as_ref().map(|gv| SvgfMultiChannel {
                    noisy_signal: gv,
                    min_alpha: diffuse_alpha,
                    phi_color: 4.5,
                    atrous_iterations: 3,
                    reset_history: !has_prev || lighting_cut,
                })
            } else {
                None
            };
            let di_ch = if tier >= 2 {
                raw_di.as_ref().map(|dv| SvgfMultiChannel {
                    noisy_signal: dv,
                    min_alpha: 0.12,
                    phi_color: 4.0,
                    atrous_iterations: 2,
                    reset_history: !has_prev,
                })
            } else {
                None
            };
            let diffuse_in = SvgfMultiInputs {
                channels: [
                    Some(SvgfMultiChannel {
                        noisy_signal: &sao_raw_view,
                        min_alpha: diffuse_alpha,
                        phi_color: defaults.phi_color,
                        atrous_iterations: 3,
                        reset_history: !has_prev || lighting_cut,
                    }),
                    gi_ch,
                    di_ch,
                ],
                depth: &bufs.depth[curr].view,
                prev_depth: &bufs.depth[prev].view,
                normal: &bufs.normal[curr].view,
                prev_normal: &bufs.normal[prev].view,
                motion: &bufs.motion.view,
                max_history: if stable_grid { 48.0 } else { defaults.max_history },
                depth_threshold: 0.015,
                normal_threshold: defaults.normal_threshold,
                phi_normal: defaults.phi_normal,
                phi_depth: defaults.phi_depth,
                variance_boost: defaults.variance_boost,
            };
            svgf.diffuse.denoise(device, encoder, &diffuse_in, rt_size)?;
            let denoised_sao = svgf.diffuse.output_view(0).cloned().unwrap_or(sao_raw_view);
            let denoised_gi = gi_ch.and_then(|_| svgf.diffuse.output_view(1).cloned());
            let denoised_di = di_ch.and_then(|_| svgf.diffuse.output_view(2).cloned());
            let mut denoised_refl = None;
            if tier >= 2
                && let Some(rv) = raw_refl.as_ref()
            {
                let refl_params = SvgfParams {
                    min_alpha: 0.12,
                    depth_threshold: 0.015,
                    phi_color: 4.0,
                    atrous_iterations: 3,
                    reset_history: !has_prev,
                    specular_mode: true,
                    hit_distance_adaptive: use_restir_specular,
                    ..defaults
                };
                let refl_motion = raw_refl_motion.as_ref().unwrap_or(&bufs.motion.view);
                let refl_in = SvgfInputs {
                    noisy_signal: rv,
                    depth: &bufs.depth[curr].view,
                    prev_depth: &bufs.depth[prev].view,
                    normal: &bufs.normal[curr].view,
                    prev_normal: &bufs.normal[prev].view,
                    motion: refl_motion,
                };
                svgf.refl.denoise(device, encoder, &refl_in, rt_size, &refl_params)?;
                denoised_refl = svgf.refl.output_view().cloned();
            }
            bufs.parity = prev;
            svgf.previous = Some(RtFrame {
                index: frames_count,
                tier,
                ddgi: ddgi_active,
                view_projection: active_vp,
                jitter_uv,
                lighting,
            });
            let has_csm = !frame.cascades.is_empty() && frame.shadow.texels > 0;
            wired.composite_ray_tracing(
                device,
                queue,
                encoder,
                scene_view,
                &depth_r32f,
                &denoised_sao,
                denoised_refl.as_ref(),
                denoised_gi.as_ref(),
                denoised_di.as_ref(),
                thin_gbuffer.map(|(_, am, _)| am),
                thin_gbuffer.map(|(_, _, d)| d),
                gi_demodulated,
                tier,
                depth_clear,
                ddgi_active,
                has_csm,
            );
        }

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::rt_grid_size;

    #[test]
    fn restir_grid_fits_4k_and_larger_devices() {
        let limit = 128 * 1024 * 1024;
        assert_eq!(rt_grid_size((3840, 2160), limit), (1920, 1080));
        assert_eq!(rt_grid_size((4096, 2160), limit), (1366, 720));
        let (width, height) = rt_grid_size((7680, 4320), 16 * 1024 * 1024);
        assert!(u64::from(width) * u64::from(height) * 64 <= 16 * 1024 * 1024);
    }
}
