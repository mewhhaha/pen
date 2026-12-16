// Geometry and draw ranges shared by color, depth and motion passes.
import math_ext;

struct ClusterBuffers {
    descriptors: u32 = 0, indices: u32 = 0, bytes: u32 = 0, count: u32 = 0,
}

struct MeshBuffers {
    clusters: ClusterBuffers[2] = [ClusterBuffers {};2],
    vertex: u32 = 0,
    index: u32 = 0,
    deltas: u32 = 0,
    skin: u32 = 0,
    instances: u32 = 0,
    instance_count: u32 = 0,
    vertices: u32 = 0,
    indices: u32 = 0,
    sphere: f32[4] = [0.0;4],
}

// Keys follow uniform offsets in submission order, before material sorting.
// Keep the full-precision model because it determines the normal matrix.
struct UniformKey {
    // A changed GPU row gets a fresh identity, including parameter-only edits.
    serial: u64 = 0,
    material: i64 = -1,
    revision: i64 = 0,
    model: f64[16] = [0.0;16],
    extra: i64 = 0,
    mesh: i64 = -1,
    center: Vec3 = Vec3 {0.0,0.0,0.0},
    stretch: f64 = 0.0,
}

struct MeshDraw {
    source: i64,
    cluster_kind: i64 = 0, indirect: u32 = 0, indirect_count: u32 = 0,
    first: u32 = 0, count: u32 = 0,
    hidden: bool = false,
    // Only fixed geometry with a declared shader margin has a finite bound.
    center: Vec3 = Vec3 {0.0,0.0,0.0},
    radius: f64 = -1.0,
    solid: bool = false,
    batch_shader: u32 = 0,
    batch_material: i64 = 0,
    batch: u32 = 0,
    batch_depth: u32 = 0,
    gpu_batch: bool = false,
    gpu_resident: bool = false,
    // The first item of a compute batch owns its indirect ranges.
    gpu_count: i64 = 0, gpu_levels: i64 = 0, gpu_output: i64 = 0, gpu_command: i64 = 0,
    vertex: u32,
    vertex_offset: u32 = 0,
    mesh: i64,
    material: i64,
    pipeline: u32,
    depth_pipeline: u32,
    visible: u32 = 0,
    weighted: bool = false,
    filter: bool = false,
    casts: bool,
    marks: u32,
    skin_group: u32,
    offset: u32,
    sort_depth: f64 = 0.0,
    translucent: bool,
}
