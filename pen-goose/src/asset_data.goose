// Owned catalog resources. All references inside the store are indices
// into the pools so that lazy loads can resize them independently.
import protocol;
import texture;

struct ClusterRange {
    descriptors: i64 = 0, count: i64 = 0,
    indices: i64 = 0, size: i64 = 0,
}

struct MeshRec {
    tried_flat: bool = false, tried_dag: bool = false,
    clusters: ClusterRange[2] = [ClusterRange {};2],
    pos_start: i64,
    vert_count: i64,
    norm_start: i64,
    uv_start: i64,
    attributes: i64 = -1,
    tangents: i64 = -1,
    joints: i64 = -1,
    weights: i64 = -1,
    uv1: i64 = -1,
    colors: i64 = -1,
    idx_start: i64,
    idx_count: i64,
    levels: i64 = 1,
    precision: i64 = 0,
    authored_lods: bool = false,
    recipe: bool = false,
    lod_counts: i64[4] = [0;4],
    lod_errors: f32[4] = [0.0;4],
    morphs: i64 = -1,
    targets: i64 = 0,
    instances: i64 = -1,
    instance_count: i64 = 0,
    bounds: f32[6] = [0.0;6],
    rig: i64 = -1,
    rig_bytes: i64 = 0,
    loaded: bool,
    attempted: bool,
}

struct MaterialRec {
    r: f64,
    g: f64,
    b: f64,
    a: f64,
    lit: bool,
    loaded: bool,
    shader_id: i64 = -1,
    texture_id: i64 = -1,
    sprite_checked: bool = false,
    distance_field: bool = false,
    rounded: bool = false,
    premultiply: bool = false,
    normal_id: i64 = -1,
    // Two optional source maps for each of the twelve surface tiles.
    tile_sources: i64[24] = [-1;24],
    field_source: i64 = -1,
    shadow: bool = true,
    raytrace: bool = true,
    bounce: f32[3] = [-1.0;3],
    blend: bool = false,
    overlay: bool = false,
    marks: u32 = 0,
    indexed: bool = false,
    scene_filter: bool = false,
    cutoff: f32 = 0.0,
    parameterized: bool = false,
    parameters: f32[4] = [0.0;4],
    surface: f32[20] = [
        0.0,0.0,0.0,0.0, 0.0,0.0,0.0,0.0, 0.0,1.5,0.0,0.0,
        1.0,1.0,1.0,1.0, 1.0,1.0,1.0,1.0,
    ],
    maps: f32[16] = [
        0.0,0.0,1.0,1.0, 1.0,0.0,0.0,0.0,
        0.0,0.0,0.0,0.0, 0.0,1.3,100.0,400.0,
    ],
}

root struct AssetStore {
    native_recipes: bool = false,
    native_meshes: bool = false,
    recent_meshes: u32[>..] = [],
    solid_base: i64 = 0, solid_revision: i64 = 0,
    solid_materials: i64[>..] = [], solid_source: f32[>..] = [],
    positions: f32[>..] = [],
    normals: f32[>..] = [],
    uvs: f32[>..] = [],
    attributes: f32[>..] = [],
    indices: u32[>..] = [],
    rigs: u8[>..] = [],
    clusters: u8[>..] = [],
    meshes: MeshRec[>..] = [],
    // Distinct shader and texture keys that the renderer preloads with
    // the catalog. AssetReady and AssetFailed share one numeric event.
    dependencies: StrSpan[>..] = [],
    dependency_names: u8[>..] = [],
    textures: TextureInfo[>..] = [],
    pixels: u8[>..] = [],
    materials: MaterialRec[>..] = [],
}
