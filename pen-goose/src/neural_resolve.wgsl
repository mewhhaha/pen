struct Frame {
    size: vec2u, padded: vec2u, reset: u32, channels: u32, scale: f32, focal: f32,
}
@group(0) @binding(0) var<uniform> cfg: Frame;
@group(0) @binding(1) var depth: texture_2d<f32>;
@group(0) @binding(2) var normals: texture_2d<f32>;
@group(0) @binding(3) var motion: texture_2d<f32>;
@group(0) @binding(4) var diffuse: texture_2d<f32>;
@group(0) @binding(5) var old_depth: texture_2d<f32>;
@group(0) @binding(6) var old_normals: texture_2d<f32>;
@group(0) @binding(7) var<storage, read> estimate: array<vec4f>;
@group(0) @binding(8) var history: texture_2d<f32>;
@group(0) @binding(9) var recent: texture_2d<f32>;
@group(0) @binding(10) var next_history: texture_storage_2d<rgba16float,write>;
@group(0) @binding(11) var next_recent: texture_storage_2d<rgba16float,write>;
@group(0) @binding(12) var output_light: texture_storage_2d<rgba16float,write>;

fn inverse_pu(v: f32) -> f32 {
    let x = saturate(v)*(0.192653254*log(65504.0+0.00626026094)+0.998620152);
    if x <= 0.00223151711 { return x/1412.83765; }
    if x <= 0.370974749 { return pow((x+0.00294139609)/1.64593172,1.0/0.431384981); }
    return exp((x-0.998620152)/0.192653254)-0.00626026094;
}

@compute @workgroup_size(8,8)
fn resolve(@builtin(global_invocation_id) id: vec3u) {
    if any(id.xy >= cfg.size) { return; }
    let p = vec2i(id.xy);
    let z = textureLoad(depth,p,0).x;
    let nr = textureLoad(normals,p,0);
    let am = textureLoad(diffuse,p,0);
    let velocity = textureLoad(motion,p,0).xy*vec2f(cfg.size);
    let pos = vec2f(p)-velocity;
    let raw = estimate[id.y*cfg.padded.x+id.x];
    let now = saturate(raw.xyz);
    var long = vec4f(0);
    var fast = vec4f(0);
    var sum = 0.0;
    if cfg.reset == 0u && z < 9999.0 && am.a >= -0.5 {
        for (var k = 0; k < 4; k++) {
            let q = vec2i(floor(pos))+vec2i(k&1,k>>1);
            if any(q < vec2i(0)) || any(q >= vec2i(cfg.size)) { continue; }
            if abs(textureLoad(old_depth,q,0).x-z) > max(0.015*z,0.002) ||
               dot(textureLoad(old_normals,q,0).xyz,nr.xyz) < 0.9 { continue; }
            let w = 1.0-abs(vec2f(q)-pos);
            let weight = w.x*w.y;
            sum += weight;
            long += weight*textureLoad(history,q,0);
            fast += weight*textureLoad(recent,q,0);
        }
    }
    var value = now;
    var age = 1.0;
    var quick = now;
    var spread = 0.0;
    if sum > 0.001 {
        long /= sum;
        fast /= sum;
        let moving = saturate(length(velocity)*0.25);
        let logit = raw.w+3.4448023*saturate(long.w/32.0)-0.8196839*moving;
        let keep = 0.95/(1.0+exp(-logit));
        let steady = select(0.0,long.w/(long.w+1.0),moving < 0.01);
        let alpha = max(0.125,1.0/(long.w+1.0));
        quick = mix(fast.rgb,now,alpha);
        spread = mix(fast.w,length(now-fast.rgb),alpha);
        // Keep slow history inside the range of the eight-frame response.
        let radius = max(0.002,spread*0.75);
        let clamped = clamp(long.rgb,quick-radius,quick+radius);
        value = mix(now,clamped,max(steady,keep)*saturate(sum));
        age = min(200.0,long.w+1.0);
    }
    let albedo = saturate(am.rgb);
    let metal = saturate(am.w);
    let factor = max(albedo*(1.0-metal)+mix(vec3f(0.04),albedo,metal),vec3f(0.04));
    let light = vec3f(inverse_pu(value.x),inverse_pu(value.y),inverse_pu(value.z))*factor;
    textureStore(next_history,p,vec4f(value,age));
    textureStore(next_recent,p,vec4f(quick,spread));
    textureStore(output_light,p,vec4f(clamp(light,vec3f(0),vec3f(65000)),1.0));
}
