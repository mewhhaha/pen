// Three-dimensional scene pass. The renderer owns all resource selection,
// uniform packing and draw order in the AOT host.
import asset_data;
import std;
import dictionary;
import math;
import os;
import binary;
import packets;
import assets;
import protocol;
import viewport;
import gpu_viewport;
import math_ext;
import render;
import retained_scene;
import gpu;
import gpu_wire;
import gpu_video;
import gpu_cameras;
import video;
import window_wire;
import scene_data;
import gpu_post;
import gpu_effects;
import gpu_environment;
import gpu_reflections;
import gpu_particles;
import gpu_swarm;
import gpu_detail;
import gpu_clusters;
import mesh_runtime;
import preload;
import aot_client;
import frame_profile;
import gpu_lines;
import gpu_outline;
import gpu_shapes;
import gpu_world2d;
import ray_scene;
import gpu_ddgi;
import gpu_volume;
import gpu_atlas;
import gpu_insets;
import gpu_depth;
import gpu_instances;
import gpu_culling;
import gpu_light_grid;
import gpu_pyramid;
import gpu_opaque;
import gpu_outdoors;
import gpu_decals;
import gpu_area;
import gpu_oit;
import gpu_temporal;
import gpu_draw;
import gpu_motion;
import gpu_velocity;
import gpu_ray;
import gpu_skin;
import gpu_morph;
import scene_lights;

struct MeshMaterial {
    revision: i64 = 0,
    group: u32 = 0,
    images: DrawTextures = DrawTextures {},
    field: u32 = 0,
}

struct FieldImage {
    image: u32 = 0,
    width: i64 = 0,
    height: i64 = 0,
    base: i64 = 0,
    capacity: i64 = 0,
    resized: bool = false,
    left: i64 = MAX_FIELD,
    top: i64 = MAX_FIELD,
    right: i64 = 0,
    bottom: i64 = 0,
}

fn camera_switch(g: GpuFrame&, s: GpuScene&, index: i64) {
    camera_swap(g.width,s.cameras[index].width);
    camera_swap(g.height,s.cameras[index].height);
    camera_swap(g.target,s.cameras[index].target);
    camera_swap(g.scene_w,s.cameras[index].scene_w);
    camera_swap(g.scene_h,s.cameras[index].scene_h);
    camera_swap(g.post_w,s.cameras[index].post_w);
    camera_swap(g.post_h,s.cameras[index].post_h);
    camera_swap(g.reversed_z,s.cameras[index].reversed_z);
    camera_swap(s.color,s.cameras[index].color);
    camera_swap(s.resolved,s.cameras[index].resolved);
    camera_swap(s.depth,s.cameras[index].depth);
    camera_swap(s.contact,s.cameras[index].contact);
    camera_swap(s.multisample,s.cameras[index].multisample);
    camera_swap(s.samples,s.cameras[index].samples);
    camera_swap(s.temporal,s.cameras[index].temporal);
    camera_swap(s.post,s.cameras[index].post);
    camera_swap(s.opaque,s.cameras[index].opaque);
    camera_swap(s.pyramid,s.cameras[index].pyramid);
    camera_swap(s.velocity,s.cameras[index].velocity);
    camera_swap(s.tracing,s.cameras[index].tracing);
    camera_swap(s.oit,s.cameras[index].oit);
    camera_swap(s.outdoors,s.cameras[index].outdoors);
    camera_swap(s.outline,s.cameras[index].outline);
    camera_swap(s.inspection,s.cameras[index].inspection);
    camera_swap(s.decals,s.cameras[index].decals);
    camera_swap(s.pbr_decals,s.cameras[index].pbr_decals);
    // Shared bind groups can hold depth views from the last camera.
    s.sun_count = -1;
    s.swarm.depth = 0;
    s.cull.depth_view = 0;
    for &slot in s.clusters.slots { slot.depth = 0; }
}

root struct GpuScene {
    pipeline_samples: u32 = 0,
    pipeline_reverse: bool = false,
    drop_cameras: bool = false,
    cameras: CameraState[>..] = [],
    decal_groups: u32[>..] = [],
    pbr_groups: u32[>..] = [],
    instance_buffer: InstanceBuffer = InstanceBuffer {},
    ranges: InstanceRange[>..] = [],
    placements: f32[>..] = [],
    cull: CullPass = CullPass {},
    pyramid: DepthPyramid = DepthPyramid {},
    cull_params: u8[>..] = [],
    cull_batches: u8[>..] = [],
    cull_commands: u8[>..] = [],
    cull_order: i64[>..] = [],
    cull_fixed: f32[>..] = [],
    cull_input: f32[>..] = [],
    scene_layout: u32 = 0,
    material_layout: u32 = 0,
    lights_layout: u32 = 0,
    joints_layout: u32 = 0,
    scene_group: u32 = 0,
    indirect: IndirectLight = IndirectLight {},
    rays: RayPool = RayPool {},
    tree_rows: f32[>..] = [], instance_rows: f32[>..] = [],
    objects: RayObject[>..] = [],
    world_groups: u32[>..] = [],
    world: WorldPass = WorldPass {},
    shapes: ShapePass = ShapePass {},
    outline: OutlinePass = OutlinePass {},
    inspection: OutlinePass = OutlinePass {},
    inspector: Viewport = Viewport {},
    lines: LinePass = LinePass {},
    particles: ParticlePass = ParticlePass {},
    clusters: ClusterPass = ClusterPass {},
    swarm: Swarm = Swarm {}, swarm_at: i64 = 0,
    reflections: ReflectionMaps = ReflectionMaps {},
    temporal: TemporalView = TemporalView {},
    opaque: OpaqueScene = OpaqueScene {},
    outdoors: OutdoorScene = OutdoorScene {},
    decals: DecalLayer = DecalLayer {},
    pbr_decals: DecalLayer = DecalLayer {},
    translucent: bool = false,
    filters: i64 = 0,
    subsurface: bool = false,
    overlays: bool = false,
    empty_lights: u32 = 0,
    sun: DepthMaps = DepthMaps {},
    local: DepthMaps = DepthMaps {},
    held: ShadowSlot[MAX_LOCAL_FACES] = [ShadowSlot {};MAX_LOCAL_FACES],
    uniform_serial: u64 = 0,
    placed_keys: u64[>..] = [],
    placed_models: f32[>..] = [],
    local_matrices: u32 = 0,
    contact: DepthMaps = DepthMaps {},
    sun_count: i64 = 0,
    contact_enabled: bool = false,
    need_depth: bool = false,
    lights_group: u32 = 0,
    scene_data: u32 = 0,
    sky_data: u32 = 0,
    grid: u32 = 0,
    // Lights without shadows stay in the material pass at Ultra.
    traced_lights: u32 = 0,
    lights: u32 = 0,
    area: AreaLights = AreaLights {},
    oit: OitTargets = OitTargets {},
    weighted: bool = false,
    light_ranges: u32 = 0,
    light_indices: u32 = 0,
    light_capacity: i64 = 16,
    light_boxes: LightBox[>..] = [],
    light_ids: u32[>..] = [],
    light_lists: dictionary<u64,LightSpan> = dictionary<u64,LightSpan> {},
    light_index_cache: u8[>..] = [],
    light_range_cache: u8[>..] = [],
    repeat: u32 = 0,
    filtering: u32 = 0,
    comparison: u32 = 0,
    clear: u32 = 0,
    flat: u32 = 0,
    blank_depth: u32 = 0,
    blank_array: u32 = 0,
    environment: GpuEnvironment = GpuEnvironment {},
    probe_values: f32[>..] = [],
    empty_cubes: u32 = 0,
    empty_volume: u32 = 0,
    empty_uniform: u32 = 0,
    empty_storage: u32 = 0,
    resolved: u32 = 0,
    color: u32 = 0,
    multisample: u32 = 0,
    depth: u32 = 0,
    samples: u32 = 0,
    draws_buffer: u32 = 0,
    draws_capacity: i64 = 0,
    morphs: MorphPass = MorphPass {},
    skin: PaletteFrames = PaletteFrames {},
    next_source: i64 = 0,
    tracing: RayLighting = RayLighting {},
    velocity: VelocityPass = VelocityPass {},
    palettes: SkinSlot[>..] = [],
    meshes: MeshBuffers[>..] = [],
    materials: MeshMaterial[>..] = [],
    fields: FieldImage[>..] = [],
    field_values: u16[>..] = [],
    pipelines: dictionary<u64,u32> = dictionary<u64,u32> {},
    draws: MeshDraw[>..] = [],
    main_order: i64[>..] = [],
    uniforms: f32[>..] = [],
    uniform_gap: i64 = 0,
    uniform_keys: UniformKey[>..] = [],
    material_draw: i64[>..] = [],
    dirty_start: i64 = 0,
    dirty_end: i64 = 0,
    row_uploads: i64 = 0,
    packer: AtlasPacker = AtlasPacker {},
    atlases: SurfaceAtlas[>..] = [],
    inset_renderer: InsetRenderer = InsetRenderer {},
    insets: InsetTarget[>..] = [],
    inset_order: i64[>..] = [],
    main_count: i64 = 0,
    solid_revision: i64 = -1,
    post: GpuPost = GpuPost {},
    elapsed: f32 = 0.0,
}

fn mesh_layouts(g: GpuFrame&, s: GpuScene&) {
    let vf = G_VS|G_FS;
    let fc = G_FS|G_CS;
    s.scene_layout = g_id(g);
    g_words(g,[G_LAYOUT,s.scene_layout,18,
        0,vf|G_CS,G_BIND_UNIFORM,0,0,
        1,fc,G_BIND_DEPTH,G_D2,0,
        2,fc,G_BIND_COMPARE,0,0,
        3,fc,G_BIND_DEPTH,G_ARRAY,0,
        4,fc,G_BIND_IMAGE,G_CUBE,0,
        5,fc,G_BIND_IMAGE,G_D2,0,
        6,fc,G_BIND_SAMPLER,0,0,
        7,fc,G_BIND_UNIFORM,0,0,
        8,fc,G_BIND_STORAGE,0,0,
        9,fc,G_BIND_DEPTH,G_D2,0,
        10,fc,G_BIND_IMAGE,G_CUBES,0,
        11,fc,G_BIND_UNIFORM,0,0,
        12,fc,G_BIND_DEPTH,G_ARRAY,0,
        13,fc,G_BIND_IMAGE,G_D2,0,
        14,G_FS,G_BIND_IMAGE,G_D2,0,
        15,G_FS,G_BIND_FLOAT,G_D2,0,
        16,G_FS,G_BIND_IMAGE,G_D3,0,
        17,G_FS,G_BIND_UNIFORM,0,0]);
    s.material_layout = g_id(g);
    g_words(g,[G_LAYOUT,s.material_layout,5,
        0,vf,G_BIND_UNIFORM,0,1,
        1,G_FS,G_BIND_IMAGE,G_D2,0,
        2,G_FS,G_BIND_SAMPLER,0,0,
        3,vf,G_BIND_IMAGE,G_D2,0,
        4,vf,G_BIND_IMAGE,G_D2,0]);
    s.lights_layout = g_id(g);
    g_words(g,[G_LAYOUT,s.lights_layout,9,
        0,fc,G_BIND_UNIFORM,0,0,
        1,fc,G_BIND_STORAGE,0,0,
        2,fc,G_BIND_STORAGE,0,0,
        3,fc,G_BIND_STORAGE,0,0,
        4,fc,G_BIND_DEPTH,G_ARRAY,0,
        5,fc,G_BIND_COMPARE,0,0,
        6,fc,G_BIND_STORAGE,0,0,
        7,fc,G_BIND_STORAGE,0,0,
        8,fc,G_BIND_FLOAT,G_D2,0]);
    s.joints_layout = g_id(g);
    g_words(g,[G_LAYOUT,s.joints_layout,1,0,G_VS,G_BIND_STORAGE,0,0]);
}

fn solid_image(g: GpuFrame&, rgba: const u8[:]) -> u32 {
    let id = g_texture(g,1,1,G_RGBA8,G_TEX_SAMPLE|G_TEX_UPLOAD);
    g_texels(g,id,0,1,1,4,rgba);
    return id;
}

// Recycle only the resources that depend on the scene resolution. Mesh
// and texture residency, field patches and the exposure meter outlive
// resolution changes. At constant output size the temporal upscaler can
// also keep both of its color and confidence histories.
fn release_sized(g: GpuFrame&, camera: i64, exposure: u32, keep: const TemporalView&) {
    var live: i64 = 0;
    for i in g.resize_ids.len {
        let id = g.resize_ids[i].id;
        if g.resize_ids[i].camera != camera || id == exposure ||
           id == keep.colors[0] || id == keep.colors[1] || id == keep.locks[0] || id == keep.locks[1] {
            g.resize_ids[live] = g.resize_ids[i];
            live += 1;
        } else {
            g_words(g,[G_DROP,id]);
            g.unused_ids.push(id);
        }
    }
    g.resize_ids.resize(live,SizedResource {0,0});
}

fn drop_targets(g: GpuFrame&, s: GpuScene&, preserve: bool) {
    var keep = TemporalView { configured: s.temporal.configured, lighting: s.temporal.lighting,
                              upscale: s.temporal.upscale, phase: s.temporal.phase };
    if preserve {
        keep.valid = s.temporal.valid;
        keep.accumulated = s.temporal.accumulated;
        keep.previous = s.temporal.previous;
        keep.colors = s.temporal.colors;
        keep.locks = s.temporal.locks;
        keep.read = s.temporal.read;
    }
    let exposure = s.post.exposure;
    let frame = s.post.effects.frame;
    let reset = s.post.meter.reset;
    g_drop_sprite_scene(g,s.color);
    release_sized(g,g.camera,exposure,keep);
    s.swarm.depth = 0;
    s.temporal = keep;
    s.tracing = RayLighting {};
    s.velocity = VelocityPass {};
    s.post = GpuPost { exposure: exposure };
    s.post.meter.reset = reset;
    s.post.effects.frame = frame;
    s.opaque = OpaqueScene {};
    s.pyramid = DepthPyramid {};
    s.contact = DepthMaps {};
    s.cull.depth_view = 0;
    for &slot in s.clusters.slots { slot.depth = 0; }
    s.outline = OutlinePass {};
    s.inspection = OutlinePass {};
    s.decals = DecalLayer {};
    s.pbr_decals = DecalLayer {};
    s.oit = OitTargets {};
    s.outdoors = OutdoorScene {};
    s.color = 0;
    s.multisample = 0;
    s.sun_count = -1;
}

fn bounded_scale(g: const GpuFrame&, scale: f64) -> f64 {
    let area = (g.width as f64)*(g.height as f64);
    return min_f64(scale,sqrt((3840.0*2160.0)/max_f64(area,1.0)));
}

fn scaled_side(side: u32, scale: f64) -> u32 {
    return clamp_f64((side as f64)*scale+0.5,1.0,8192.0) as! u32;
}

