struct PackParams {
  slot: u32,
  _pad0: u32,
  _pad1: u32,
  _pad2: u32,
};
@group(0) @binding(0) var<uniform> params: PackParams;
@group(0) @binding(1) var cookie_tex: texture_2d<f32>;
@group(0) @binding(2) var cookie_samp: sampler;
@group(0) @binding(3) var<storage, read_write> area_buf: array<vec4f>;

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3u) {
  if (id.x >= 32u || id.y >= 32u) {
    return;
  }
  let uv = (vec2f(id.xy) + vec2f(0.5)) / 32.0;
  let c = textureSampleLevel(cookie_tex, cookie_samp, uv, 0.0);
  area_buf[8512u + params.slot * 1024u + id.y * 32u + id.x] = c;
}
