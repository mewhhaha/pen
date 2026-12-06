// A material shader: what pen-render binds for every draw (group 0, the
// frame's scene, its sky light and the sun's shadows; group 1, the draw and its
// material; group 2, the frame's point and spot lights) and the mesh's vertex
// layout. This one lights the material's color as a standard surface: the
// sun, shadowed (`sun_shadow`: the cascaded maps, filtered, and contact
// shadows, as the game asks), the sky's light all round (the game's probe
// volume where it has one, else its sky) and its reflections, and the frame's
// lights, through a GGX base lobe with a clear coat, sheen, anisotropy,
// transmission and subsurface lobes to turn on (see shader_lobes below, and
// materials.md). The leading fields of each struct are fixed; a shader
// declares as many of them as it reads, but the shadows need the whole Scene
// through `shadow_params`.
struct Scene {
  view: mat4x4f,
  projection: mat4x4f,
  ambient: vec4f,
  light_direction: vec4f,
  light_color: vec4f,
  light_view_projection: mat4x4f,
  shadow: vec4f,
  zenith: vec4f,
  horizon: vec4f,
  ground: vec4f,
  eye: vec4f,
  cascades: vec4f,
  cascade_view_projection: array<mat4x4f, 4>,
  cascade_texels: array<vec4f, 4>,
  shadow_params: vec4f,
  style: vec4f,
};
struct Draw {
  model: mat4x4f,
  normal: mat4x4f,
  color: vec4f,
  settings: vec4f,
  parameters: vec4f,
  // The draw's `extra` vectors, whatever the game sends (zero past them).
  extra: array<vec4f, 32>,
  // The material's `surface` block: clearcoat, clearcoat roughness, sheen
  // roughness, anisotropy; sheen color, anisotropy rotation; transmission,
  // ior, thickness, attenuation distance; attenuation color, specular;
  // specular color, emissive strength (see `surface_apply_block`).
  surface: array<vec4f, 5>,
  // KHR_texture_transform (offset.xy, scale.xy), (cos(rot), sin(rot), orm_map, emissive_map),
  // (atlas_tile_mask, has_base_texture, 0, 0), and (iridescence, iridescence_ior, thickness_min, thickness_max).
  uv_transform: vec4f,
  maps: vec4f,
  atlas: vec4f,
  iridescence: vec4f,
};
@group(0) @binding(0) var<uniform> scene: Scene;
@group(1) @binding(0) var<uniform> draw: Draw;
@group(1) @binding(1) var base_texture: texture_2d<f32>;
@group(1) @binding(2) var base_sampler: sampler;
@group(1) @binding(4) var layer_texture: texture_2d<f32>;

#include "pen/lighting.wgsl"

struct Vertex {
  @location(0) position: vec3f,
  @location(1) normal: vec3f,
  @location(2) uv: vec2f,
  @location(12) uv1: vec2f,
};
struct Surface {
  @builtin(position) position: vec4f,
  @location(0) normal: vec3f,
  @location(1) world: vec3f,
  @location(2) uv: vec2f,
  @location(3) uv1: vec2f,
};

@vertex fn vertex(input: Vertex) -> Surface {
  var output: Surface;
  let world = draw.model * vec4f(input.position, 1.0);
  output.position = scene.projection * scene.view * world;
  output.normal = (draw.normal * vec4f(input.normal, 0.0)).xyz;
  output.world = world.xyz;
  output.uv = input.uv;
  output.uv1 = input.uv1;
  return output;
}

// The lobes this material has, as `surface_*` flags: constants, so that the
// compiler leaves out the ones it does not have. The base lobe (a GGX highlight
// and Lambert's diffuse, the sky's reflection) is always there. Name the others
// to read their parameters from the material's `surface` block:
//   const shader_lobes: u32 = surface_coat | surface_sheen;
// surface_coat (clearcoat, clearcoatRoughness: a glossy layer over the
// material), surface_sheen (sheenColor, sheenRoughness: cloth), surface_anisotropy
// (anisotropy, anisotropyRotation: brushed metal; needs a frame, below),
// surface_specular (ior, specular, specularColor change the face-on reflectance)
// and surface_transmission (transmission, ior, thickness, attenuationColor,
// attenuationDistance: glass; it needs the frame's picture of what is behind,
// `pen/translucency.wgsl` and `pen/surface_transmission.wgsl`, and
// `s = surface_transmit(s);` before `standard_surface`). The cheap
// surface_subsurface (foliage, wax) has no block parameters: set `s.subsurface`,
// `s.subsurface_color` and `s.thin`.
const shader_lobes: u32 = 0u;

@fragment fn fragment(surface: Surface) -> @location(0) vec4f {
  let normal = normalize(surface.normal);
  let view = normalize(scene.eye.xyz - surface.world);
  let seen = scene.view * vec4f(surface.world, 1.0);
  let uv = surface_transform_uv(surface.uv, draw.uv_transform, draw.maps.xy);
  let base_sample = textureSampleBias(base_texture, base_sampler, uv, scene.shadow_params.w);
  let is_atlas = draw.settings.w > 4.5;
  let direct_layer = textureSampleBias(layer_texture, base_sampler, uv, scene.shadow_params.w);
  let emissive_sample = select(direct_layer.rgb, surface_read_atlas(layer_texture, base_sampler, 1u, uv, false).rgb, is_atlas);
  // The material's parameters are metallic (x) and roughness (y, 0.5 if it gives none).
  let roughness = select(draw.parameters.y, 0.5, draw.parameters.y <= 0.0);
  let model_scale = length(draw.model[0].xyz);
  var s = surface_default(
    surface.world,
    normal,
    view,
    draw.color.rgb * base_sample.rgb,
    draw.parameters.x,
    roughness,
    surface.position,
    seen.z,
  );
  s = surface_apply_block(s, draw.surface, shader_lobes, model_scale);
  if (!is_atlas) {
    s = surface_apply_orm(s, direct_layer, draw.maps.z);
  }
  let tile_mask = u32(max(draw.atlas.x, 0.0) + 0.5);
  s = surface_apply_atlas(
    s,
    layer_texture,
    base_sampler,
    uv,
    surface.uv1,
    draw.settings.w,
    tile_mask,
    draw.surface,
    draw.iridescence,
    model_scale,
  );
  let visibility = sun_shadow(surface.world, normal, surface.position);
  var light = standard_surface(s) + standard_sun(s, scene.light_direction.xyz, scene.light_color.rgb, visibility);
  if (draw.maps.w > 0.5) {
    light += emissive_sample * draw.surface[4].w;
  }
  return vec4f(light, draw.color.a * base_sample.a);
}