fn scene_size(g: GpuFrame&, s: GpuScene&, p: const f32[:]) {
    // Scale zero requests the minimum scene size, with a full-size UI.
    let requested = p[HDR_QUALITY_SCALE];
    let scale = bounded_scale(g,(requested*g.timing.factor) as f64);
    g.timing.scale = scale as f32;
    let w = scaled_side(g.width,scale);
    let h = scaled_side(g.height,scale);
    let samples: u32 = if p[HDR_QUALITY_MSAA] == 4.0 { 4 } else { 1 };
    let upscale = p[HDR_QUALITY_UPSCALE] > 0.0 && (w < g.width || h < g.height);
    let output = if upscale { bounded_scale(g,1.0) } else { scale };
    let pw = scaled_side(g.width,output);
    let ph = scaled_side(g.height,output);
    let same_output = pw == g.post_w && ph == g.post_h;
    let reverse = camera_reversed(p[HDR_PROJECTION..HDR_PROJECTION+16],g.reversed_z);
    let change_depth = reverse != g.reversed_z;
    let change_pipelines = change_depth || samples != s.samples;
    // A tier change can resize the reservoirs even at a fixed scene size.
    let tier = p[HDR_QUALITY_RAY_TRACING] as i64;
    let rw,rh = ray_grid(w,h,g.storage_budget,tier);
    let resize_rays = tier > 0 && s.tracing.w != 0 && (rw != s.tracing.w || rh != s.tracing.h);
    // A cache mode change alters storage layouts. Discard the old targets
    // and temporal history together, including after a trip through tier 0.
    let switch_rays = s.tracing.w != 0 && (s.tracing.surfels != g.surfels ||
                                             s.tracing.neural_enabled != g.neural_enabled);
    if g.flat_scene != 0 && (w != g.scene_w || h != g.scene_h) {
        g_drop_sprite_scene(g,g.flat_scene);
        g_words(g,[G_DROP,g.flat_scene]);
        g.unused_ids.push(g.flat_scene);
        g.flat_scene = 0;
    }
    if s.color != 0 && (w != g.scene_w || h != g.scene_h || change_pipelines || !same_output || resize_rays || switch_rays) {
        drop_targets(g,s,!switch_rays && !change_depth && same_output && temporal_enabled(p));
    }
    // Mesh pipelines cache the format variant. Lines and particles
    // share a single set across views and must follow the active format.
    if s.pipeline_samples != samples || s.pipeline_reverse != reverse {
        s.swarm.samples = 0;
        s.pipeline_samples = samples;
        s.pipeline_reverse = reverse;
        for &id in s.lines.pipelines[..3] {
            if id != 0 { g_words(g,[G_DROP,id]); g.unused_ids.push(id); id = 0; }
        }
        for &id in s.particles.pipelines {
            if id != 0 { g_words(g,[G_DROP,id]); g.unused_ids.push(id); id = 0; }
        }
    }
    g.reversed_z = reverse;
    g.scene_w = w;
    g.scene_h = h;
    g.post_w = pw;
    g.post_h = ph;
    s.samples = samples;
}

fn scene_targets(g: GpuFrame&, s: GpuScene&) {
    g.sized = true;
    s.color = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_DRAW|G_TEX_SAMPLE|G_TEX_READ|G_TEX_UPLOAD);
    s.resolved = s.color;
    if g.scene_w != g.post_w || g.scene_h != g.post_h {
        s.resolved = g_texture(g,g.post_w,g.post_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_UPLOAD);
    }
    if s.samples > 1 {
        s.multisample = g_id(g);
        g_words(g,[G_TEXTURE,s.multisample,g.scene_w,g.scene_h,1,1,s.samples,G_RGBA16F,G_TEX_DRAW,G_D2]);
    }
    s.depth = g_id(g);
    g_words(g,[G_TEXTURE,s.depth,g.scene_w,g.scene_h,1,1,s.samples,G_DEPTH_STENCIL,G_TEX_DRAW|G_TEX_SAMPLE,G_D2]);
    g.sized = false;
}

fn mesh_filtering(g: GpuFrame&, s: GpuScene&, p: const f32[:]) {
    s.filtering = clamp_f32(p[HDR_QUALITY_FILTERING],0.0,16.0) as! u32;
    let mip: u32 = if s.filtering == 0 { 1 } else { 2 };
    g_words(g,[G_SAMPLER,s.repeat,2,2,mip,0,s.filtering]);
}

fn mesh_initialize(g: GpuFrame&, s: GpuScene&, assets: const AssetStore&, packet: const f32[:]) {
    mesh_layouts(g,s);
    s.meshes.resize(assets.meshes.len,MeshBuffers {});
    s.materials.resize(assets.materials.len,MeshMaterial {});
    s.scene_data = g_buffer(g,SCENE_LANES*4,G_BUF_UNIFORM);
    s.sky_data = g_buffer(g,112*4,G_BUF_UNIFORM);
    s.grid = g_buffer(g,48,G_BUF_UNIFORM);
    s.lights = g_buffer(g,MAX_LIGHTS*64,G_BUF_STORAGE);
    s.area.data = g_buffer(g,AREA_BYTES,G_BUF_STORAGE);
    s.local_matrices = g_buffer(g,MAX_LOCAL_FACES*64,G_BUF_STORAGE);
    s.light_ranges = g_buffer(g,LIGHT_CELLS*8,G_BUF_STORAGE);
    s.light_capacity = 16;
    s.light_indices = g_buffer(g,s.light_capacity,G_BUF_STORAGE);
    s.light_boxes.clear();
    s.light_ids.clear();
    s.light_lists.clear();
    s.light_index_cache.clear();
    s.light_range_cache.clear();

    // Every declared binding has a compatible resource even when the
    // scene has no probes, shadow maps or fog.
    s.clear = solid_image(g,[0,0,0,0]);
    s.flat = solid_image(g,[128,128,255,255]);
    s.blank_depth = g_texture(g,1,1,G_DEPTH,G_TEX_SAMPLE);
    s.blank_array = g_id(g);
    g_words(g,[G_TEXTURE,s.blank_array,1,1,1,1,1,G_DEPTH,G_TEX_SAMPLE,G_ARRAY]);
    environment_init(g,s.environment);
    s.empty_cubes = g_id(g);
    g_words(g,[G_TEXTURE,s.empty_cubes,1,1,6,1,1,G_RGBA8,G_TEX_SAMPLE,G_CUBES]);
    s.empty_volume = g_id(g);
    g_words(g,[G_TEXTURE,s.empty_volume,1,1,1,1,1,G_RGBA8,G_TEX_SAMPLE,G_D3]);
    s.empty_uniform = g_buffer(g,4096,G_BUF_UNIFORM);
    s.empty_storage = g_buffer(g,4096,G_BUF_STORAGE);
    s.comparison = g_sampler(g,1,2,1,G_LEQUAL);
    s.repeat = g_id(g);
    mesh_filtering(g,s,packet);
    s.empty_lights = g_bind_group(g,s.lights_layout,[
        s.empty_uniform,s.empty_storage,s.empty_storage,s.empty_storage,
        s.blank_array,s.comparison,s.empty_storage,s.empty_storage,s.clear]);
    s.scene_group = mesh_camera(g,s,s.scene_data,s.sky_data);
    s.lights_group = g_bind_group(g,s.lights_layout,[
        s.grid,s.lights,s.light_ranges,s.light_indices,
        s.blank_array,s.comparison,s.empty_storage,s.area.data,s.clear]);
    s.traced_lights = g_id(g);
}

fn mesh_camera(g: GpuFrame&, s: const GpuScene&, scene: u32, sky: u32) -> u32 {
    return g_bind_group(g,s.scene_layout,[
        scene,s.blank_depth,s.comparison,s.blank_array,
        s.environment.cube,s.environment.table_image,g.linear,sky,s.environment.probes,
        s.blank_depth,s.empty_cubes,s.empty_uniform,s.blank_array,s.clear,
        s.clear,s.clear,s.empty_volume,s.empty_uniform]);
}

// Only position, radius and cone affect the light's depth camera. Changes
// to intensity, color or packet order can leave the same depth map in place.
fn shadow_key(s: const GpuScene&, light: const f32[:], view: i64) -> u64,bool {
    var key: u64 = 0xcbf29ce484222325;
    const prime: u64 = 0x100000001b3;
    for i in [0,1,2,LANE_LIGHT_RADIUS,LANE_LIGHT_DIRECTION,LANE_LIGHT_DIRECTION+1,LANE_LIGHT_DIRECTION+2,LANE_LIGHT_OUTER] {
        key = (key ^ (binary::bits_of_f32(light[i]) as u64))*prime;
    }
    for draw,i in s.draws[..s.main_count] {
        if draw.depth_pipeline == 0 || !draw.casts { continue; }
        // Every placement of a visible CPU batch contributes to the map,
        // even though only its first draw submits the instance range.
        if !draw.gpu_batch && !s.ranges[view*s.main_count+i].visible { continue; }
        // Joints, deformed vertices and live field images can change without
        // changing their draw rows. Always refresh the faces they reach.
        if draw.skin_group != 0 || draw.vertex != s.meshes[draw.mesh].vertex || s.materials[draw.material].field != 0 {
            return 0,false;
        }
        let row = (draw.offset as i64)/(4*DRAW_STRIDE);
        key = (key ^ s.uniform_keys[row].serial)*prime;
        key = (key ^ (draw.mesh as u64))*prime;
        key = (key ^ (draw.first as u64))*prime;
        key = (key ^ (draw.count as u64))*prime;
        key = (key ^ (draw.depth_pipeline as u64))*prime;
        if draw.solid { key = (key ^ (s.solid_revision as! u64))*prime; }
    }
    return key,true;
}

fn mesh_lighting(g: GpuFrame&, s: GpuScene&, p: const f32[:], lay: const PacketLayout&,
                 records: LocalShadow[:], faces: const LightFace[:]) {
    let n = lay.lights_count;
    var rebind = light_grid(g,p,lay,s.grid,s.light_ranges,s.light_indices,s.light_capacity,
                            s.light_boxes,s.light_ids,s.light_lists,s.light_index_cache,s.light_range_cache);
    if faces.len == 0 { s.held = [ShadowSlot {};MAX_LOCAL_FACES]; }
    if n == 0 { return; }
    if faces.len > 0 {
        let size = p[HDR_SHADOW_LOCAL_TEXELS] as! u32;
        if depth_maps(g,s.local,size,size,MAX_LOCAL_FACES) {
            rebind = true;
            s.held = [ShadowSlot {};MAX_LOCAL_FACES];
        }
        assign_layers(p,lay.lights_start,faces,records,s.held);
        g.stats.shadow_faces = faces.len;
        var used: bool[MAX_LOCAL_FACES] = [false;MAX_LOCAL_FACES];
        g_stamp(g,G_SCENE_MS);
        for face,i in faces {
            let at = lay.lights_start+face.light*LIGHT_FLOATS;
            let id = p[at+LANE_LIGHT_ID];
            let record = records[face.light];
            let index = record.first+face.side;
            used[index] = true;
            let view = 1+s.cull.cascades+i;
            let key,valid = shadow_key(s,p[at..at+LIGHT_FLOATS],view);
            let old = s.held[index];
            if valid && old.valid && old.id == id && old.cube == record.cube && old.side == face.side && old.key == key {
                g.stats.shadow_kept += 1;
                continue;
            }
            s.held[index] = ShadowSlot {id:id,cube:record.cube,side:face.side,valid:valid,key:key};
            var layer = s.local.layers[index];
            if layer.camera == 0 {
                layer.camera = mesh_camera(g,s,layer.uniform,s.sky_data);
                s.local.layers[index] = layer;
            }
            var buf: f32[48] = [0.0;48];
            write_matrix(buf,0,face.view);
            write_matrix(buf,16,face.projection);
            write_matrix(buf,32,face.vp);
            depth_uniform(g,layer,p,buf[0..16],buf[16..32]);
            g_upload(g,s.local_matrices,(index*64) as u32,bytes_of(buf[32..48]));
            depth_pass(g,s,layer,view);
        }
        g_stamp(g,G_SHADOW_MS);
        for i in MAX_LOCAL_FACES { if !used[i] { s.held[i] = ShadowSlot {}; } }
    }
    if rebind {
        let atlas = if s.local.array != 0 { s.local.array } else { s.blank_array };
        g_bind(g,s.lights_group,s.lights_layout,[s.grid,s.lights,s.light_ranges,s.light_indices,
                                             atlas,s.comparison,s.local_matrices,s.area.data,s.clear]);
    }
    g_words(g,[G_UPLOAD,s.lights,0,(n*64) as u32]);
    var traced: i64 = 0;
    for i in n {
        let at = lay.lights_start+i*LIGHT_FLOATS;
        g_floats(g,p[at..at+7]);
        g_floats(g,[p[at+LANE_LIGHT_OUTER]]);
        g_floats(g,p[at+LANE_LIGHT_DIRECTION..at+LANE_LIGHT_INNER+1]);
        let record = records[i];
        g_floats(g,[record.first as f32,if record.cube { 1.0 } else { 0.0 },record.texel]);
        // Materials take traced visibility only for the lights Ultra traces.
        let casts = traced < TRACED_LIGHTS && traced_light(p[at..at+LIGHT_FLOATS]);
        if casts { traced += 1; }
        g_floats(g,[if casts { 1.0 } else { 0.0 }]);
    }
}

// Keep the field for every accepted tick. A screenshot may be the first
// picture requested after many small patches to different rows.
fn mesh_updates(s: GpuScene&, p: const f32[:], lay: const PacketLayout&, dt: f32) {
    s.swarm.pending = swarm_offset(p,lay) != 0;
    s.elapsed += dt;
    if fog_level(p) == 0 {
        s.opaque.volume.remembered = false;
        for &view in s.cameras { view.opaque.volume.remembered = false; }
    }
    if p[HDR_QUALITY_RAY_TRACING] == 0.0 {
        s.tracing.remembered = false;
        for &view in s.cameras { view.tracing.remembered = false; }
    }
    if p[HDR_QUALITY_DDGI] == 0.0 {
        for &grid in s.indirect.grids { grid.rays = 0; }
    }
    s.post.effects.frame += 1;
    // Keep capture requests and revisions even on frames without a readback.
    // Once all chosen cubes are current they require no work on skipped frames.
    if p[HDR_REFLECTION_PROBE_COUNT] > 0.0 {
        let view = mat4_from_f32(p,HDR_VIEW);
        let inverse = mat4_inverse(view);
        let eye: f32[3] = [inverse.m[12] as! f32,inverse.m[13] as! f32,inverse.m[14] as! f32];
        s.reflections.planned = probe_plan(s.reflections.memory,p,lay.reflections_start,eye);
    } else {
        s.reflections.memory = ProbeMemory {};
        s.reflections.planned = 0;
    }
    if lay.reflections_start > lay.probes_start {
        s.probe_values.clear();
        s.probe_values.append(p[lay.probes_start..lay.reflections_start]);
        copy_lanes(s.environment.resident,0,p[HDR_PROBE_VOLUME_REVISION..HDR_PROBE_VOLUME_NZ+1]);
        s.environment.dirty = true;
    }
    var at = lay.fields_start;
    for _ in lay.fields_count {
        let mat = p[at+LANE_FIELD_MATERIAL] as! i64;
        let w = max(1,p[at+LANE_FIELD_WIDTH] as! i64);
        let h = max(1,p[at+LANE_FIELD_HEIGHT] as! i64);
        let x = p[at+LANE_FIELD_X] as! i64;
        let y = p[at+LANE_FIELD_Z] as! i64;
        let cols = p[at+LANE_FIELD_COLUMNS] as! i64;
        let rows = p[at+LANE_FIELD_ROWS] as! i64;
        at += FIELD_FLOATS;
        var field = s.fields[mat];
        if field.width != w || field.height != h {
            if field.capacity < w*h {
                // Compact the shared storage when an existing field grows.
                if field.capacity > 0 {
                    for i in field.base+field.capacity..s.field_values.len {
                        s.field_values[i-field.capacity] = s.field_values[i];
                    }
                    s.field_values.resize(s.field_values.len-field.capacity,0);
                    for &other in s.fields { if other.base > field.base { other.base -= field.capacity; } }
                }
                field.base = s.field_values.len;
                field.capacity = w*h;
                s.field_values.resize(field.base+w*h,0);
            } else {
                for i in w*h { s.field_values[field.base+i] = 0; }
            }
            field.width = w;
            field.height = h;
            field.resized = true;
            field.left = MAX_FIELD;
            field.top = MAX_FIELD;
            field.right = 0;
            field.bottom = 0;
        }
        for row in rows {
            let base = field.base+(y+row)*w+x;
            for col in cols {
                let v = field_half(p[at+row*cols+col]);
                if s.field_values[base+col] == v { continue; }
                s.field_values[base+col] = v;
                field.left = min(field.left,x+col);
                field.right = max(field.right,x+col+1);
                field.top = min(field.top,y+row);
                field.bottom = max(field.bottom,y+row+1);
            }
        }
        at += cols*rows;
        s.fields[mat] = field;
    }
}

