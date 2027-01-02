struct TileParams {
  dst_origin: vec2u,
  tile_size: u32,
  mode: u32, // 0 = copy RGBA from src0, 1 = RG from src0.r & src1.g, 2 = RGB from src0 & A from src1.r
  clamp_edges: u32,
  _pad0: u32,
  _pad1: u32,
  _pad2: u32,
};

@group(0) @binding(0) var<uniform> params: TileParams;
@group(0) @binding(1) var src0: texture_2d<f32>;
@group(0) @binding(2) var src1: texture_2d<f32>;
@group(0) @binding(3) var samp: sampler;
@group(0) @binding(4) var dst_atlas: texture_storage_2d<rgba8unorm, write>;

@compute @workgroup_size(8, 8, 1)
fn pack_tile(@builtin(global_invocation_id) gid: vec3u) {
  let cell = params.tile_size + 2u;
  if (gid.x >= cell || gid.y >= cell) {
    return;
  }
  let inner = f32(params.tile_size);
  let raw_uv = (vec2f(f32(gid.x) - 0.5, f32(gid.y) - 0.5)) / inner;
  let uv = select(fract(raw_uv), clamp(raw_uv, vec2f(0.0), vec2f(1.0)), params.clamp_edges != 0u);
  let a = textureSampleLevel(src0, samp, uv, 0.0);
  var out_val = a;
  if (params.mode == 1u) {
    let b = textureSampleLevel(src1, samp, uv, 0.0);
    out_val = vec4f(a.r, b.g, a.b, 1.0);
  } else if (params.mode == 2u) {
    let b = textureSampleLevel(src1, samp, uv, 0.0);
    out_val = vec4f(a.rgb, b.a);
  }
  textureStore(dst_atlas, vec2i(params.dst_origin + gid.xy), out_val);
}
