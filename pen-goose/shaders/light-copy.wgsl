@group(0) @binding(0) var src_tex: texture_2d<f32>;
@group(0) @binding(1) var src_samp: sampler;

struct BlitOut {
  @builtin(position) pos: vec4f,
  @location(0) uv: vec2f,
};

@vertex fn vs(@builtin(vertex_index) idx: u32) -> BlitOut {
  let u = f32((idx << 1u) & 2u);
  let v = f32(idx & 2u);
  return BlitOut(vec4f(u * 2.0 - 1.0, 1.0 - v * 2.0, 0.0, 1.0), vec2f(u, v));
}

@fragment fn fs(in: BlitOut) -> @location(0) vec4f {
  return textureSampleLevel(src_tex, src_samp, in.uv, 0.0);
}