// Drop device registrations on the next submission. There may be several
// reloads before a headless capture actually asks for a picture.
fn mesh_reset(g: GpuFrame&, s: GpuScene&, materials: i64) {
    if g.next_id > g.discard_before { g.discard_before = g.next_id; }
    g.next_id = 1;
    g.sized = false;
    g.resize_ids.clear();
    s.cameras.clear();
    s.decal_groups.clear();
    s.pbr_groups.clear();
    g.unused_ids.clear();
    s.color = 0;
    s.multisample = 0;
    g.target = 0;
    g.console_target = 0;
    g.atlas_image = 0;
    g.atlas_group = 0;
    g.atlas_revision = -1;
    g.previous = 0;
    g.flat_scene = 0;
    g.mip_layout = 0;
    g.mip_color = 0;
    g.mip_data = 0;
    g.sprites = 0;
    g.sprite_layout = 0;
    g.sprite_groups.clear();
    g.programs.clear();
    g.images.clear();
    g.camera_images.clear();
    g.loads = Preload {};
    g.video = VideoCache {};
    g.video_bytes.clear();
    g.video_offsets.clear();
    g.video_streams.clear();
    s.scene_layout = 0;
    s.instance_buffer = InstanceBuffer {};
    s.ranges.clear();
    s.placements.clear();
    s.cull = CullPass {};
    s.cull_order.clear();
    s.scene_group = 0;
    s.temporal = TemporalView {};
    s.opaque = OpaqueScene {};
    s.pyramid = DepthPyramid {};
    s.outline = OutlinePass {};
    s.inspection = OutlinePass {};
    s.outdoors = OutdoorScene {};
    s.area = AreaLights {};
    s.oit = OitTargets {};
    s.indirect = IndirectLight {};
    s.rays = RayPool {};
    s.objects.clear();
    s.tree_rows.clear();
    s.instance_rows.clear();
    s.particles = ParticlePass {};
    s.clusters = ClusterPass {};
    s.swarm = Swarm {};
    s.lines = LinePass {};
    s.shapes = ShapePass {};
    s.world = WorldPass {};
    s.world_groups.clear();
    s.decals = DecalLayer {};
    s.pbr_decals = DecalLayer {};
    s.sun = DepthMaps {};
    s.local = DepthMaps {};
    s.held = [ShadowSlot {};MAX_LOCAL_FACES];
    s.uniform_serial = 0;
    s.contact = DepthMaps {};
    s.environment = GpuEnvironment {};
    s.reflections = ReflectionMaps {};
    s.samples = 0;
    s.draws_buffer = 0;
    s.draws_capacity = 0;
    s.uniform_keys.clear();
    s.uniforms.clear();
    s.morphs = MorphPass {};
    s.skin = PaletteFrames {};
    s.tracing = RayLighting {};
    s.velocity = VelocityPass {};
    s.palettes.clear();
    s.meshes.clear();
    s.solid_revision = -1;
    s.materials.clear();
    s.fields.clear();
    s.fields.resize(materials,FieldImage {});
    s.pipelines.clear();
    s.packer = AtlasPacker {};
    s.atlases.clear();
    s.inset_renderer = InsetRenderer {};
    s.insets.clear();
    s.post = GpuPost {};
    mesh_forget(s);
}

fn mesh_cut(s: GpuScene&) {
    for &view in s.cameras {
        view.post.meter.reset = true;
        temporal_cut(view.temporal);
        view.tracing.remembered = false;
        view.pyramid.ready = false;
    }
    s.post.meter.reset = true;
    temporal_cut(s.temporal);
    s.tracing.remembered = false;
    for &grid in s.indirect.grids { grid.rays = 0; }
}

fn mesh_forget(s: GpuScene&) {
    mesh_cut(s);
    s.drop_cameras = s.cameras.len > 0;
    s.reflections.memory = ProbeMemory {};
    s.reflections.planned = 0;
    s.swarm.time = 0.0;
    s.swarm.seed.clear();
    s.swarm.reset = true;
    s.elapsed = 0.0;
    s.post.effects.frame = 0;
    s.opaque.volume.remembered = false;
    s.opaque.volume.frame = 0;
    s.probe_values.clear();
    s.field_values.clear();
    for &field in s.fields { field = FieldImage { image: field.image, resized: true }; }
}

fn mesh_fields(g: GpuFrame&, s: GpuScene&) {
    for &field in s.fields {
        if field.resized {
            if field.image != 0 { g_words(g,[G_DROP,field.image]); }
            field.image = 0;
            if field.width > 0 {
                field.image = g_texture(g,field.width as u32,field.height as u32,G_R16F,G_TEX_SAMPLE|G_TEX_UPLOAD);
            }
            field.resized = false;
        }
        if field.right <= field.left || field.bottom <= field.top { continue; }
        let start = field.base+field.top*field.width+field.left;
        let end = field.base+(field.bottom-1)*field.width+field.right;
        g_words(g,[G_TEXELS,field.image,0,0,field.left as u32,field.top as u32,
            (field.right-field.left) as u32,(field.bottom-field.top) as u32,(field.width*2) as u32]);
        g_blob(g,bytes_of(s.field_values[start..end]));
        g.stats.field_bytes += (end-start)*2;
        g.stats.field_writes += 1;
        field.left = MAX_FIELD;
        field.top = MAX_FIELD;
        field.right = 0;
        field.bottom = 0;
    }
}

fn g_static_buffer(g: GpuFrame&, bytes: const u8[:], usage: u32) -> u32 {
    let id = g_buffer(g,bytes.len,usage);
    g_upload(g,id,0,bytes);
    return id;
}

fn mesh_geometry(g: GpuFrame&, s: GpuScene&, assets: const AssetStore&, id: i64) -> bool {
    if id < 0 || id >= s.meshes.len { return false; }
    if s.meshes[id].vertex != 0 { return true; }
    let mesh .= assets.meshes[id];
    if !mesh.loaded || mesh.vert_count == 0 || mesh.idx_count == 0 { return false; }
    var count = mesh.idx_count;
    for i in 1..mesh.levels { count += mesh.lod_counts[i]; }
    let indices = assets.indices[mesh.idx_start..mesh.idx_start+count];
    var data: f32[>..] = [];
    mesh_vertices(assets,mesh,data);
    var buffers = MeshBuffers { vertices: mesh.vert_count as u32, indices: count as u32 };
    mesh_sphere(assets.positions[mesh.pos_start..mesh.pos_start+3*mesh.vert_count],buffers.sphere);
    var usage = G_BUF_VERTEX;
    if mesh.targets > 0 {
        let deltas = assets.attributes[mesh.morphs..mesh.morphs+mesh.targets*mesh.vert_count*6];
        buffers.deltas = g_static_buffer(g,bytes_of(deltas),G_BUF_STORAGE);
        usage |= G_BUF_STORAGE;
    }
    buffers.vertex = g_static_buffer(g,bytes_of(data[..]),usage);
    buffers.index = g_static_buffer(g,bytes_of(indices),G_BUF_INDEX);
    var skin: u8[>..] = [];
    if mesh_skin(assets,mesh,skin) { buffers.skin = g_static_buffer(g,skin,G_BUF_VERTEX); }
    if mesh.instance_count > 0 {
        let records = assets.attributes[mesh.instances..mesh.instances+20*mesh.instance_count];
        buffers.instances = g_static_buffer(g,bytes_of(records),G_BUF_VERTEX);
        buffers.instance_count = mesh.instance_count as u32;
    }
    s.meshes[id] = buffers;
    return true;
}

// The instance stream already carries the four parameter lanes. Only
// materials that opt in can share a batch across catalog entries. The
// active field can differ even when the authored materials are identical.
struct InstanceState {
    material: MaterialRec,
    field: u32,
}

fn hash(key: InstanceState) -> u64 {
    let m = key.material;
    return hash(m.shader_id) ^ hash(m.texture_id) ^ hash(m.r) ^ hash(m.g) ^
           hash(m.b) ^ hash(bytes_of(m.tile_sources[..])) ^ hash(bytes_of(m.surface[..])) ^ hash(key.field);
}

fn mesh_material<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&, id: i64) {
    let m .= assets.materials[id];
    let field_id = if m.field_source < 0 { id } else { m.field_source };
    let field: u32 = if field_id < s.fields.len { s.fields[field_id].image } else { 0 };
    var binding = s.materials[id];
    if binding.group != 0 && binding.field == field { return; }
    var maps = DrawTextures {};
    maps.albedo = g_material_image<Flush>(g,dir,assets,m.texture_id,g.white);
    maps.normal = g_image<Flush>(g,dir,assets,m.normal_id,true,s.flat);
    mesh_layers<Flush>(g,s.packer,s.atlases,dir,assets,m,maps,s.clear);
    if maps.albedo != g.white { maps.has_base = 1.0; }
    if maps.normal != s.flat { maps.normal_mode = 1.0; }
    if field != 0 { maps.normal = field; }
    if binding.group == 0 { binding.group = g_id(g); }
    g_words(g,[G_GROUP,binding.group,s.material_layout,5,
        0,s.draws_buffer,0,(DRAW_LANES*4) as u32,1,maps.albedo,0,0,
        2,s.repeat,0,0,3,maps.normal,0,0,4,maps.layer,0,0]);
    binding.revision += 1;
    binding.images = maps;
    binding.field = field;
    s.materials[id] = binding;
}

fn mesh_streams(g: GpuFrame&, skinned: bool, instanced: bool) {
    let count: u32 = if skinned || instanced { 3 } else { 2 };
    let stride = (MESH_STRIDE*4) as u32;
    g_words(g,[count,1,stride,4,G_FLOAT3,0,0,G_FLOAT3,12,1,G_FLOAT2,24,2,G_FLOAT2,32,8,
               1,stride,3,G_FLOAT4,0,11,G_FLOAT2,16,12,G_FLOAT4,24,13]);
    if skinned { g_words(g,[1,24,2,G_UINT16X4,0,9,G_FLOAT4,8,10]); }
    if instanced {
        g_words(g,[2,80,5,G_FLOAT4,0,3,G_FLOAT4,16,4,G_FLOAT4,32,5,G_FLOAT4,48,6,G_FLOAT4,64,7]);
    }
}

fn mesh_pipeline(g: GpuFrame&, s: GpuScene&, shader: u32, skinned: bool, persistent: bool, translucent: bool,
                 inset_index: i64, depth_only: bool, layer: u32, instanced: bool) -> u32 {
    let inset = inset_index >= 0;
    let reverse = if inset { s.insets[inset_index].reversed_z } else { g.reversed_z && !depth_only };
    return mesh_variant(g,s,shader,skinned,persistent,translucent,inset,reverse,depth_only,layer,instanced);
}

fn mesh_variant(g: GpuFrame&, s: GpuScene&, shader: u32, skinned: bool, persistent: bool, translucent: bool,
                inset: bool, reverse: bool, depth_only: bool, layer: u32, instanced: bool) -> u32 {
    // A material can use separate pipelines for depth, instancing and
    // overlays. Look up that variant directly for every draw.
    let key = ((shader as u64)<<32) | ((s.samples as u64)<<9) | ((layer as u64)<<7) |
              ((inset as u64)<<6) | ((reverse as u64)<<5) | ((depth_only as u64)<<4) |
              ((skinned as u64)<<3) | ((persistent as u64)<<2) | ((instanced as u64)<<1) | (translucent as u64);
    let known = s.pipelines.get(key);
    if known { return known; }
    let id = g_id(g);
    g_words(g,[G_PIPELINE,id,shader]);
    if skinned { g_blob(g,"vertex_skinned"); }
    else if persistent { g_blob(g,"vertex_persistent"); }
    else if instanced { g_blob(g,"vertex_instanced"); }
    else { g_blob(g,"vertex"); }
    if depth_only { g_words(g,[0]); }
    else { g_words(g,[shader]); g_blob(g,if layer == 3 { "fragment_oit" } else { "fragment" }); }
    let layouts: u32 = if skinned { 4 } else { 3 };
    g_words(g,[layouts,s.scene_layout,s.material_layout,s.lights_layout]);
    if skinned { g_words(g,[s.joints_layout]); }
    mesh_streams(g,skinned,persistent || instanced);
    if depth_only {
        // Bias in both depth-buffer units and screen-space depth slope.
        g_words(g,[4,G_CULL_BACK,1,1,G_DEPTH,G_LESS,1,2,0x40000000,0,0]);
    } else if layer == 3 {
        g_words(g,[4,G_CULL_BACK,1,s.samples,G_DEPTH_STENCIL,g_nearer(g),0,0,0,0,
                   2,G_RGBA16F,G_ADD,15,G_R8,G_REVEAL,1]);
    } else {
        let write: u32 = if translucent && layer != 2 { 0 } else { 1 };
        var compare = if reverse { G_GREATER } else { G_LESS };
        var mode = if translucent { G_TRANSLUCENT } else { G_OPAQUE };
        if inset { mode = if translucent { G_ALPHA } else { G_REPLACE }; }
        if layer == 1 { compare = g_farther(g); mode = G_CONSTANT; }
        if layer == 2 { compare = g_nearer_equal(g); mode = G_OPAQUE; }
        let samples: u32 = if inset { 4 } else { s.samples };
        g_words(g,[4,G_CULL_BACK,1,samples,G_DEPTH_STENCIL,compare,write,0,0,0,1,G_RGBA16F,mode,15]);
    }
    s.pipelines.insert(key,id);
    return id;
}

