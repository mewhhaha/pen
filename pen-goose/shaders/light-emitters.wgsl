struct EmitterGpu {
  geom: vec4f,
  material: vec4f,
  kind: vec4u,
};

@group(0) @binding(0) var<uniform> viewport: vec4f;
@group(0) @binding(1) var<storage, read> emitters: array<EmitterGpu>;

struct VsOut {
  @builtin(position) clip: vec4f,
  @location(0) center_r2: vec4f,
  @location(1) material: vec4f,
  @location(2) @interpolate(flat) is_rect: u32,
};

@vertex fn vs(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32) -> VsOut {
  let e = emitters[ii];
  let is_rect = e.kind.x;
  var p0: vec2f;
  var p1: vec2f;
  var r2 = 0.0;
  if (is_rect != 0u) {
    p0 = e.geom.xy;
    p1 = e.geom.xy + max(e.geom.zw, vec2f(0.0));
  } else {
    let r = max(e.geom.z, 0.0);
    p0 = e.geom.xy - vec2f(r + 1.0);
    p1 = e.geom.xy + vec2f(r + 1.0);
    r2 = r * r;
  }
  var corner = vec2f(0.0);
  switch vi {
    case 0u: { corner = vec2f(p0.x, p0.y); }
    case 1u: { corner = vec2f(p1.x, p0.y); }
    case 2u: { corner = vec2f(p1.x, p1.y); }
    case 3u: { corner = vec2f(p0.x, p0.y); }
    case 4u: { corner = vec2f(p1.x, p1.y); }
    default: { corner = vec2f(p0.x, p1.y); }
  }
  let ndc = vec2f(
    (corner.x / max(viewport.x, 1.0)) * 2.0 - 1.0,
    1.0 - (corner.y / max(viewport.y, 1.0)) * 2.0,
  );
  var out: VsOut;
  out.clip = vec4f(ndc, 0.0, 1.0);
  out.center_r2 = vec4f(e.geom.xy, r2, 0.0);
  out.material = e.material;
  out.is_rect = is_rect;
  return out;
}

@fragment fn fs(in: VsOut) -> @location(0) vec4f {
  if (in.is_rect == 0u) {
    let d = in.clip.xy - in.center_r2.xy;
    if (dot(d, d) > in.center_r2.z) {
      discard;
    }
  }
  return vec4f(in.material.rgb, clamp(in.material.a, 0.0, 1.0));
}
