struct OitOutput {
  @location(0) accum: vec4f,
  @location(1) reveal: f32,
};

// McGuire & Bavoil (2013) Equation 9 depth-aware weight function (compatible with forward-Z and reversed-Z).
fn oit_weight(linear_depth: f32, alpha: f32) -> f32 {
  let z = max(abs(linear_depth), 0.01);
  let w = alpha / (1e-5 + pow(z / 5.0, 2.0) + pow(z / 200.0, 6.0));
  return clamp(w, 1e-2, 3000.0);
}

fn oit_pack(rgb: vec3f, alpha: f32, linear_depth: f32) -> OitOutput {
  let a = clamp(alpha, 0.0, 1.0);
  let w = oit_weight(linear_depth, a);
  return OitOutput(vec4f(rgb * a, a) * w, a);
}