fn upload_rows(g: GpuFrame&, s: GpuScene&) {
    if s.dirty_start == s.dirty_end { return; }
    let at = s.dirty_start*DRAW_STRIDE;
    g_upload(g,s.draws_buffer,(at*4) as u32,bytes_of(s.uniforms[at..s.dirty_end*DRAW_STRIDE]));
    s.dirty_start = s.dirty_end;
    s.row_uploads += 1;
}

// Compare full-precision lanes, preserving the sign of zero.
fn same_model(a: const f64[16]&, b: const f64[16]&) -> bool {
    for k in 16 {
        if binary::bits_of_f64(a[k]) != binary::bits_of_f64(b[k]) { return false; }
    }
    return true;
}

fn mesh_row(g: GpuFrame&, s: GpuScene&, mat: i64, m: const MaterialRec&, model: const Mat4&,
            params: const f32[:], extra: const f32[:]) {
    let i = s.draws.len+s.uniform_gap;
    let at = i*DRAW_STRIDE;
    let revision = s.materials[mat].revision;
    let values = if params.len == 4 { params } else { m.parameters[..] };
    let old = s.uniform_keys[i].extra;
    if s.uniform_keys[i].material == mat && s.uniform_keys[i].revision == revision &&
       old == extra.len && same_model(s.uniform_keys[i].model,model.m) &&
       same_lanes(s.uniforms[at+40..at+44],values) &&
       same_lanes(s.uniforms[at+44..at+44+old],extra) { return; }
    // Merge adjacent rows. Preserve padding and clear values that a
    // shorter extra list would otherwise leave visible to a custom shader.
    // Bound queue writes even for an alternating static/animated scene.
    if s.dirty_end != i && s.row_uploads < 31 { upload_rows(g,s); s.dirty_start = i; }
    s.dirty_end = i+1;
    if extra.len < old {
        for j in extra.len..old { s.uniforms[at+44+j] = 0.0; }
    }
    mesh_uniform(s.uniforms[at..at+DRAW_LANES],m,s.materials[mat].images,model,params,extra);
    s.uniform_serial += 1;
    s.uniform_keys[i] = UniformKey {serial:s.uniform_serial,material:mat,revision:revision,model:model.m,extra:extra.len};
}

fn mesh_add<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
            mesh: i64, mat: i64, model: const Mat4&, params: const f32[:], extra: const f32[:], bones: u32, inset_index: i64) -> bool {
    let inset = inset_index >= 0;
    let source = s.next_source;
    s.next_source += 1;
    if mat >= 0 && mat < assets.materials.len && !assets.materials[mat].loaded {
        // A live edit is tried before it replaces the previous picture.
        return !g.trial;
    }
    if mat < 0 || mat >= s.materials.len || !mesh_geometry(g,s,assets,mesh) {
        write_stderr(str("cannot prepare mesh ",mesh," with material ",mat,"\n"));
        return false;
    }
    if g.bytes.len >= G_CHUNK { Flush(g); }
    let m .= assets.materials[mat];
    // Before sorting, ordinary draws with the same material differ
    // only in their geometry, packet position and uniform row. The first
    // draw already bound the textures and selected the color/depth passes.
    let reuse = !inset && bones == 0 && extra.len == 0 && mesh < assets.solid_base && s.meshes[mesh].instances == 0;
    if reuse && s.material_draw[mat] >= 0 {
        var draw = s.draws[s.material_draw[mat]];
        draw.source = source;
        draw.mesh = mesh;
        draw.vertex = s.meshes[mesh].vertex;
        draw.count = assets.meshes[mesh].idx_count as u32;
        draw.offset = ((s.draws.len+s.uniform_gap)*DRAW_STRIDE*4) as u32;
        mesh_row(g,s,mat,m,model,params,extra);
        s.draws.push(draw);
        return true;
    }
    let shader = g_program(g,dir,assets,m.shader_id);
    if shader == 0 {
        if !g.trial && m.shader_id >= 0 && m.shader_id < g.programs.len && g.programs[m.shader_id].unavailable {
            return true;
        }
        write_stderr(str("cannot load shader for mesh material ",mat,"\n")); return false;
    }
    mesh_material<Flush>(g,s,dir,assets,mat);
    let skinned = bones != 0 && s.meshes[mesh].skin != 0 && g.programs[m.shader_id].stages.skinned;
    let overlay = m.overlay && !inset;
    let translucent = overlay || m.blend || m.a != 1.0 || m.surface[8] > 0.0;
    let persistent = s.meshes[mesh].instances != 0;
    if persistent && (!g.programs[m.shader_id].stages.persistent || translucent || bones != 0) {
        write_stderr("persistent mesh instances require an opaque material with vertex_persistent and no pose\n");
        return false;
    }
    let filter = translucent && m.scene_filter && !inset && !overlay;
    var weighted: u32 = 0;
    if translucent && !inset {
        s.translucent = true;
        if s.weighted && !overlay && !filter { weighted = oit_program(g,dir,assets,m.shader_id); }
        if weighted != 0 { s.oit.active = true; }
        else if !filter { s.oit.fallback = true; }
    }
    let layer: u32 = if overlay { 1 } else if weighted != 0 { 3 } else { 0 };
    let module_id = if weighted != 0 { weighted } else { shader };
    let pipeline = mesh_pipeline(g,s,module_id,skinned,persistent,translucent,inset_index,false,layer,false);
    var visible: u32 = 0;
    if overlay {
        s.overlays = true;
        visible = mesh_pipeline(g,s,shader,skinned,persistent,true,-1,false,2,false);
    }
    let casts = m.shadow && m.lit && !translucent;
    var depth: u32 = 0;
    if !inset && s.need_depth && casts {
        depth = mesh_pipeline(g,s,shader,skinned,persistent,false,-1,true,0,false);
    }
    let batchable = reuse && !translucent && g.programs[m.shader_id].stages.instanced;
    let at = (s.draws.len+s.uniform_gap)*DRAW_STRIDE;
    if reuse { s.material_draw[mat] = s.draws.len; }
    mesh_row(g,s,mat,m,model,params,extra);
    s.draws.push(MeshDraw { source: source, count: assets.meshes[mesh].idx_count as u32,
        solid: mesh >= assets.solid_base, batch_shader: if batchable { shader } else { 0 },
        vertex: s.meshes[mesh].vertex, mesh: mesh, material: mat, pipeline: pipeline, depth_pipeline: depth, visible: visible, weighted: weighted != 0, filter: filter, casts: casts, marks: m.marks,
        skin_group: if skinned { bones } else { 0 }, offset: (at*4) as u32, translucent: translucent });
    return true;
}

fn mesh_packet_draw<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                    p: const f32[:], base: i64, next: i64&, bones: u32, inset_index: i64) -> bool {
    let mesh = p[base+LANE_DRAW_MESH] as! i64;
    let mat = p[base+LANE_DRAW_MATERIAL] as! i64;
    let model = mat4_from_f32(p,base+LANE_DRAW_TRANSFORM);
    let params = base+LANE_DRAW_PARAMETERS;
    let len: i64 = if p[params] == 4.0 { 4 } else { 0 };
    let end = next+(p[base+LANE_DRAW_EXTRA] as! i64)*4;
    if !mesh_add<Flush>(g,s,dir,assets,mesh,mat,model,p[params+1..params+1+len],p[next..end],bones,inset_index) { return false; }
    next = end;
    return true;
}

fn mesh_draw_before(a: const MeshDraw&, b: const MeshDraw&) -> bool {
    if a.visible != 0 || b.visible != 0 {
        if a.visible == 0 || b.visible == 0 { return a.visible == 0; }
        return a.offset < b.offset;
    }
    if a.translucent != b.translucent { return !a.translucent; }
    if a.translucent {
        if a.filter != b.filter { return a.filter; }
        if a.filter { return a.offset < b.offset; }
        if a.sort_depth != b.sort_depth { return a.sort_depth < b.sort_depth; }
    } else {
        if a.marks != b.marks { return a.marks < b.marks; }
        if a.material != b.material { return a.material < b.material; }
    }
    return a.offset < b.offset;
}

// Before the first sort, draw offsets are increasing packet slots. Stable
// bins preserve that tiebreaker for opaque, filtered and overlay draws.
// Only the unfiltered translucent draws need the camera depth comparison.
fn draw_bin(d: const MeshDraw&, materials: i64) -> i64 {
    if d.visible != 0 { return 8*materials+2; }
    if d.translucent { return 8*materials+(if d.filter { 0 } else { 1 }); }
    return (d.marks as i64)*materials+d.material;
}

fn mesh_sort(s: GpuScene&) {
    let count = s.materials.len;
    // Keep sparse catalogs proportional to the number of submitted items.
    if count > s.draws.len {
        sort(s.main_order) { a,b => mesh_draw_before(s.draws[a],s.draws[b]) };
        return;
    }
    var cursors: i64[>..] = [];
    cursors.resize(8*count+3,0);
    for draw in s.draws { cursors[draw_bin(draw,count)] += 1; }
    var total: i64 = 0;
    for &cursor in cursors {
        let n = cursor;
        cursor = total;
        total += n;
    }
    for draw,i in s.draws {
        let bin = draw_bin(draw,count);
        s.main_order[cursors[bin]] = i;
        cursors[bin] += 1;
    }
    sort(s.main_order[cursors[8*count]..cursors[8*count+1]]) { a,b =>
        mesh_draw_before(s.draws[a],s.draws[b])
    };
}

// The previous permutation is a hint only. Check it against the current
// material flags, view depths and packet slots before applying it.
fn mesh_order(s: GpuScene&) {
    let n = s.draws.len;
    if n < 32 {
        sort(s.draws) { a,b => mesh_draw_before(a,b) };
        return;
    }
    if n != s.main_order.len {
        s.main_order.clear();
        for i in n { s.main_order.push(i); }
    }
    for i in 1..n {
        if mesh_draw_before(s.draws[s.main_order[i]],s.draws[s.main_order[i-1]]) {
            mesh_sort(s);
            break;
        }
    }
    // Apply each permutation cycle in place, moving each draw at most
    // once. Negative indices mark visited slots until the next scan.
    for start in n {
        if s.main_order[start] < 0 || s.main_order[start] == start { continue; }
        let first = s.draws[start];
        var at = start;
        loop {
            let source = s.main_order[at];
            s.main_order[at] = -1-source;
            if source == start { break; }
            s.draws[at] = s.draws[source];
            at = source;
        }
        s.draws[at] = first;
    }
    for &index in s.main_order {
        if index < 0 { index = -1-index; }
    }
}

fn mesh_prepare<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&, p: const f32[:],
                lay: const PacketLayout&, retained: const RetainedScene&) -> bool {
    if s.solid_revision != assets.solid_revision {
        for mesh in s.meshes[assets.solid_base..] {
            if mesh.vertex != 0 {
                g_words(g,[G_DROP,mesh.vertex,G_DROP,mesh.index]);
                g.unused_ids.push(mesh.vertex);
                g.unused_ids.push(mesh.index);
            }
        }
        s.meshes.resize(assets.solid_base,MeshBuffers {});
        s.meshes.resize(assets.meshes.len,MeshBuffers {});
        s.solid_revision = assets.solid_revision;
    }
    // A variable number of immediate draws can precede a large retained
    // table. Leave a small gap so the table and subsequent draws keep
    // their uniform offsets when only the prefix changes.
    let used = lay.draws_count+retained.order.len+lay.inset_draws_count+assets.solid_materials.len;
    let padding = (64-lay.retained_after%64)%64;
    let gap: i64 = if retained.order.len >= 64 && used+padding <= 2*MAX_DRAWS+MAX_INSTANCES { padding } else { 0 };
    let n = used+gap;
    s.uniform_gap = 0;
    if n > 2*MAX_DRAWS+MAX_INSTANCES { return false; }
    if n > s.draws_capacity {
        var capacity: i64 = 64;
        while capacity < n { capacity *= 2; }
        s.draws_capacity = min(capacity,2*MAX_DRAWS+MAX_INSTANCES);
        if s.draws_buffer == 0 { s.draws_buffer = g_id(g); }
        g_words(g,[G_BUFFER,s.draws_buffer,(s.draws_capacity*DRAW_STRIDE*4) as u32,G_BUF_UNIFORM]);
        s.uniform_keys.clear();
        s.uniforms.clear();
        // A group retains the old allocation until it is replaced.
        for &binding in s.materials { binding.field = 0xffffffff; }
    }
    s.row_uploads = 0;
    s.dirty_start = 0;
    s.dirty_end = 0;
    s.uniform_keys.resize(n,UniformKey {});
    s.material_draw.clear();
    s.material_draw.resize(s.materials.len,-1);
    s.uniforms.resize(n*DRAW_STRIDE,0.0);
    s.draws.clear();
    s.translucent = false;
    s.overlays = false;
    s.weighted = p[HDR_QUALITY_OIT] > 0.0;
    s.oit.active = false;
    s.oit.fallback = false;
    var groups: u32[>..] = [];
    if !joint_palette(g,s.skin,s.palettes,assets,p,lay,s.joints_layout,groups) { return false; }
    var next = lay.extras_start;
    s.inset_order.clear();
    s.main_count = 0;
    s.next_source = 0;
    for i in lay.draws_count+1 {
        if i == lay.retained_after {
            s.uniform_gap = gap;
            for id in retained.order {
                let obj .= retained.slots[id];
                let end: i64 = if obj.override_params { 4 } else { 0 };
                if !mesh_add<Flush>(g,s,dir,assets,obj.mesh,obj.mat,obj.model,obj.parameters[0..end],p[0..0],0,-1) { return false; }
            }
        }
        if i == lay.draws_count { break; }
        let base = lay.draws_start+i*DRAW_FLOATS;
        let bones: u32 = if i < groups.len { groups[i] } else { 0 };
        if !mesh_packet_draw<Flush>(g,s,dir,assets,p,base,next,bones,-1) { return false; }
    }
    let identity = mat4_identity();
    for mat,i in assets.solid_materials {
        if !mesh_add<Flush>(g,s,dir,assets,assets.solid_base+i,mat,identity,p[..0],p[..0],0,-1) { return false; }
    }
    // Inset morph and pose targets count only packet draws.
    s.next_source -= assets.solid_materials.len;
    // The packet order breaks ties. Alpha blending depends on the view
    // depth of each object's origin, independent of the material ID.
    let view = mat4_from_f32(p,HDR_VIEW);
    s.subsurface = false;
    for &draw in s.draws {
        if !draw.translucent && (draw.marks & 4) != 0 { s.subsurface = true; }
        if draw.translucent {
            let at = (draw.offset as i64)/4+12;
            draw.sort_depth = view.m[2]*(s.uniforms[at] as f64) + view.m[6]*(s.uniforms[at+1] as f64) +
                              view.m[10]*(s.uniforms[at+2] as f64) + view.m[14];
        }
    }
    mesh_order(s);
    s.main_count = s.draws.len;
    if lay.insets_count > 0 {
        if s.inset_renderer.pipeline == 0 {
            inset_init(g,s.inset_renderer);
        }
        if s.insets.len < lay.insets_count { s.insets.resize(lay.insets_count,InsetTarget {}); }
        var index: i64 = 0;
        for i in lay.insets_count {
            let at = lay.insets_start+i*INSET_FLOATS;
            var target = s.insets[i];
            target.first = s.draws.len;
            target.count = p[at+LANE_INSET_DRAWS] as! i64;
            let visible = inset_target(g,s.inset_renderer,target,p,lay,at);
            if visible {
                if target.camera == 0 { target.camera = mesh_camera(g,s,target.scene,target.sky); }
                let proj = at+LANE_INSET_PROJECTION;
                target.reversed_z = camera_reversed(p[proj..proj+16],g.reversed_z);
                s.inset_order.push(i);
                s.insets[i] = target;
            }
            for _ in target.count {
                let base = lay.inset_draws_start+index*DRAW_FLOATS;
                let id = lay.draws_count+index;
                let bones: u32 = if id < groups.len { groups[id] } else { 0 };
                if visible {
                    if !mesh_packet_draw<Flush>(g,s,dir,assets,p,base,next,bones,i) { return false; }
                } else { s.next_source += 1; next += (p[base+LANE_DRAW_EXTRA] as! i64)*4; }
                index += 1;
            }
        }
        sort(s.inset_order) { i,j =>
            s.insets[i].after < s.insets[j].after || (s.insets[i].after == s.insets[j].after && i < j)
        };
    }
    if !morph_pass(g,s.morphs,assets,p,lay,s.draws,s.meshes,retained.order.len) { return false; }
    mesh_detail(g,assets,p,s.draws[..s.main_count],s.meshes,s.uniforms,s.uniform_keys);
    s.filters = 0;
    for draw in s.draws[..s.main_count] {
        if draw.hidden { g.stats.culled += 1; }
        else if draw.filter { s.filters += 1; }
    }
    upload_rows(g,s);
    return true;
}

