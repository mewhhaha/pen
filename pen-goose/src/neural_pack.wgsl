// RayEngine net8rq, blind-estimate input order. Pen stores scene-linear
// radiance. Keep exposure fixed at one so history stays in the same space.
struct Frame {
    size: vec2u, padded: vec2u, reset: u32, channels: u32, scale: f32, focal: f32,
}
@group(0) @binding(0) var<uniform> cfg: Frame;
@group(0) @binding(1) var depth: texture_2d<f32>;
@group(0) @binding(2) var normals: texture_2d<f32>;
@group(0) @binding(3) var motion: texture_2d<f32>;
@group(0) @binding(4) var diffuse: texture_2d<f32>;
@group(0) @binding(5) var indirect: texture_2d<f32>;
@group(0) @binding(6) var direct: texture_2d<f32>;
@group(0) @binding(7) var specular: texture_2d<f32>;
@group(0) @binding(8) var<storage, read_write> image: array<u32>;

fn pu(y: f32) -> f32 {
    if y <= 1.5794576e-6 { return 1412.83765*y; }
    if y <= 0.0322087631 { return 1.64593172*pow(y,0.431384981)-0.00294139609; }
    return 0.192653254*log(y+0.00626026094)+0.998620152;
}

fn quantize(v: vec4f) -> u32 {
    return pack4xI8(vec4i(clamp(round(v*cfg.scale),vec4f(0),vec4f(127))));
}

@compute @workgroup_size(8,8)
fn pack_inputs(@builtin(global_invocation_id) id: vec3u) {
    let p = min(id.xy, cfg.size-1u);
    let at = (id.y*cfg.padded.x+id.x)*8u;
    let am = textureLoad(diffuse,p,0);
    let albedo = saturate(am.rgb);
    let nr = textureLoad(normals,p,0);
    let normal = saturate(0.5*nr.xyz+0.5);
    let z = max(textureLoad(depth,p,0).x,0.001);
    let metal = saturate(am.w);
    let color = albedo*(1.0-metal);
    let factor = max(color+mix(vec3f(0.04),albedo,metal),vec3f(0.04));
    let spec = textureLoad(specular,p,0);
    var bounce = max(spec.rgb,vec3f(0));
    if (cfg.channels & 2u) != 0u { bounce += 3.14159265*max(textureLoad(direct,p,0).rgb,vec3f(0)); }
    if (cfg.channels & 1u) != 0u { bounce += 0.85*color*max(textureLoad(indirect,p,0).rgb,vec3f(0)); }
    let light = clamp(bounce/factor,vec3f(0),vec3f(59873));
    let y = vec3f(pu(light.x),pu(light.y),pu(light.z))/pu(65504.0);
    let velocity = textureLoad(motion,p,0).xy*vec2f(cfg.size);
    let hit = clamp(spec.w,0.0,1000.0);
    let blur = cfg.focal*hit*tan(saturate(nr.w)*saturate(nr.w))/(z+hit);
    // Specular colour and history channels are masked by training. ReSTIR
    // stores validity in diffuse alpha, so leave diffuse hit distance zero.
    image[at] = quantize(vec4f(y,albedo.x));
    image[at+1u] = quantize(vec4f(albedo.yz,0,0));
    image[at+2u] = quantize(vec4f(0,normal));
    image[at+3u] = 0u;
    image[at+4u] = 0u;
    image[at+5u] = 0u;
    image[at+6u] = quantize(vec4f(0,saturate(length(velocity)*0.25),log(1.0+min(blur,1000.0))/7.0,0));
    image[at+7u] = 0u;
}