// Vertex and index bindings persist within a render pass. Consecutive
// copies often change only the material offset or the joint palette.
struct MeshBinding {
    mesh: i64 = -1,
    vertex: u32 = 0,
    offset: u32 = 0,
}

fn mesh_series(g: GpuFrame&, mesh: const MeshBuffers&, draw: const MeshDraw&, bound: MeshBinding&) {
    let repeat = bound.mesh == draw.mesh && bound.vertex == draw.vertex && bound.offset == draw.vertex_offset;
    bound = MeshBinding {draw.mesh,draw.vertex,draw.vertex_offset};
    mesh_indexed(g,mesh,draw,repeat);
}

fn mesh_indexed(g: GpuFrame&, mesh: const MeshBuffers&, draw: const MeshDraw&, repeat: bool = false) {
    let size = mesh.vertices*((MESH_STRIDE*4) as u32);
    if !repeat {
        g_words(g,[G_VERTEX,0,draw.vertex,draw.vertex_offset,size,G_VERTEX,1,mesh.vertex,size,size,
                   G_INDEX,2,mesh.index,0,mesh.indices*4]);
    }
    if draw.skin_group != 0 {
        g_words(g,[G_SET_GROUP,3,draw.skin_group,0,G_VERTEX,2,mesh.skin,0,mesh.vertices*24]);
    } else if mesh.instances != 0 {
        g_words(g,[G_VERTEX,2,mesh.instances,0,mesh.instance_count*80]);
    }
    let count: u32 = if mesh.instances == 0 { 1 } else { mesh.instance_count };
    g_words(g,[G_DRAW_INDEXED,draw.count,count,draw.first,0,0]);
}

fn depth_pass(g: GpuFrame&, s: GpuScene&, layer: const DepthLayer&, view: i64) {
    let ranges = s.ranges[view*s.main_count..(view+1)*s.main_count];
    let buffer = s.instance_buffer.id;
    // Camera visibility changes frequently. Keep it on the direct path,
    // as well as very small passes and oversized command streams.
    var visible: i64 = 0;
    if g.native_bundles && view > 0 && ranges.len >= 16 && ranges.len <= 4096 {
        for r in ranges {
            if !r.skip { visible += 1; }
            if visible >= 16 { break; }
        }
    }
    if visible >= 16 { g_words(g,[G_SHADOW_PASS,(2*view+s.skin.slot) as u32]); }
    else { g_words(g,[G_BEGIN]); }
    g_words(g,[0,layer.view,2,0x3f800000,0]);
    var bound = MeshBinding {};
    var pipeline: u32 = 0;
    for draw,i in s.draws[0..s.main_count] {
        let r = ranges[i];
        if r.skip || draw.depth_pipeline == 0 { continue; }
        let target = if r.count == 0 && !draw.gpu_batch { draw.depth_pipeline } else { draw.batch_depth };
        if pipeline != target {
            pipeline = target;
            g_words(g,[G_SET_PIPELINE,pipeline,G_SET_GROUP,0,layer.camera,0,G_SET_GROUP,2,s.empty_lights,0]);
        }
        g_words(g,[G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
        if draw.gpu_batch || r.count != 0 { bound.mesh = -1; }
        if draw.gpu_batch { cull_draw(g,s.cull,s.meshes[draw.mesh],draw,view); }
        else if r.count != 0 { instance_draw(g,s.meshes[draw.mesh],draw,buffer,r); }
        else { mesh_series(g,s.meshes[draw.mesh],draw,bound); }
    }
    g_words(g,[G_END]);
}

fn shadow_passes(g: GpuFrame&, s: GpuScene&, p: const f32[:], lay: const PacketLayout&) {
    let size = p[HDR_SHADOW_TEXELS] as! u32;
    let count: i64 = if size == 0 { 0 } else { p[HDR_CASCADE_COUNT] as! i64 };
    let perspective = p[HDR_PROJECTION+11] < -0.5;
    let contact = perspective && ((count > 0 && p[HDR_SHADOW_CONTACT] > 0.0) || p[HDR_QUALITY_SSR] > 0.0);
    var changed = s.sun_count != count || s.contact_enabled != contact;
    if s.reflections.cubes == 0 && p[HDR_REFLECTION_PROBE_COUNT] > 0.0 && p[HDR_REFLECTION_BUDGET] > 0.0 {
        probe_init(g,s.reflections,s.scene_layout);
        changed = true;
    }
    let cubes = if s.reflections.cubes != 0 { s.reflections.cubes } else { s.empty_cubes };
    let table = if s.reflections.table != 0 { s.reflections.table } else { s.empty_uniform };
    var far = s.blank_depth;
    var sun = s.blank_array;
    var z = s.blank_depth;
    var screen = s.blank_array;
    if count > 0 {
        if depth_maps(g,s.sun,size,size,count) { changed = true; }
        let start = lay.lights_start+lay.lights_count*LIGHT_FLOATS;
        for i in count {
            let at = start+i*CASCADE_FLOATS;
            var layer = s.sun.layers[i];
            if layer.camera == 0 {
                layer.camera = mesh_camera(g,s,layer.uniform,s.sky_data);
                s.sun.layers[i] = layer;
            }
            depth_uniform(g,layer,p,p[HDR_SHADOW_VIEW..HDR_SHADOW_VIEW+16],p[at..at+16]);
            depth_pass(g,s,layer,1+i);
        }
        far = s.sun.layers[count-1].view;
        sun = s.sun.array;
    }
    var reflected = s.clear;
    if contact {
        changed = true;
        g.sized = true;
        if depth_maps(g,s.contact,g.scene_w,g.scene_h,2) { s.temporal.contacts = 0; }
        s.temporal.layer = 1-s.temporal.layer;
        s.temporal.contacts += 1;
        if screen_level(p) > 0 && s.temporal.accumulated {
            reflected = s.temporal.colors[s.temporal.read];
        }
        let index = s.temporal.layer;
        var layer = s.contact.layers[index];
        if layer.camera == 0 {
            layer.camera = mesh_camera(g,s,layer.uniform,s.sky_data);
            s.contact.layers[index] = layer;
        }
        g.sized = false;
        var contact_proj: f32[16] = [0.0;16];
        contact_projection(g,p,contact_proj);
        depth_uniform(g,layer,p,p[HDR_VIEW..HDR_VIEW+16],contact_proj);
        depth_pass(g,s,layer,0);
        z = layer.view;
        screen = s.contact.array;
    } else { s.temporal.contacts = 0; }
    g.sized = true;
    if (s.swarm_at != 0 || s.tracing.active || s.subsurface || s.translucent || opaque_enabled(p) || p[HDR_GRADE_OUTLINE_STRENGTH] > 0.0 ||
        lay.decals_count > 0 || lay.pbr_decals_count > 0) && s.opaque.color == 0 {
        opaque_init(g,s.opaque,s.depth,s.samples,s.color,s.empty_volume,s.clear);
        changed = true;
    }
    if s.opaque.color != 0 {
        if s.filters > 1 && s.opaque.feedback == 0 {
            s.opaque.feedback = g_texture(g,g.scene_w,g.scene_h,G_RGBA16F,G_TEX_SAMPLE|G_TEX_UPLOAD);
            s.opaque.feedback_group = g_id(g);
            changed = true;
        }
        if opaque_prepare(g,s.opaque,p,lay,s.scene_layout,s.lights_layout,s.color,s.clear,s.translucent,s.tracing.active) { changed = true; }
    }
    g.sized = false;
    if changed {
        s.sun_count = count;
        s.contact_enabled = contact;
        g_bind(g,s.scene_group,s.scene_layout,[
            s.scene_data,far,s.comparison,sun,s.environment.cube,s.environment.table_image,g.linear,s.sky_data,s.environment.probes,
            z,cubes,table,screen,reflected,s.clear,s.clear,s.empty_volume,s.empty_uniform]);
        if s.opaque.color != 0 {
            let volume = if s.opaque.volume.level > 0 { s.opaque.volume.integrated } else { s.empty_volume };
            g_bind(g,s.opaque.scene_group,s.scene_layout,[
                s.scene_data,far,s.comparison,sun,s.environment.cube,s.environment.table_image,g.linear,s.sky_data,s.environment.probes,
                z,cubes,table,screen,reflected,s.opaque.color,s.opaque.nearest,volume,s.opaque.fog]);
            if s.opaque.feedback != 0 {
                g_bind(g,s.opaque.feedback_group,s.scene_layout,[
                    s.scene_data,far,s.comparison,sun,s.environment.cube,s.environment.table_image,g.linear,s.sky_data,s.environment.probes,
                    z,cubes,table,screen,reflected,s.opaque.feedback,s.opaque.nearest,volume,s.opaque.fog]);
            }
        }
    }
}

// Mesh scene filters precede ordinary translucent geometry. Each
// reads the last completed HDR picture and the original opaque depth.
fn mesh_filters(g: GpuFrame&, s: const GpuScene&, color: u32, resolve: u32) {
    var first = true;
    for draw in s.draws[..s.main_count] {
        if !draw.filter || draw.hidden { continue; }
        var group = s.opaque.scene_group;
        if first {
            g_words(g,[G_BEGIN,1,color,resolve,2,0,0,0,0,0,G_SET_PIPELINE,s.opaque.backdrop_pipeline,
                       G_SET_GROUP,0,s.opaque.backdrop_group,0,G_DRAW,3,1,0,0,G_END]);
            first = false;
        } else {
            g_words(g,[G_COPY,s.color,s.opaque.feedback,g.scene_w,g.scene_h,0,0]);
            group = s.opaque.feedback_group;
        }
        g_words(g,[G_BEGIN,1,color,resolve,1,0,0,0,0,s.depth,1,0x3f800000,1,
                   G_SET_PIPELINE,draw.pipeline,G_SET_GROUP,0,group,0,G_SET_GROUP,2,s.lights_group,0,
                   G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
        let mesh .= s.meshes[draw.mesh];
        mesh_indexed(g,mesh,draw);
        g.stats.calls += 1;
        g.stats.triangles += (draw.count as i64)/3;
        g_words(g,[G_END]);
    }
}

// Geometry that was occluded in the previous view can be visible now.
// Load the current color and depth, then draw only the recovered meshlets.
fn draw_deferred_clusters(g: GpuFrame&,s: const GpuScene&,color: u32,resolve: u32) {
    cluster_retry(g,s.clusters);
    g_words(g,[G_BEGIN,1,color,resolve,1,0,0,0,0,s.depth,1,0x3f800000,1]);
    let lights = if s.tracing.reservoirs.has_direct { s.traced_lights } else { s.lights_group };
    var pipeline: u32 = 0;
    var marks: u32 = 0;
    for draw in s.draws[..s.main_count] {
        if draw.indirect == 0 { continue; }
        if draw.marks != marks { marks = draw.marks; g_words(g,[G_STENCIL_REFERENCE,marks]); }
        if pipeline != draw.pipeline {
            pipeline = draw.pipeline;
            g_words(g,[G_SET_PIPELINE,pipeline,G_SET_GROUP,0,s.scene_group,0,G_SET_GROUP,2,lights,0]);
        }
        g_words(g,[G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
        let mesh .= s.meshes[draw.mesh];
        cluster_draw(g,mesh,draw,mesh.vertices*((MESH_STRIDE*4) as u32));
    }
    g_words(g,[G_END]);
}

fn still_view(t: const TemporalView&) -> bool {
    return t.valid && t.previous.m[..] == t.current.m[..];
}

fn mesh_pass(g: GpuFrame&, s: GpuScene&, p: const f32[:], lay: const PacketLayout&, decals: const DecalBatch[:], trails: const TrailDraw[:]) {
    let ranges = s.ranges[..s.main_count];
    let buffer = s.instance_buffer.id;
    let color = if s.samples > 1 { s.multisample } else { s.color };
    let resolve: u32 = if s.samples > 1 { s.color } else { 0 };
    g_words(g,[G_BEGIN,1,color,resolve,2]);
    g_floats(g,[p[HDR_CLEAR],p[HDR_CLEAR+1],p[HDR_CLEAR+2],1.0]);
    g_words(g,[s.depth,2,g_depth_clear(g),2]);
    // Sort translucent surfaces before the particles and ribbons.
    // Draw both occluded and visible overlays last.
    let passes: i64 = if s.overlays { 5 } else { 3 };
    var marks: u32 = 0;
    for pass in passes {
        var group = s.scene_group;
        if pass == 1 {
            outdoor_pass(g,s.outdoors);
            g_words(g,[G_END]);
            scene_stamp(g,G_GEOMETRY_MS);
            if (s.cull.entries > 0 && !g.reversed_z) || s.clusters.used > 0 {
                pyramid_build(g,s.pyramid,s.depth,s.samples,p);
                if s.clusters.two_phase {
                    draw_deferred_clusters(g,s,color,resolve);
                    pyramid_build(g,s.pyramid,s.depth,s.samples,p);
                }
                scene_stamp(g,G_DEPTH_MS);
            } else { s.pyramid.ready = false; }
            decal_pass(g,decals,color,resolve,s.depth);
            if s.swarm_at != 0 {
                if s.swarm.pending {
                    g_fullscreen(g,s.opaque.nearest,s.opaque.depth_pipeline,s.opaque.depth_group);
                }
                let at = s.swarm_at;
                swarm_draw(g,s.swarm,p,p[at..at+(p[at-1] as! i64)],color,resolve,s.depth);
            }
            if decals.len > 0 || s.swarm_at != 0 { scene_stamp(g,G_DECALS_MS); }
            if s.tracing.active {
                g_fullscreen(g,s.opaque.nearest,s.opaque.depth_pipeline,s.opaque.depth_group);
                ray_light(g,s.tracing,s.rays,s.velocity,s.temporal.motion_map,p,lay,s.temporal.offset,
                          still_view(s.temporal),
                          s.post.effects.frame,s.environment.probes,s.opaque.nearest,s.color);
                scene_stamp(g,G_COMPOSITE_MS);
            }
            let resolve_opaque = s.translucent || opaque_enabled(p);
            if s.subsurface || resolve_opaque { g_stamp(g,G_SCENE_MS); }
            if s.subsurface {
                opaque_diffuse(g,s.opaque,s.color,s.depth,p);
                g_stamp(g,G_SUBSURFACE_MS);
            }
            if resolve_opaque {
                opaque_resolve(g,s.opaque,s.color,color,resolve,s.translucent,p,s.tracing.active,s.subsurface);
                g_stamp(g,G_OPAQUE_MS);
            }
            if !s.translucent { return; }
            if s.filters > 0 { mesh_filters(g,s,color,resolve); }
            if !s.oit.active { continue; }
            oit_begin(g,s.oit,s.depth);
        }
        if pass == 2 {
            if s.oit.active { oit_finish(g,s.oit,color,resolve); }
            if !s.oit.fallback { return; }
            g_words(g,[G_BEGIN,1,color,resolve,1,0,0,0,0,s.depth,1,0x3f800000,1]);
            marks = 0;
            if s.overlays {
                g_words(g,[G_BLEND_COLOR]);
                g_floats(g,[0.3,0.3,0.3,0.3]);
            }
        }
        if pass > 0 { group = s.opaque.scene_group; }
        var pipeline: u32 = 0;
        var bound = MeshBinding {};
        var illumination = s.lights_group;
        if pass == 0 && s.tracing.reservoirs.has_direct { illumination = s.traced_lights; }
        for draw,i in s.draws[0..s.main_count] {
            let r = ranges[i];
            if r.skip || draw.filter || draw.translucent != (pass > 0) || draw.weighted != (pass == 1) ||
               ((pass >= 3) != (draw.visible != 0)) { continue; }
            let target = if r.count != 0 || draw.gpu_batch { draw.batch } else if pass == 4 { draw.visible } else { draw.pipeline };
            if marks != draw.marks {
                marks = draw.marks;
                g_words(g,[G_STENCIL_REFERENCE,marks]);
            }
            if pipeline != target {
                pipeline = target;
                g_words(g,[G_SET_PIPELINE,pipeline,G_SET_GROUP,0,group,0,G_SET_GROUP,2,illumination,0]);
            }
            g_words(g,[G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
            let mesh .= s.meshes[draw.mesh];
            if draw.gpu_batch || r.count != 0 || draw.indirect != 0 { bound.mesh = -1; }
            if draw.gpu_batch {
                g.stats.calls += draw.gpu_levels;
                g.stats.instanced += draw.gpu_levels;
                cull_draw(g,s.cull,mesh,draw,0);
            } else if r.count != 0 {
                g.stats.calls += 1;
                g.stats.instanced += 1;
                g.stats.instances += r.count as i64;
                g.stats.triangles += ((draw.count as i64)/3)*(r.count as i64);
                instance_draw(g,mesh,draw,buffer,r);
            } else if draw.indirect != 0 {
                // A second visibility pass recovers previously occluded
                // triangles from the same draw. Only the first phase
                // contributes to the logical scene draw count.
                let count = mesh.clusters[draw.cluster_kind].count as i64;
                g.stats.calls += if g.multi_draw { 1 } else { count };
                g.stats.triangles += (draw.count as i64)/3;
                cluster_draw(g,mesh,draw,mesh.vertices*((MESH_STRIDE*4) as u32));
            } else {
                g.stats.calls += 1;
                if !draw.solid {
                    let copies = if mesh.instances != 0 { mesh.instance_count as i64 } else { 1 };
                    if mesh.instances != 0 {
                        g.stats.instanced += 1;
                        g.stats.instances += copies;
                    }
                    g.stats.triangles += ((draw.count as i64)/3)*copies;
                }
                mesh_series(g,mesh,draw,bound);
            }
        }
        if pass == 2 { particle_draw(g,s.particles,trails); }
    }
    for layer in 3 { line_draw(g,s.lines,layer); }
    g_words(g,[G_END]);
}

fn mesh_overlay(g: GpuFrame&, s: const GpuScene&, p: const f32[:], lay: const PacketLayout&, assets: const AssetStore&) {
    var cursor: i64 = 0;
    for index in s.inset_order {
        let t = s.insets[index];
        g_sprite_range(g,assets,p,lay,cursor,t.after);
        cursor = t.after;
        g_words(g,[G_BEGIN,1,t.multisample,t.color,2,0,0,0,0,t.depth,2,if t.reversed_z { 0 } else { 0x3f800000 },2]);
        for draw in s.draws[t.first..t.first+t.count] {
            g_words(g,[G_SET_PIPELINE,draw.pipeline,G_SET_GROUP,0,t.camera,0,
                       G_SET_GROUP,2,s.empty_lights,0,
                       G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
            mesh_indexed(g,s.meshes[draw.mesh],draw);
        }
        g_words(g,[G_END,G_BEGIN,1,g.target,0,1,0,0,0,0,0,
                   G_SET_PIPELINE,s.inset_renderer.pipeline,G_SET_GROUP,0,t.group,0,G_DRAW,6,1,0,0,G_END]);
    }
    g_sprite_range(g,assets,p,lay,cursor,lay.sprites_count);
}

// These settings are native-only. Browser builds never embed the network.
fn ray_options(g: GpuFrame&, surfels: bool, neural: bool) {
    if g.ray_configured && g.surfels == surfels && g.neural_enabled == neural { return; }
    g.ray_configured = true;
    g.surfels = surfels;
    g.neural_enabled = neural;
    if neural && g.neural_weights.len == 0 { g.neural_weights.append(embed_file("neural_model.bin")); }
    if g.target != 0 {
        write_stderr(str("Pen: ray options, surfels=",if surfels { 1 } else { 0 },
                         " neural=",if neural { 1 } else { 0 },"\n"));
    }
}

fn ray_defaults(g: GpuFrame&, surfels: bool, neural: bool) -> bool {
    var cache_mode: u8[>..] = [];
    var denoiser: u8[>..] = [];
    var backend: u8[>..] = [];
    let vulkan = env("WGPU_BACKEND",backend) && backend[..] == "vulkan";
    let surface = if env("PEN_SURFELS",cache_mode) { cache_mode[..] == "1" } else { surfels };
    let filter = if env("PEN_RAYDENOISER",denoiser) { denoiser[..] == "1" } else { neural };
    ray_options(g,surface,vulkan && filter);
    return vulkan;
}

fn gpu_open_features(g: GpuFrame&, assets: AssetStore&) -> bool {
    send_word(WINDOW_GPU);
    send_word(G_QUERY_FEATURES);
    var answer: u8[>..] = [];
    if !read_exact(answer,8) { return false; }
    g.storage_budget = binary::u32le(answer,4);
    if !g.ray_configured { let _ = ray_defaults(g,false,false); }
    let features = binary::u32le(answer,0);
    g.multi_draw = (features&G_FEATURE_MULTI_DRAW) != 0;
    g.clip_w = (features&G_FEATURE_CLIP_W) != 0;
    g.ray_query = (features&G_FEATURE_RAY_QUERY) != 0;
    g.open_images = (features&G_FEATURE_OPEN_IMAGE) != 0;
    g.native_images = (features&G_FEATURE_RECIPES) != 0;
    g.native_overlap = (features&G_FEATURE_OVERLAP) != 0;
    assets.native_recipes = g.native_images;
    assets.native_meshes = (features & G_FEATURE_PREPARE) != 0;
    g.texture_families = features & ~(G_FEATURE_MULTI_DRAW|G_FEATURE_RAY_QUERY|G_FEATURE_HDR|G_FEATURE_RECIPES|G_FEATURE_PREPARE|G_FEATURE_OVERLAP|G_FEATURE_CLIP_W|G_FEATURE_OPEN_IMAGE);
    g.output_display = GpuDisplay {};
    if (features&G_FEATURE_HDR) != 0 {
        if !read_exact(answer,12) { return false; }
        if !g.preview {
            g.output_display.space = binary::u32le(answer,0);
            g.output_display.headroom = binary::f32_of_bits(binary::u32le(answer,4));
            g.output_display.white = binary::f32_of_bits(binary::u32le(answer,8));
            if g.output_display.space < G_EXTENDED_SRGB || g.output_display.space > G_HDR10 ||
               !is_finite_f32(g.output_display.headroom) || g.output_display.headroom <= 1.0 ||
               !is_finite_f32(g.output_display.white) || g.output_display.white <= 0.0 { return false; }
        }
    }
    return true;
}

fn gpu_present(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&, cat: const Catalog&,
               p: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
               viewport_w: i64, viewport_h: i64, pixels: u8[>..]&, flight: AotFrame? = null) -> bool {
    // Resolution changes use the previous frame's GPU timestamps.
    if (g.timing.budget > 0.0 || g.trial || g.preview || g.history_only || g.timing.active != g.timing.enabled) &&
       !gpu_collect(g) { return false; }
    let width = if g.preview { g.width as i64 } else { viewport_w };
    let height = if g.preview { g.height as i64 } else { viewport_h };
    if g.target == 0 && !gpu_open_features(g,assets) { return false; }
    let live_loads = assets.native_meshes && !g.trial && !g.preview && !g.history_only && !g.settling;
    if live_loads {
        if g.loads.active {
            for id in assets.recent_meshes { remember_load(g.loads,id); }
        }
        assets.recent_meshes.clear();
    }
    g.native_bundles = !g.trial && !g.preview;
    g.timing.active = g.timing.enabled && !g.trial && !g.history_only;
    if g.timing.active { gpu_resolution(g.timing); }
    // A loose mesh cache miss can otherwise issue a synchronous baking
    // request outside a chunk. Use the same local baker in this case.
    let native = assets.native_meshes;
    if flight {
        if !aot_dispatch(flight) { return false; }
        assets.native_meshes = false;
    }
    let ok = gpu_record_native(g,s,dir,assets,p,lay,retained,width,height) { commands =>
        // The first upload starts the next submission. Drain the previous
        // reply before any chunk, including a mid-frame asset upload.
        if aot_drain(flight) && gpu_collect(commands) { g_chunk(commands,true); }
        else { commands.bytes.clear(); }
    };
    assets.native_meshes = native;
    if !aot_drain(flight) || !gpu_collect(g) { return false; }
    if !ok {
        // An empty final chunk cancels a partially prepared upload. Drain
        // its acknowledgement before a live session retries on this pipe.
        if g.streaming { g.bytes.clear(); let _ = g_finish(g,width,height,pixels); }
        return false;
    }
    if g.timing.log {
        g.stats.render_scale = g.timing.scale;
        g.stats.gpu_instances = s.cull.entries;
        g.stats.cull_input = s.cull.bytes;
        g.stats.cull_upload = s.cull.uploaded;
        g.stats.instance_upload = s.cull.transforms;
    }
    if g.stats.boundaries[0] != 0 { g.stats.boundaries[5] = clock_ns(); }
    // Preload uses the same reply pipe as the queued submission. Only
    // ask between submissions, never between chunks of a frame.
    if live_loads && g.loads.active && !g.streaming && !advance_preload(g.loads,cat,assets,dir) { return false; }
    if !g_finish(g,width,height,pixels) { return false; }
    if live_loads && !g.loads.initialized { start_preload(g.loads,cat,assets); }
    return g.pending_frame != 0 || gpu_metrics(g,g.stats);
}

fn gpu_collect(g: GpuFrame&) -> bool {
    if g.pending_frame == 0 { return !g.submission_failed; }
    let frame = g.pending_frame;
    g.pending_frame = 0;
    send_word(WINDOW_GPU);
    send_word(G_COLLECT_FRAME);
    var result: u8[>..] = [];
    if !read_exact(result,4) || binary::u32le(result,0) != 1 || !gpu_metrics(g,g.pending_stats) {
        g.submission_failed = true;
        write_stderr(str("error: WebGPU submission failed for frame ",frame,"\n"));
        return false;
    }
    if g.pending_stats.boundaries[0] != 0 { submission_log(frame,g.pending_stats); }
    return true;
}

fn gpu_metrics(g: GpuFrame&, stats: DrawStats&) -> bool {
    if g.timing.active {
        var times: u8[>..] = [];
        if !read_exact(times,(G_TIME_COUNT+1)*4) { return false; }
        g.timing.fresh = binary::u32le(times,G_TIME_COUNT*4) != 0;
        for i in G_TIME_COUNT { g.timing.ms[i] = binary::f32_of_bits(binary::u32le(times,i*4)); }
        g.timing.previous_picture = g.timing.skip_pixels && g.timing.ms[G_SHADOW_MS] >= 0.0;
        g.timing.frames += 1;
        if g.timing.log {
            let t = g.timing.ms;
            let d = stats;
            write_stderr(str("gpu at ",g.timing.frames,": draws ",d.calls," instanced ",d.instanced,
                             " instances ",d.instances," triangles ",d.triangles," shadow_faces ",d.shadow_faces," kept ",d.shadow_kept,
                             " resident ",d.resident," cluster_input ",d.cluster_input," cluster_upload ",d.cluster_upload,
                             " tlas_input ",d.tlas_input," tlas_upload ",d.tlas_upload,
                             " transformed ",d.transformed," probes ",d.probes," rays ",d.rays," scroll_in ",d.scroll_in,
                             " culled ",d.culled," shadow_culled ",d.shadow_culled," gpu_instances ",d.gpu_instances,
                             " cull_input ",d.cull_input," cull_upload ",d.cull_upload,
                             " instance_upload ",d.instance_upload," render_scale ",d.render_scale,
                             " meshlet_slots ",d.meshlet_slots," multi_draw ",g.multi_draw," ray_query ",g.ray_query,
                             " recent_ms shadow ",t[G_SHADOW_MS]," culling ",t[G_CULL_MS],
                             " volume ",t[G_VOLUME_MS]," scene ",gpu_scene_ms(g.timing),
                             " probe_trace ",t[G_PROBE_TRACE_MS]," probe_blend ",t[G_PROBE_BLEND_MS],
                             " probe_borders ",t[G_PROBE_BORDERS_MS]," probe_relocate ",t[G_PROBE_RELOCATE_MS],
                             " probe_pack ",t[G_PROBE_PACK_MS]," subsurface ",t[G_SUBSURFACE_MS],
                             " opaque ",t[G_OPAQUE_MS]," post ",t[G_POST_MS],
                             " overlay ",t[G_OVERLAY_MS]," total ",t[G_TOTAL_MS],"\n"));
        }
    }
    if stats.boundaries[0] != 0 {
        var times: u8[>..] = [];
        if !read_exact(times,20) { return false; }
        stats.shadow_reused = binary::f32_of_bits(binary::u32le(times,12)) as i64;
        stats.shadow_recorded = binary::f32_of_bits(binary::u32le(times,16)) as i64;
        for i in 3 { stats.device_ms[i] = binary::f32_of_bits(binary::u32le(times,i*4)); }
    }
    return true;
}

struct PicturePasses {
    scene: bool,
    filters: bool,
    sharp: f32,
    fx: bool,
    temporal: bool,
    world_lines: bool,
}

// The packager also checks the opening packets. Its detection cannot
// predict future levels, so the 2D player checks every picture again.
fn picture_passes(p: const f32[:], lay: const PacketLayout&, retained: bool, filters: bool,
                  world_lines: bool, swarm: bool, scale: f32) -> PicturePasses {
    let sharp = post_sharpness(p,scale);
    let fx = post_has_fx(p);
    let temporal = needs_history(p) || focus_enabled(p);
    let scene_needed = lay.cameras_count > 0 || swarm || world_lines || temporal || lay.emitters_count > 0 || lay.ribbons_count > 0 ||
                       p[HDR_REFLECTION_PROBE_COUNT] > 0.0 || outdoors_present(p,lay) ||
                       lay.solids_count > 0 || lay.draws_count > 0 || retained || lay.fields_count > 0 ||
                       lay.insets_count > 0 || opaque_enabled(p) || p[HDR_EXPOSURE_AUTO] > 0.0 || filters || fx || sharp > 0.0;
    return PicturePasses {scene_needed,filters,sharp,fx,temporal,world_lines};
}

// Both browser tiers and the desktop renderer use the same test for
// scene passes. The 2D entry never references the 3D shader pipelines.
fn gpu_open(g: GpuFrame&, s: GpuScene&, assets: const AssetStore&, original: const f32[:],
            lay: const PacketLayout&, width: i64, height: i64) {
    if s.inspector.showing { viewport_update(s.inspector,original,lay,width,height,g.stats.calls); }
    g.stats = DrawStats {};
    s.cull.entries = 0;
    s.cull.bytes = 0;
    s.cull.transforms = 0;
    s.cull.uploaded = 0;
    g.bytes.clear();
    while g.discard_before > 1 {
        g.discard_before -= 1;
        g_words(g,[G_DROP,g.discard_before]);
    }
    if g.target == 0 { g_init(g,width,height,assets); }
    if s.drop_cameras {
        for i in s.cameras.len { camera_clear(g,s,i); }
        s.cameras.clear();
        g.camera_images.clear();
        for &binding in s.materials { binding.field = 0xffffffff; }
        s.drop_cameras = false;
    }
    g_stamp(g,G_TOTAL_MS);
}

fn gpu_begin(g: GpuFrame&, s: GpuScene&, assets: const AssetStore&, original: const f32[:],
             lay: const PacketLayout&, retained: const RetainedScene&, moved: f32[>..]&) -> PicturePasses {
    scene_size(g,s,original);
    if temporal_camera(s.temporal,original,g,moved) { s.post.meter.reset = true; }
    let p = if moved.len == 0 { original } else { moved[..] };
    s.inset_order.clear();
    var filters = false;
    for i in lay.sprites_count {
        let mid = p[lay.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64;
        if assets.materials[mid].scene_filter { filters = true; break; }
    }
    let world_lines = line_prepare(g,s.lines,p,lay,s.samples,s.inspector);
    s.swarm_at = swarm_offset(p,lay);
    let passes = picture_passes(p,lay,retained.slots.len > 0,filters,world_lines,s.swarm_at != 0,g.timing.scale);
    if !passes.scene || p[HDR_EXPOSURE_CUT] != 0.0 { s.pyramid.ready = false; }
    return passes;
}

fn gpu_flat(g: GpuFrame&, p: const f32[:]) {
    g_words(g,[G_BEGIN,1,g.target,0,2]);
    g_floats(g,[tone_clear(p[HDR_CLEAR]),tone_clear(p[HDR_CLEAR+1]),tone_clear(p[HDR_CLEAR+2]),1.0]);
    g_words(g,[0,G_END]);
    g_stamp(g,G_SCENE_MS);
}

fn finish_picture(g: GpuFrame&) {
    if !g.history_only && !g.timing.skip_pixels { g_picture(g); return; }
    if g.timing.active && g.timing.detail { g_words(g,[G_WAIT_PREVIOUS]); }
    g_words(g,[G_SUBMIT]);
}

fn gpu_overlay<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: const AssetStore&,
                      p: const f32[:], lay: const PacketLayout&) -> bool {
    g_stamp(g,G_POST_MS);
    if lay.extensions_count > 0 && !world_draw<Flush>(g,s.world,s.world_groups,dir,assets,p,lay) {
        return false;
    }
    shape_prepare<Flush>(g,s.shapes,p,lay,s.inspector);
    shape_draw(g,s.shapes,0,s.shapes.base);
    mesh_overlay(g,s,p,lay,assets);
    shape_draw(g,s.shapes,s.shapes.base,s.shapes.overlay);
    if s.lines.count[3] != 0 {
        g_words(g,[G_BEGIN,1,g.target,0,1,0,0,0,0,0]);
        line_draw(g,s.lines,3);
        g_words(g,[G_END]);
    }
    g_stamp(g,G_OVERLAY_MS);
    if g.camera > 0 { g_words(g,[G_CAMERA_END]); return true; }
    finish_picture(g);
    return true;
}

fn gpu_record_2d<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     width: i64, height: i64) -> bool {
    gpu_open(g,s,assets,original,lay,width,height);
    var moved: f32[>..] = [];
    let passes = gpu_begin(g,s,assets,original,lay,retained,moved);
    let p = if moved.len == 0 { original } else { moved[..] };
    if passes.scene {
        write_stderr("This picture requires the full web renderer. Build with --web-features web-3d.\n");
        return false;
    }
    let _ = video_update<Flush>(g,dir,assets,p,lay);
    gpu_flat(g,p);
    if !g_prepare_sprites<Flush>(g,dir,assets,p,lay,0) { return false; }
    return gpu_overlay<Flush>(g,s,dir,assets,p,lay);
}

fn gpu_record_native<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     width: i64, height: i64) -> bool {
    return gpu_record<Flush>(g,s,dir,assets,original,lay,retained,width,height) { store,mesh,dag,streaming =>
        prepare_loose(store,mesh,dag,streaming);
    };
}

fn gpu_record<Flush,Prepare>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     width: i64, height: i64) -> bool {
    gpu_open(g,s,assets,original,lay,width,height);
    if video_update<Flush>(g,dir,assets,original,lay) {
        for &binding in s.materials { binding.field = 0xffffffff; }
    }
    if (lay.cameras_count > 0 || s.cameras.len > 0) && !g.loading_assets {
        var views: ScreenView[>..] = [];
        if !camera_render_all<Flush,Prepare>(g,s,dir,assets,original,lay,retained,views) { return false; }
        if views.len > 0 { return split_present<Flush>(g,s,dir,assets,original,lay,retained,views); }
    }
    return gpu_view<Flush,Prepare>(g,s,dir,assets,original,lay,retained);
}

fn gpu_view<Flush,Prepare>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     original: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&) -> bool {
    var moved: f32[>..] = [];
    let passes = gpu_begin(g,s,assets,original,lay,retained,moved);
    let p = if moved.len == 0 { original } else { moved[..] };
    let filters = passes.filters;
    let sharp = passes.sharp;
    let fx = passes.fx;
    let temporal = passes.temporal;
    let world_lines = passes.world_lines;
    if passes.scene {
        let measure = g.camera == 0 && g.timing.submission && !g.preview && !g.trial && !g.history_only;
        if measure {
            g.stats.boundaries[0] = clock_ns();
            g_words(g,[G_SUBMISSION]);
        }
        if s.scene_layout == 0 { mesh_initialize(g,s,assets,p); }
        else if p[HDR_QUALITY_FILTERING] != (s.filtering as f32) {
            mesh_filtering(g,s,p);
            // Existing bind groups retain the old sampler. Rebind on next use.
            for &binding in s.materials { binding.field = 0xffffffff; }
        }
        if s.color == 0 { scene_targets(g,s); }
        mesh_fields(g,s);
        s.need_depth = p[HDR_SHADOW_TEXELS] > 0.0 || p[HDR_SHADOW_LOCAL] > 0.0 || p[HDR_QUALITY_SSR] > 0.0;
        if measure { g.stats.boundaries[1] = clock_ns(); }
        if !g.loading_assets && !mesh_prepare<Flush>(g,s,dir,assets,p,lay,retained) { return false; }
        var trails: TrailDraw[>..] = [];
        particle_prepare<Flush>(g,s.particles,trails,dir,assets,original,p,lay,s.samples);
        var targets: u32[>..] = [];
        let outline = outline_targets(p,lay,targets);
        var inspected: u32[>..] = [];
        var combined: u32[>..] = [];
        viewport_targets(s.inspector,lay.draws_count,inspected);
        // Keep both sets out of instancing and meshlet batches, but
        // draw the masks independently so their style IDs cannot collide.
        if inspected.len != 0 && outline > 0 {
            combined.append(targets);
            for style,i in inspected { combined[i] |= style; }
        }
        let masked = if combined.len != 0 { combined[..] } else if inspected.len != 0 { inspected[..] } else { targets[..] };
        if measure { g.stats.boundaries[2] = clock_ns(); }
        g_stamp(g,G_SCENE_MS);
        var shared = dictionary<InstanceState,i64> {};
        // Sorting changed the draw indices. Resolve each instanced pipeline
        // once per material in the new order, excluding masked geometry.
        s.material_draw.clear();
        s.material_draw.resize(s.materials.len,-1);
        for i in s.main_count {
            let draw .= s.draws[i];
            if draw.batch_shader == 0 || draw.vertex != s.meshes[draw.mesh].vertex { continue; }
            if masked.len > 0 && (draw.source < lay.retained_after || draw.source >= lay.retained_after+retained.order.len) {
                let index = packet_draw(draw.source,lay,retained);
                if index >= 0 && index < masked.len && masked[index] != 0 { continue; }
            }
            let mat = draw.material;
            let previous = s.material_draw[mat];
            if previous >= 0 {
                s.draws[i].batch = s.draws[previous].batch;
                s.draws[i].batch_depth = s.draws[previous].batch_depth;
                s.draws[i].batch_material = s.draws[previous].batch_material;
                continue;
            }
            s.material_draw[mat] = i;
            let color = mesh_pipeline(g,s,draw.batch_shader,false,false,false,-1,false,0,true);
            s.draws[i].batch = color;
            s.draws[i].batch_material = mat;
            if assets.materials[mat].parameterized {
                var m = assets.materials[mat];
                m.parameters = [0.0;4];
                m.sprite_checked = false;
                s.draws[i].batch_material = shared.get_or_insert(InstanceState {material:m,field:s.materials[mat].field},mat);
            }
            if draw.depth_pipeline != 0 {
                let depth = mesh_pipeline(g,s,draw.batch_shader,false,false,false,-1,true,0,true);
                s.draws[i].batch_depth = depth;
            }
        }
        let fixed = if g.settling { 0 } else { retained.order.len };
        instance_partitions(s.draws[..s.main_count],lay.retained_after,fixed,s.materials.len);
        cluster_prepare<Prepare,Flush>(g,s.clusters,s.pyramid,assets,p,lay,retained,masked,s.draws[..s.main_count],s.meshes,s.uniforms);
        var records: LocalShadow[>..] = [];
        records.resize(lay.lights_count,LocalShadow {});
        var faces: LightFace[>..] = [];
        if lay.lights_count > 0 { local_lights(p,lay,MAX_LOCAL_FACES,records,faces); }
        var capture: i64 = -1;
        if s.reflections.planned > 0 && !g.loading_assets {
            capture = s.reflections.memory.slots[s.reflections.memory.current].packet;
        }
        cull_dispatch<Flush>(g,s.cull,s.pyramid,assets,original,lay,faces,capture,s.draws[..s.main_count],s.meshes,s.uniforms,
                      s.cull_params,s.cull_batches,s.cull_commands,s.cull_fixed,s.cull_input,s.cull_order);
        instance_plan<Flush>(g,s.instance_buffer,s.ranges,s.placements,s.draws[..s.main_count],
                             s.uniforms,original,lay,faces,s.cull.cascades,capture,fixed);
        g_stamp(g,G_CULL_MS);
        if measure { g.stats.boundaries[3] = clock_ns(); }
        if trails.len > 0 || world_lines || outline > 0 || inspected.len != 0 {
            s.translucent = true;
            s.oit.fallback = true;
        }
        var live_probes = false;
        var edits: RayBox[>..] = [];
        s.tracing.active = false;
        if (p[HDR_QUALITY_DDGI] > 0.0 || p[HDR_QUALITY_RAY_TRACING] > 0.0) && !g.loading_assets {
            let ready = ray_prepare<Flush>(g,s.rays,s.objects,edits,assets,s.draws[..s.main_count],
                                           s.uniforms,s.uniform_keys,lay.retained_after,fixed,s.tree_rows,s.instance_rows);
            live_probes = ready && use_indirect_probes(g,p);
            s.tracing.active = ready && p[HDR_QUALITY_RAY_TRACING] > 0.0;
        }
        if !s.tracing.active { s.tracing.remembered = false; }
        area_upload<Flush>(g,s.area,dir,assets,p,lay);
        mesh_lighting(g,s,original,lay,records,faces);
        var scene: f32[SCENE_LANES] = [0.0;SCENE_LANES];
        scene_uniform(scene,p,lay,true,s.elapsed);
        if p[HDR_QUALITY_UPSCALE] > 0.0 && g.scene_w < g.width {
            let ratio = (g.scene_w as f64)/(g.width as f64);
            scene[87+20*MAX_CASCADES] = max_f64(-2.5,log_pure(ratio)/0.6931471805599453) as f32;
        }
        g_upload(g,s.scene_data,0,bytes_of(scene[..]));
        var sky: f32[112] = [0.0;112];
        sky_uniform(sky,p);
        environment_light(g,s.environment,s.probe_values,sky,p);
        if live_probes {
            indirect_update(g,s.indirect,s.environment,s.rays,edits,original,lay,sky);
        } else {
            for &grid in s.indirect.grids { grid.rays = 0; }
        }
        g_stamp(g,G_SCENE_MS);
        if measure { g.stats.boundaries[4] = clock_ns(); }
        shadow_passes(g,s,p,lay);
        g_stamp(g,G_SHADOW_MS);
        mesh_reflections(g,s,p,lay,scene,sky);
        scene_stamp(g,G_REFLECTIONS_MS);
        if !s.tracing.active || p[HDR_QUALITY_RAY_TRACING] < 2.0 {
            screen_light(g,sky,s.temporal,p,s.post.effects.frame);
        }
        g_upload(g,s.sky_data,0,bytes_of(sky[..]));
        if fog_level(p) > 0 {
            g_stamp(g,G_SCENE_MS);
            volume_dispatch(g,s.opaque.volume,s.scene_group,s.lights_group);
            g_stamp(g,G_VOLUME_MS);
        }
        g.sized = true;
        if s.swarm_at != 0 {
            g.sized = false;
            swarm_prepare(g,s.swarm,p[s.swarm_at..],s.samples,s.opaque.nearest);
            g.sized = true;
        }
        outdoor_prepare(g,s.outdoors,s.samples,p,lay);
        var batches: DecalBatch[>..] = [];
        decal_prepare<Flush>(g,s.decals,dir,assets,p,lay,s.samples,s.opaque.depth_view,s.flat,false,s.decal_groups,batches);
        decal_prepare<Flush>(g,s.pbr_decals,dir,assets,p,lay,s.samples,s.opaque.depth_view,s.flat,true,s.pbr_groups,batches);
        if s.oit.active { oit_init(g,s.oit,s.samples); }
        if trails.len > 0 {
            let mist = if s.opaque.volume.level > 0 { s.opaque.volume.integrated } else { s.empty_volume };
            particle_bind(g,s.particles,trails,s.opaque.nearest,mist,s.opaque.fog);
        }
        if s.tracing.active || needs_history(p) {
            // Extra cameras can skip pictures, so only the main view infers.
            var inferred: InstanceMotion[>..] = [];
            if g.camera == 0 { moved_draws(s.placed_keys,s.placed_models,original,lay,s.meshes,s.temporal.valid,inferred); }
            scene_stamp(g,G_SCENE_MS);
            velocity_pass(g,s.velocity,s.temporal,p,lay,retained,s.draws[0..s.main_count],
                          s.meshes,s.uniforms,s.palettes,assets,inferred,s.tracing.active);
            scene_stamp(g,G_VELOCITY_MS);
        } else { s.placed_keys.clear(); }
        // Ultra traces the shadows of point and spot lights before their
        // materials are lit. Transmission, captures and fog use shadow maps.
        let direct = s.tracing.active && p[HDR_QUALITY_RAY_TRACING] >= 3.0 && casts_local(p,lay);
        s.tracing.reservoirs.has_direct = direct;
        if direct {
            let shadows = ray_direct(g,s.tracing,s.rays,s.velocity,s.temporal.motion_map,p,lay,s.temporal.offset,
                                     still_view(s.temporal),s.post.effects.frame);
            let atlas = if s.local.array != 0 { s.local.array } else { s.blank_array };
            let faces = if s.local.array != 0 { s.local_matrices } else { s.empty_storage };
            g_bind(g,s.traced_lights,s.lights_layout,[s.grid,s.lights,s.light_ranges,s.light_indices,
                                                    atlas,s.comparison,faces,s.area.data,shadows]);
            scene_stamp(g,G_DIRECT_MS);
        }
        mesh_pass(g,s,p,lay,batches,trails);
        if s.translucent { scene_stamp(g,G_TRANSPARENT_MS); }
        if outline > 0 {
            outline_draw(g,s.outline,p,lay,retained,p[outline..],targets,s.draws[..s.main_count],
                         s.meshes,s.uniforms,s.palettes,s.opaque.nearest,s.color);
        }
        if inspected.len != 0 {
            outline_draw(g,s.inspection,p,lay,retained,VIEW_STYLES,inspected,s.draws[..s.main_count],
                         s.meshes,s.uniforms,s.palettes,s.opaque.nearest,s.color);
        }
        if outline > 0 || inspected.len != 0 { scene_stamp(g,G_OUTLINE_MS); }
        g_stamp(g,G_SCENE_MS);
        if s.post.pipeline == 0 { display_init(g,s.post,s.resolved,s.clear,s.depth,s.samples); }
        if temporal {
            let opaque: u32 = if s.translucent { s.opaque.color } else { 0 };
            temporal_finish(g,s.temporal,p,s.samples,s.color,s.depth,s.temporal.motion_map,opaque,s.post.exposure,s.resolved);
        }
        s.temporal.previous = s.temporal.current;
        s.temporal.valid = true;
        if g.history_only && g.camera == 0 {
            meter_picture(g,s.post.meter,s.resolved,s.post.exposure,p);
            g.sized = false;
            g_words(g,[G_SUBMIT]);
            return true;
        }
        post_present(g,s.post,s.resolved,s.clear,s.depth,s.samples,filters,p,s.temporal.offset);
        if sharp > 0.0 { effects_sharpen(g,s.post.effects,sharp,filters || !fx); }
    } else { gpu_flat(g,p); }
    g.sized = false;
    if !g_prepare_sprites<Flush>(g,dir,assets,p,lay,if passes.scene { s.color } else { 0 }) { return false; }
    g.sized = true;
    if filters { post_filtered(g,s.post,p); }
    if fx {
        var depth = s.clear;
        if p[HDR_GRADE_OUTLINE_STRENGTH] > 0.0 {
            depth = s.opaque.nearest;
            if !s.translucent { g_fullscreen(g,depth,s.opaque.depth_pipeline,s.opaque.depth_group); }
        }
        let source = if sharp > 0.0 && !filters { s.post.effects.sharp_image } else { g.target };
        effects_finish(g,s.post.effects,source,depth,p);
    }
    g.sized = false;
    return gpu_overlay<Flush>(g,s,dir,assets,p,lay);
}

// Render with the normal opaque mesh pipelines, but give each cube face a
// separate camera and no screen-space or local reflection feedback.
fn mesh_reflections(g: GpuFrame&, s: GpuScene&, p: const f32[:], lay: const PacketLayout&,
                    scene: f32[:], sky: const f32[:]) {
    if s.reflections.cubes == 0 { return; }
    let count = s.reflections.planned;
    s.reflections.planned = 0;
    if count > 0 && !g.loading_assets {
        let slot = s.reflections.memory.current;
        let at = s.reflections.memory.slots[slot].packet;
        let position = p[at+LANE_REFLECTION_PROBE_POSITION..at+LANE_REFLECTION_PROBE_POSITION+3];
        let far = p[at+LANE_REFLECTION_PROBE_FAR];
        probe_targets(g,s.reflections,s.samples);
        capture_lights(g,s.reflections.lights,p,lay,position,far);
        let lighting = s.reflections.lights;
        let atlas = if s.local.array != 0 { s.local.array } else { s.blank_array };
        g_bind(g,lighting.group,s.lights_layout,[lighting.uniform,s.lights,lighting.ranges,lighting.indices,
                                                 atlas,s.comparison,s.local_matrices,s.area.data,s.clear]);
        g_upload(g,s.reflections.sky,0,bytes_of(sky));
        let color = if s.samples == 1 { s.reflections.resolved } else { s.reflections.multi };
        let resolve: u32 = if s.samples == 1 { 0 } else { s.reflections.resolved };
        let shadow = if s.sun_count > 0 { s.sun.layers[s.sun_count-1].view } else { s.blank_depth };
        let sun = if s.sun_count > 0 { s.sun.array } else { s.blank_array };
        for _ in count {
            let face = s.reflections.memory.done;
            if s.reflections.views[face] == 0 {
                s.reflections.views[face] = g_buffer(g,SCENE_LANES*4,G_BUF_UNIFORM);
                s.reflections.cameras[face] = g_id(g);
            }
            let camera = s.reflections.cameras[face];
            let uniform = s.reflections.views[face];
            probe_camera(scene,face,position,far);
            // Probe captures reuse the main view's material pipelines.
            if g.reversed_z {
                scene[26] = 0.05/(far-0.05);
                scene[30] = 0.05*far/(far-0.05);
            }
            g_upload(g,uniform,0,bytes_of(scene));
            g_bind(g,camera,s.scene_layout,[
                uniform,shadow,s.comparison,sun,s.environment.cube,s.environment.table_image,g.linear,
                s.reflections.sky,s.environment.probes,s.blank_depth,s.empty_cubes,s.empty_uniform,
                s.blank_array,s.clear,s.clear,s.clear,s.empty_volume,s.empty_uniform]);
            g_words(g,[G_BEGIN,1,color,resolve,2,0,0,0,0x3f800000,s.reflections.depth,2,g_depth_clear(g),2]);
            var pipeline: u32 = 0;
            var marks: u32 = 0;
            for draw,i in s.draws[..s.main_count] {
                let r = s.ranges[s.cull.capture*s.main_count+i];
                if r.skip { continue; }
                if marks != draw.marks {
                    marks = draw.marks;
                    g_words(g,[G_STENCIL_REFERENCE,marks]);
                }
                let target = if draw.gpu_batch || r.count != 0 { draw.batch } else { draw.pipeline };
                if pipeline != target {
                    pipeline = target;
                    g_words(g,[G_SET_PIPELINE,pipeline,G_SET_GROUP,0,camera,0,G_SET_GROUP,2,lighting.group,0]);
                }
                g_words(g,[G_SET_GROUP,1,s.materials[draw.material].group,1,draw.offset]);
                if draw.gpu_batch {
                    let capture_view: i64 = if draw.casts { s.cull.capture } else { 1 };
                    cull_draw(g,s.cull,s.meshes[draw.mesh],draw,capture_view);
                } else if r.count != 0 { instance_draw(g,s.meshes[draw.mesh],draw,s.instance_buffer.id,r); }
                else { mesh_indexed(g,s.meshes[draw.mesh],draw); }
            }
            g_words(g,[G_END]);
            probe_finish(g,s.reflections,face,position);
            s.reflections.memory.done += 1;
        }
        if s.reflections.memory.done == 6 {
            probe_filter(g,s.reflections,slot);
            s.reflections.memory.slots[slot].revision = s.reflections.memory.revision;
            s.reflections.memory.slots[slot].dirty = false;
            s.reflections.memory.current = -1;
        }
    }
    probe_table(g,s.reflections,p);
}

// Only active split-screen slots retain targets. Named camera feeds
// stay available even when the guest stops updating them, until a reset.
fn camera_clear(g: GpuFrame&, s: GpuScene&, index: i64) {
    let key = s.cameras[index].key;
    let empty = TemporalView {};
    release_sized(g,index+1,0,empty);
    camera_release(g,s.cameras[index],0);
    camera_release(g,s.cameras[index],1);
    s.cameras[index] = CameraState {key:key};
}

fn camera_slot(s: GpuScene&, key: i64) -> i64 {
    for i in s.cameras.len { if s.cameras[i].key == key { return i; } }
    s.cameras.push(CameraState {key:key});
    return s.cameras.len-1;
}

fn camera_render<Flush,Prepare>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                     input: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                     index: i64, w: u32, h: u32) -> bool {
    let key = s.cameras[index].key;
    let resized = w != s.cameras[index].width || h != s.cameras[index].height;
    camera_output(g,s.cameras[index],w,h,resized);
    let frame = s.post.effects.frame;
    g.camera = index+1;
    camera_switch(g,s,index);
    s.post.effects.frame = frame;
    let ok = gpu_view<Flush,Prepare>(g,s,dir,assets,input,lay,retained);
    camera_switch(g,s,index);
    g.camera = 0;
    if !ok { return false; }
    if key >= 0 {
        let front = s.cameras[index].front;
        if resized { camera_release(g,s.cameras[index],1-front); }
        if g.camera_images.len < g.images.len { g.camera_images.resize(g.images.len,0); }
        g.camera_images[key] = s.cameras[index].views[front];
        for mat,i in assets.materials {
            if mat.texture_id == key && i < s.materials.len { s.materials[i].field = 0xffffffff; }
        }
    }
    return true;
}

fn camera_render_all<Flush,Prepare>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                 p: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&, views: ScreenView[>..]&) -> bool {
    if !camera_rectangles(g,p,lay,views) { return false; }
    for i in s.cameras.len {
        let key = s.cameras[i].key;
        if key < -views.len && s.cameras[i].width != 0 { camera_clear(g,s,i); }
    }
    var packet: f32[>..] = [];
    var child = lay;
    for i in lay.cameras_count {
        let c = lay.cameras_start+i*CAMERA_TARGET_FLOATS;
        if p[c+LANE_CAMERA_TARGET_SPLIT_SCREEN] != 0.0 { continue; }
        let mat = p[c+LANE_CAMERA_TARGET_MATERIAL] as! i64;
        if mat < 0 || mat >= assets.materials.len || !assets.materials[mat].loaded { continue; }
        let key = assets.materials[mat].texture_id;
        if key < 0 || key >= g.images.len { continue; }
        if !camera_right_handed(p[c+LANE_CAMERA_TARGET_VIEW..c+LANE_CAMERA_TARGET_VIEW+16]) { return false; }
        let w = camera_dimension(p[c+LANE_CAMERA_TARGET_WIDTH]);
        let h = camera_dimension(p[c+LANE_CAMERA_TARGET_HEIGHT]);
        let index = camera_slot(s,key);
        if packet.len == 0 { camera_packet(p,lay,false,packet,child); }
        camera_matrices(packet,p,c);
        if !camera_render<Flush,Prepare>(g,s,dir,assets,packet,child,retained,index,w,h) { return false; }
    }
    if views.len > 0 { camera_packet(p,lay,true,packet,child); }
    for i in views.len {
        let index = camera_slot(s,-1-i);
        camera_matrices(packet,p,views[i].camera);
        if !camera_render<Flush,Prepare>(g,s,dir,assets,packet,child,retained,index,views[i].width,views[i].height) {
            return false;
        }
        views[i].image = s.cameras[index].target;
    }
    return true;
}

fn split_present<Flush>(g: GpuFrame&, s: GpuScene&, dir: const u8[:], assets: AssetStore&,
                        p: const f32[:], lay: const PacketLayout&, retained: const RetainedScene&,
                        views: const ScreenView[:]) -> bool {
    scene_size(g,s,p);
    s.inset_order.clear();
    if lay.insets_count > 0 {
        if s.scene_layout == 0 { mesh_initialize(g,s,assets,p); }
        mesh_fields(g,s);
        if !mesh_prepare<Flush>(g,s,dir,assets,p,lay,retained) { return false; }
    }
    // Clear the uncovered area. Later views win where rectangles overlap.
    g_words(g,[G_BEGIN,1,g.target,0,2,0,0,0,0x3f800000,0,G_END]);
    for v in views { g_words(g,[G_COPY,v.image,g.target,v.width,v.height,v.x,v.y]); }
    var filters = false;
    for i in lay.sprites_count {
        let id = p[lay.sprites_start+i*SPRITE_FLOATS+LANE_SPRITE_MATERIAL] as! i64;
        if assets.materials[id].scene_filter { filters = true; break; }
    }
    if filters && g.previous == 0 {
        g.previous = g_texture(g,g.width,g.height,g.drawing,G_TEX_SAMPLE|G_TEX_UPLOAD);
    }
    let background = if filters { g.previous } else { g.white };
    if !g_prepare_sprites<Flush>(g,dir,assets,p,lay,background) { return false; }
    if filters { g_words(g,[G_COPY,g.target,g.previous,g.width,g.height,0,0]); }
    mesh_overlay(g,s,p,lay,assets);
    g_stamp(g,G_OVERLAY_MS);
    finish_picture(g);
    return true;
}
